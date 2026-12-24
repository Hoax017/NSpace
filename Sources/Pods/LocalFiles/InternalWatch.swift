import CoreServices
import Foundation
import NSpaceContracts

// Private concern: FSEvents for the direct contents of one folder. Like DirectoryWatch, but it also tells when macOS
// dropped events, and it has no suspend: the consumer stops the stream instead.

func watchFolder(_ path: String, _ folder: FileLocation) throws -> AsyncThrowingStream<FolderChange, any Error> {
    // FSEvents reports real paths
    guard let resolved = realpath(path, nil) else { throw failure(errno, at: folder) }
    defer { free(resolved) }
    let root = String(cString: resolved)
    guard let info = fileInfo(root), isKind(info, S_IFDIR) else { throw FileSystemError(.wrongKind, at: folder) }

    let (stream, continuation) = AsyncThrowingStream.makeStream(of: FolderChange.self, throwing: (any Error).self,
                                                                bufferingPolicy: .bufferingNewest(1))
    let watcher = FolderWatcher(root: root, continuation: continuation)
    guard watcher.start() else { throw FileSystemError(.serverFailure, at: folder) }
    continuation.onTermination = { _ in watcher.stop() }
    return stream
}

/// Used on its own queue only, once started
private final class FolderWatcher: @unchecked Sendable {
    private let root: String
    private let continuation: AsyncThrowingStream<FolderChange, any Error>.Continuation
    private let queue = DispatchQueue(label: "com.nspace.localfiles.watch", qos: .utility)
    private var stream: FSEventStreamRef?

    init(root: String, continuation: AsyncThrowingStream<FolderChange, any Error>.Continuation) {
        self.root = root
        self.continuation = continuation
    }

    func start() -> Bool {
        // The stream keeps this object alive until it is released
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in info.map { UnsafeRawPointer(Unmanaged<FolderWatcher>.fromOpaque($0).retain().toOpaque()) } },
            release: { info in info.map { Unmanaged<FolderWatcher>.fromOpaque($0).release() } },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
            let events = (0..<count).map { (names[$0].map { String(cString: $0) } ?? "", flags[$0]) }
            Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue().report(events)
        }
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, [root] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, UInt32(flags)) else { return false }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return false
        }
        self.stream = stream
        return true
    }

    func stop() {
        queue.async { [self] in
            guard let stream else { return }
            self.stream = nil
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private func report(_ events: [(path: String, flags: FSEventStreamEventFlags)]) {
        let missed = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
        if events.contains(where: { $0.flags & missed != 0 }) {
            continuation.yield(.mayHaveMissed)
        } else if events.contains(where: { isDirect($0.path) }) {
            // One change waits at a time, and the stronger one stays
            if case .dropped(.mayHaveMissed) = continuation.yield(.contents) { continuation.yield(.mayHaveMissed) }
        }
    }

    /// Events come for everything below: only the folder and its direct contents change the listing
    private func isDirect(_ path: String) -> Bool {
        let path = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        return path == root || (path as NSString).deletingLastPathComponent == root
    }
}
