import Darwin
import Foundation
import NetFS
import NSpaceContracts

/// Shares as macOS mounts them, through NetFS, which asks its own agent. Everything that can wait for a server runs on a queue
/// of its own, never on a thread of the caller.
public struct SystemShares: ShareSystem {
    private let queue = DispatchQueue(label: "com.nspace.shares", qos: .userInitiated, attributes: .concurrent)

    public init() {}

    public func mounts() -> [Mount] { Mount.all() }

    public func mount(_ target: ShareTarget, password: Secret?, mayAsk: Bool) async throws -> [String] {
        let request = MountRequest(queue)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                request.result.wait(continuation)
                request.start(target, password, mayAsk: mayAsk)
            }
        } onCancel: { request.cancel() }
    }

    public func unmount(_ mountPoint: String, force: Bool) async throws {
        let result = First<Void>()
        queue.async {
            if force {
                let failed = Darwin.unmount(mountPoint, MNT_FORCE) != 0
                return result.settle(failed ? .failure(ShareError(.unmountFailed)) : .success(()))
            }
            FileManager.default.unmountVolume(at: URL(fileURLWithPath: mountPoint, isDirectory: true), options: .withoutUI) { error in
                result.settle(error.map { .failure(Self.reason(of: $0)) } ?? .success(()))
            }
        }
        try await withCheckedThrowingContinuation(result.wait)
    }

    private static func reason(of error: any Error) -> ShareError {
        let error = error as NSError
        let process = (error.userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] as? NSNumber)?.int32Value
        guard process != nil || error.code == CocoaError.fileManagerUnmountBusy.rawValue else { return ShareError(.unmountFailed) }
        var name = [UInt8](repeating: 0, count: 256)
        let length = process.map { proc_name($0, &name, UInt32(name.count)) } ?? 0
        return ShareError(.busy(app: length > 0 ? String(decoding: name.prefix(Int(length)), as: UTF8.self) : nil))
    }

    public func look(_ names: [String], on mountPoint: String) async throws -> ShareItem {
        guard names.allSatisfy({ RemoteName($0) != nil }) else { throw ShareError(.folderMissing) }
        let result = First<ShareItem>()
        queue.async { result.settle(Result { try Self.lookNow(names, on: mountPoint) }) }
        return try await withCheckedThrowingContinuation(result.wait)
    }

    private static func lookNow(_ names: [String], on mountPoint: String) throws -> ShareItem {
        func real(_ path: String) throws -> String {
            guard let found = realpath(path, nil) else {
                switch errno {
                case ENOENT, ENOTDIR, ELOOP, ENAMETOOLONG: throw ShareError(.folderMissing)
                case EACCES, EPERM: throw ShareError(.notAllowed)
                default: throw ShareError(.notAnswering)
                }
            }
            defer { free(found) }
            return String(cString: found)
        }
        let path = ([mountPoint] + names).joined(separator: "/")
        let end = try real(path)
        guard Mount(path: try real(mountPoint), type: "", source: "", isNetwork: true).holds(end) else { throw ShareError(.leadsOut) }
        var info = stat()
        guard stat(end, &info) == 0 else { throw ShareError(.folderMissing) }
        return info.st_mode & S_IFMT == S_IFDIR ? .folder(path) : .file(path)
    }

    // MARK: What NetFS is told

    static func openOptions(_ target: ShareTarget, mayAsk: Bool) -> [String: Any] {
        var options: [String: Any] = [kNAUIOptionKey: mayAsk ? kNAUIOptionAllowUI : kNAUIOptionNoUI]
        if target.account == .guest { options[kNetFSUseGuestKey] = true }
        return options
    }

    /// Soft: a call on a share whose server is gone fails after a while, rather than never. No program on the share gets the rights
    /// of its owner, and no device file on it is one.
    static func mountOptions() -> [String: Any] {
        [kNetFSSoftMountKey: true, kNetFSMountFlagsKey: MNT_NOSUID | MNT_NODEV]
    }

    static func userName(_ target: ShareTarget) -> String? {
        guard case .user(let name, let domain) = target.account else { return nil }
        return domain.isEmpty ? name : domain + "\\" + name
    }

    /// NetFS gives an errno, or a negative number of its own or of the NetAuth agent (NetFS.h)
    static func reason(of status: Int32) -> any Error {
        let reason: ShareError.Reason
        switch status {
        case -128, ECANCELED: reason = .declined
        case EAUTH, ENEEDAUTH: reason = .wrongPassword
        case EACCES, EPERM: reason = .notAllowed
        case -6004: reason = .guestRefused
        case ENETFSACCOUNTRESTRICTED: reason = .accountRestricted
        case ENETFSPWDNEEDSCHANGE, ENETFSPWDPOLICY: reason = .passwordExpired
        case EHOSTUNREACH, EHOSTDOWN, ECONNREFUSED, ENETUNREACH, ENETDOWN, ECONNRESET, ENOTCONN, EADDRNOTAVAIL: reason = .unreachable
        case ETIMEDOUT: reason = .notAnswering
        case ENOENT, ENODEV: reason = .shareMissing
        case ENETFSNOSHARESAVAIL, -6003: reason = .noShares
        case ENETFSNOAUTHMECHSUPP, ENETFSNOPROTOVERSSUPP: reason = .nothingInCommon
        case EEXIST: reason = .alreadyMounted
        default: reason = .failed(Int(status))
        }
        return ShareError(reason)
    }
}

/// One call of NetFS. NetFS does not report a request that was cancelled, so the caller is told here.
private final class MountRequest: @unchecked Sendable {
    let result = First<[String]>()
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var id: AsyncRequestID?

    init(_ queue: DispatchQueue) { self.queue = queue }

    func start(_ target: ShareTarget, _ password: Secret?, mayAsk: Bool) {
        queue.async { [self] in
            // Held until the number of the request is known, so that neither its end nor a cancel comes before
            lock.withLock {
                guard !result.isSettled else { return }
                let status = NetFSMountURLAsync(
                    target.url as CFURL, nil, SystemShares.userName(target) as CFString?,
                    password.map { String(decoding: $0.reveal(), as: UTF8.self) as CFString },
                    NSMutableDictionary(dictionary: SystemShares.openOptions(target, mayAsk: mayAsk)),
                    NSMutableDictionary(dictionary: SystemShares.mountOptions()), &id, queue) { [self] status, _, points in
                    lock.withLock { id = nil }
                    let paths = points as? [String] ?? []
                    result.settle(status == 0 ? .success(paths) : .failure(SystemShares.reason(of: status)))
                }
                guard status != 0 else { return }
                id = nil
                result.settle(.failure(SystemShares.reason(of: status)))
            }
        }
    }

    func cancel() {
        result.settle(.failure(CancellationError()))
        queue.async { [self] in
            lock.withLock {
                if let id { _ = NetFSMountURLCancel(id) }
                id = nil
            }
        }
    }
}

/// `MNT_NOWAIT` gives what the kernel knows, without a question to a server
func readMountTable() -> [Mount] {
    let count = getfsstat(nil, 0, MNT_NOWAIT)
    guard count > 0 else { return [] }
    // Room for a volume that arrives in between
    let room = Int(count) + 8
    let table = UnsafeMutablePointer<statfs>.allocate(capacity: room)
    defer { table.deallocate() }
    let found = getfsstat(table, Int32(room * MemoryLayout<statfs>.stride), MNT_NOWAIT)
    return (0..<max(0, Int(found))).map { index in
        func text(_ field: PartialKeyPath<statfs>, _ size: Int) -> String {
            let start = UnsafeRawPointer(table + index) + MemoryLayout<statfs>.offset(of: field)!
            let bytes = UnsafeRawBufferPointer(start: start, count: size).prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        let type = text(\.f_fstypename, Int(MFSTYPENAMELEN))
        return Mount(path: text(\.f_mntonname, Int(MAXPATHLEN)), type: type, source: text(\.f_mntfromname, Int(MAXPATHLEN)),
                     // The automounter's folders are of this Mac: what it mounts there has an entry of its own
                     isNetwork: table[index].f_flags & UInt32(MNT_LOCAL) == 0 && type != "autofs",
                     available: Int64(clamping: table[index].f_bavail.multipliedReportingOverflow(by: UInt64(table[index].f_bsize)).partialValue))
    }
}
