import AppKit
import NSpaceContracts

/// Volume info node (Axiom 2: no global mutable state; NSWorkspace/FileManager are the controlled physical substrate)
public struct VolumeInfo: Sendable {
    public init() {}

    /// Enumerates currently mounted volumes (browsable ones; skips hidden system volumes).
    /// The sidebar calls this on the main thread, so a share is never asked anything: with its server gone, every question about
    /// it, its name included, would wait.
    public func volumes() -> [VolumeItem] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let room = Int(count) + 8       // For a volume that arrives in between
        let table = UnsafeMutablePointer<statfs>.allocate(capacity: room)
        defer { table.deallocate() }
        let found = Int(getfsstat(table, Int32(room * MemoryLayout<statfs>.stride), MNT_NOWAIT))
        return (0..<max(0, found)).compactMap { Self.volume(table + $0) }
    }

    private static func volume(_ entry: UnsafeMutablePointer<statfs>) -> VolumeItem? {
        let flags = entry.pointee.f_flags
        guard flags & UInt32(MNT_DONTBROWSE) == 0 else { return nil }
        let start = UnsafeRawPointer(entry) + MemoryLayout<statfs>.offset(of: \.f_mntonname)!
        let path = String(decoding: UnsafeRawBufferPointer(start: start, count: Int(MAXPATHLEN)).prefix { $0 != 0 }, as: UTF8.self)
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return flags & UInt32(MNT_LOCAL) == 0 ? networkVolume(url, entry.pointee) : localVolume(url)
    }

    static func networkVolume(_ url: URL, _ info: statfs) -> VolumeItem {
        func bytes(_ blocks: UInt64) -> Int64 { Int64(clamping: blocks.multipliedReportingOverflow(by: UInt64(info.f_bsize)).partialValue) }
        return VolumeItem(name: url.lastPathComponent, url: url, totalCapacity: bytes(info.f_blocks), availableCapacity: bytes(info.f_bavail),
                          isEjectable: true, isRemovable: false, isRoot: false, isNetwork: true,
                          isReadOnly: info.f_flags & UInt32(MNT_RDONLY) != 0)
    }

    private static func localVolume(_ url: URL) -> VolumeItem? {
        let keys: Set<URLResourceKey> = [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsRootFileSystemKey,
            .volumeIsBrowsableKey, .volumeIsReadOnlyKey,
        ]
        guard let rv = try? url.resourceValues(forKeys: keys), rv.volumeIsBrowsable ?? true else { return nil }
        return VolumeItem(
            name: rv.volumeName ?? url.lastPathComponent,
            url: url,
            totalCapacity: Int64(rv.volumeTotalCapacity ?? 0),
            availableCapacity: rv.volumeAvailableCapacityForImportantUsage ?? 0,
            isEjectable: rv.volumeIsEjectable ?? false,
            isRemovable: rv.volumeIsRemovable ?? false,
            isRoot: rv.volumeIsRootFileSystem ?? (url.path == "/"),
            isReadOnly: rv.volumeIsReadOnly ?? false)
    }

    /// Mount/unmount change signal stream (NSWorkspace notifications arrive on the main thread; stream termination removes observers automatically)
    @MainActor
    public func changes() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let center = NSWorkspace.shared.notificationCenter
            let names: [Notification.Name] = [
                NSWorkspace.didMountNotification,
                NSWorkspace.didUnmountNotification,
                NSWorkspace.didRenameVolumeNotification,
            ]
            // Observer tokens are non-Sendable; a box carries them into the @Sendable onTermination
            let box = ObserverBox(center: center, tokens: names.map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    continuation.yield(())
                }
            })
            continuation.onTermination = { _ in box.removeAll() }
        }
    }

    /// Ejects a volume (failures are external: device busy, permissions and other outside conditions)
    public func eject(_ url: URL) throws {
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: url)
        } catch {
            throw VolumeError(.external, "\(error.localizedDescription)")
        }
    }
}
