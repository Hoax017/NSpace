import Foundation
import NSpaceContracts
import Synchronization

// Private concern: blocking system calls on threads of their own, never on those of the Swift pool

/// Set when the task that asked is cancelled
final class StopFlag: Sendable {
    private let flag = Atomic(false)
    var isSet: Bool { flag.load(ordering: .relaxed) }
    func set() { flag.store(true, ordering: .relaxed) }
    func check() throws { if isSet { throw CancellationError() } }
}

/// The first result wins: that of the work, or a cancellation
private final class Answer<T: Sendable>: Sendable {
    private enum State {
        case empty
        case waiting(CheckedContinuation<T, any Error>)
        case given(Result<T, any Error>)
        case done
    }

    private let state = Mutex(State.empty)

    func wait(_ continuation: CheckedContinuation<T, any Error>) {
        let ready: Result<T, any Error>? = state.withLock { state in
            if case .given(let result) = state { state = .done; return result }
            state = .waiting(continuation)
            return nil
        }
        if let ready { continuation.resume(with: ready) }
    }

    func give(_ result: Result<T, any Error>) {
        let waiting: CheckedContinuation<T, any Error>? = state.withLock { state in
            switch state {
            case .empty: state = .given(result); return nil
            case .waiting(let continuation): state = .done; return continuation
            case .given, .done: return nil
            }
        }
        waiting?.resume(with: result)
    }
}

final class Disk: Sendable {
    static let maxConcurrentRequests = 8

    /// One queue per mounted drive, by the path alone: a drive that hangs holds up its own requests and no others
    private let lanes = Mutex<[String: OperationQueue]>([:])

    private func lane(for path: String) -> OperationQueue {
        let parts = path.split(separator: "/", maxSplits: 2)
        let name = parts.count > 1 && parts[0] == "Volumes" ? String(parts[1]) : ""
        return lanes.withLock { lanes in
            if let lane = lanes[name] { return lane }
            let lane = OperationQueue()
            lane.name = "com.nspace.localfiles"
            lane.maxConcurrentOperationCount = Self.maxConcurrentRequests
            lane.qualityOfService = .userInitiated
            lanes[name] = lane
            return lane
        }
    }

    /// Reads something. Cancelling returns at once and leaves a stuck system call to itself.
    func look<T: Sendable>(at location: FileLocation,
                           _ body: @escaping @Sendable (String, StopFlag) throws -> T) async throws -> T {
        try await run(at: location, abandons: true, body)
    }

    /// Changes something. Cancelling stops it before it begins, or where `body` checks the flag.
    func change<T: Sendable>(at location: FileLocation,
                             _ body: @escaping @Sendable (String, StopFlag) throws -> T) async throws -> T {
        try await run(at: location, abandons: false, body)
    }

    /// Cleans up, cancelled or not
    func finish(at location: FileLocation, _ body: @escaping @Sendable () throws -> Void) async throws {
        let lane = lane(for: try localPath(location))
        try await withCheckedThrowingContinuation { continuation in
            lane.addOperation { continuation.resume(with: Result(catching: body)) }
        }
    }

    private func run<T: Sendable>(at location: FileLocation, abandons: Bool,
                                  _ body: @escaping @Sendable (String, StopFlag) throws -> T) async throws -> T {
        let path = try localPath(location)
        try Task.checkCancellation()
        let stop = StopFlag(), answer = Answer<T>(), lane = lane(for: path)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                answer.wait(continuation)
                lane.addOperation {
                    answer.give(Result {
                        try stop.check()
                        return try body(path, stop)
                    })
                }
            }
        } onCancel: {
            stop.set()
            if abandons { answer.give(.failure(CancellationError())) }
        }
    }
}

/// An open file, closed when the last user lets go, so that a read still running never meets a reused descriptor
final class OpenFile: Sendable {
    let descriptor: Int32
    init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }

    func info(_ location: FileLocation) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw failure(errno, at: location) }
        return info
    }
}

// MARK: - Paths

func localURL(_ location: FileLocation) throws -> URL {
    guard let url = location.localURL else { throw FileSystemError(.invalidRequest, at: location) }
    return url
}

/// The path system calls get
func localPath(_ location: FileLocation) throws -> String { try localURL(location).path }

func parentPath(_ path: String) -> String { (path as NSString).deletingLastPathComponent }

// MARK: - Errors

func failure(_ code: Int32, at location: FileLocation, effect: FileSystemError.Effect = .none,
             detail: String? = nil) -> FileSystemError {
    let reason: FileSystemError.Code = switch code {
    case ENOENT, ENOTDIR: .notFound
    case EACCES, EPERM, EROFS: .permissionDenied
    case EEXIST: .alreadyExists
    case ENOTEMPTY: .folderNotEmpty
    case EISDIR, ELOOP: .wrongKind
    case ENOSPC, EDQUOT: .quotaExceeded
    case EFBIG: .fileTooLarge
    case ENAMETOOLONG, EILSEQ: .invalidName
    case ENOTSUP, EOPNOTSUPP, ENOSYS, EXDEV: .unsupported
    case ETIMEDOUT: .timedOut
    // The volume went away while a file on it was open
    case ENXIO, ENODEV, EIO, EBADF, ESTALE, ECONNRESET, ENOTCONN, EPIPE: .interrupted
    case ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH, ECONNREFUSED: .offline
    default: .serverFailure
    }
    return FileSystemError(reason, at: location, effect: effect, detail: detail ?? String(cString: strerror(code)))
}

/// `detail` keeps the system's own sentence, in the user's language
func failure(_ error: any Error, at location: FileLocation, effect: FileSystemError.Effect = .none) -> FileSystemError {
    let error = error as NSError
    var cause: NSError? = error
    while let current = cause {
        if current.domain == NSPOSIXErrorDomain {
            return failure(Int32(current.code), at: location, effect: effect, detail: error.localizedDescription)
        }
        cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    let code: FileSystemError.Code = switch (error as? CocoaError)?.code {
    case .fileReadNoSuchFile?, .fileNoSuchFile?: .notFound
    case .fileReadNoPermission?, .fileWriteNoPermission?, .fileWriteVolumeReadOnly?: .permissionDenied
    case .fileWriteFileExists?: .alreadyExists
    case .fileWriteOutOfSpace?: .quotaExceeded
    case .featureUnsupported?: .unsupported
    default: .serverFailure
    }
    return FileSystemError(code, at: location, effect: effect, detail: error.localizedDescription)
}
