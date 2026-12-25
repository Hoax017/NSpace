import Foundation
import NSpaceCloudOnly

// Private concern: macOS's public calls. None needs an iCloud entitlement. Not used, because they do: `NSMetadataQuery` with the
// ubiquitous scopes, and so its percentages. Progress comes from the `Progress` the cloud's process publishes for a file,
// which is public too, and may be absent.

public struct MacCloud: CloudSystem {
    private static let keys: Set<URLResourceKey> = [
        .isUbiquitousItemKey, .isDirectoryKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
        .ubiquitousItemIsUploadingKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemHasUnresolvedConflictsKey,
        .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey,
    ]

    public init() {}

    public func facts(of url: URL) throws -> CloudFacts? {
        try CloudOnly.withoutDownloading {
            // A new URL: the caller's keeps the values it was read with
            let values = try URL(fileURLWithPath: url.path).resourceValues(forKeys: Self.keys)
            // The commands act on what a link leads to, so a link gets neither badge nor command
            guard values.isUbiquitousItem == true, values.isSymbolicLink != true else { return nil }
            let copy: CloudFacts.Copy = switch values.ubiquitousItemDownloadingStatus {
            case URLUbiquitousItemDownloadingStatus.notDownloaded?: .none
            case URLUbiquitousItemDownloadingStatus.downloaded?: .outdated
            case URLUbiquitousItemDownloadingStatus.current?: .current
            default: CloudOnly.holds(url) ? .none : .current
            }
            return CloudFacts(isFolder: values.isDirectory == true, copy: copy,
                              isDownloading: values.ubiquitousItemIsDownloading ?? false,
                              isUploading: values.ubiquitousItemIsUploading ?? false,
                              isUploaded: values.ubiquitousItemIsUploaded,
                              hasConflicts: values.ubiquitousItemHasUnresolvedConflicts ?? false,
                              downloadProblem: values.ubiquitousItemDownloadingError?.localizedDescription,
                              uploadProblem: values.ubiquitousItemUploadingError?.localizedDescription)
        }
    }

    public func contents(of folder: URL) throws -> [URL] {
        try CloudOnly.withoutDownloading {
            try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [])
        }
    }

    public func startDownload(of url: URL) throws { try FileManager.default.startDownloadingUbiquitousItem(at: url) }

    public func evict(_ url: URL) throws { try FileManager.default.evictUbiquitousItem(at: url) }

    public func watch(_ url: URL, changed: @escaping @Sendable (CloudProgress?) -> Void) -> any CloudProgressWatch {
        PublishedProgress(url, changed)
    }
}

/// The transfer that another process publishes for a file. macOS tells on the main thread, and only while its run loop runs;
/// the lock is there because it does not promise either.
private final class PublishedProgress: CloudProgressWatch, @unchecked Sendable {
    private let lock = NSLock()
    private var subscriber: Any?
    private var current: Progress?
    private var observation: NSKeyValueObservation?
    private var isStopped = false
    private let path: String
    private let changed: @Sendable (CloudProgress?) -> Void

    init(_ url: URL, _ changed: @escaping @Sendable (CloudProgress?) -> Void) {
        self.changed = changed
        path = url.standardizedFileURL.path
        let made = Progress.addSubscriber(forFileURL: url) { [weak self] progress in
            self?.follow(progress)
            return { [weak self] in self?.end(progress) }
        }
        lock.withLock { subscriber = made }
    }

    deinit { stop() }

    private func follow(_ progress: Progress) {
        // From `userInfo`: `fileURL` and `fileOperationKind` are still nil in the progress of another process until this was read
        let info = progress.userInfo
        let kind = info[.fileOperationKindKey].flatMap { $0 as? Progress.FileOperationKind ?? ($0 as? String).map(Progress.FileOperationKind.init(rawValue:)) }
        // A folder also hears of the items directly in it. A kind that is not named is taken: this file is known to be in a cloud.
        guard (info[.fileURLKey] as? URL)?.standardizedFileURL.path == path, [nil, .downloading, .uploading].contains(kind) else { return }
        let isWanted = lock.withLock {
            guard !isStopped else { return false }
            current = progress
            return true
        }
        guard isWanted else { return }
        // Outside the lock: the first call comes before this returns
        let made = progress.observe(\.fractionCompleted, options: [.initial]) { [weak self] progress, _ in self?.report(progress) }
        lock.withLock { if current === progress { observation = made } }
    }

    private func report(_ progress: Progress) {
        guard lock.withLock({ current === progress }) else { return }
        changed(CloudProgress(fraction: progress.isIndeterminate ? nil : min(max(progress.fractionCompleted, 0), 1),
                              canCancel: progress.isCancellable))
    }

    private func end(_ progress: Progress) {
        let wasCurrent = lock.withLock {
            guard current === progress else { return false }
            current = nil
            observation = nil
            return true
        }
        if wasCurrent { changed(nil) }
    }

    func cancelTransfer() -> Bool {
        guard let progress = lock.withLock({ current }), progress.isCancellable else { return false }
        progress.cancel()
        return true
    }

    func stop() {
        let old = lock.withLock {
            defer { subscriber = nil; current = nil; observation = nil; isStopped = true }
            return subscriber
        }
        if let old { Progress.removeSubscriber(old) }
    }
}
