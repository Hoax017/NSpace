import Foundation
import NSpaceContracts

// LocalFiles pod's sole public contract surface (Axiom 3): this Mac as a FileSystemProvider.
// Copy, move and trash between two local places keep going to Transfer and LocalOps, which keep clones, tags and ACLs
// (docs/design/virtual-file-system.md, 3.6). This provider serves listing, stat, watch and the local side of a streamed transfer.

/// The file system of this Mac, every mounted volume included.
///
/// What a caller should know beyond the contract:
/// - A folder is one page.
/// - Versions are weak: inode, size and date, which a tool can put back after an edit.
/// - `expecting` is looked at just before the change, not by the system, so `.conditionalWrite` is not claimed.
/// - `move` stays on one volume and answers `.unsupported` across two: the caller then streams, copies or asks Transfer.
/// - A cancelled look at the disk returns at once, even when the drive is silent. A single change that has begun is
///   finished, because its outcome would otherwise be unknown; a recursive delete and a copy stop part-way.
public struct LocalFiles: FileSystemProvider {
    let disk = Disk()
    /// Who files are marked as downloaded by, or nil
    let downloader: String?

    /// With `markingDownloadsFrom`, the files and folders made by `write` and `createFolder` get the quarantine attribute, as a
    /// browser gives it, so that macOS checks an app that came from a server before it runs. The value is the name of this app.
    public init(markingDownloadsFrom downloader: String? = nil) { self.downloader = downloader }

    public func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        try await disk.look(at: location) { path, _ in try volumeCapabilities(path, location) }
    }

    public func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage {
        // Never handed out here, so it cannot be one of ours
        guard cursor == nil else { throw FileSystemError(.cursorExpired, at: folder) }
        let url = try localURL(folder)
        return try await disk.look(at: folder) { path, stop in
            ListPage(entries: try listFolder(url, path: path, folder, stop: stop))
        }
    }

    public func stat(_ location: FileLocation) async throws -> FileEntry {
        try await disk.look(at: location) { path, _ in try readEntry(path, location) }
    }

    public func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        let (open, entry) = try await disk.look(at: file) { path, _ in try openForReading(path, file, expecting: version) }
        return LocalReader(disk: disk, file: open, entry: entry, range: range)
    }

    public func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter {
        let staged = try await disk.change(at: file) { [downloader] path, _ in
            let staged = try StagedFile(for: path, file, options: options)
            // Before it has its name or a byte, so that it is never there without its mark
            do { try quarantine(staged.path, file, from: downloader) } catch {
                try discard(staged.path, file)
                throw error
            }
            return staged
        }
        return LocalWriter(disk: disk, staged: staged, target: file, options: options)
    }

    public func createFolder(_ folder: FileLocation) async throws -> FileEntry {
        try await disk.change(at: folder) { [downloader] path, _ in
            try checkParent(of: path, folder)
            guard mkdir(path, 0o777) == 0 else { throw failure(errno, at: folder) }
            do { try quarantine(path, folder, from: downloader) } catch {
                rmdir(path)     // Made just now, and it goes only while it is empty
                throw error
            }
            return try resultingEntry(path, folder)
        }
    }

    public func createSymlink(_ link: FileLocation, target: String) async throws -> FileEntry {
        guard !target.isEmpty, !target.utf8.contains(0) else { throw FileSystemError(.invalidRequest, at: link) }
        return try await disk.change(at: link) { path, _ in
            try checkParent(of: path, link)
            guard symlink(target, path) == 0 else { throw failure(errno, at: link) }
            return try resultingEntry(path, link)
        }
    }

    public func setModificationDate(_ date: Date, of item: FileLocation) async throws -> FileEntry {
        try await disk.change(at: item) { path, _ in
            let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(date)]
            guard utimensat(AT_FDCWD, path, times, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure(errno, at: item) }
            return try resultingEntry(path, item)
        }
    }

    public func move(_ item: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        let destination = try localPath(target)
        return try await disk.change(at: item) { path, _ in
            try moveItem(path, item, to: destination, target, disposition: disposition)
            return try resultingEntry(destination, target)
        }
    }

    public func copy(_ file: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        let destination = try localPath(target)
        return try await disk.change(at: file) { path, stop in
            try copyFile(path, file, to: destination, target, disposition: disposition, stop: stop)
            return try resultingEntry(destination, target)
        }
    }

    public func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        try await disk.change(at: item) { path, stop in
            try deleteItem(path, item, recursively: recursively, expecting: version, stop: stop)
        }
    }

    public func trash(_ item: FileLocation) async throws -> TrashedEntry {
        try await disk.change(at: item) { path, _ in TrashedEntry(original: item, trashed: try trashItem(path, item)) }
    }

    public func restore(_ item: TrashedEntry) async throws -> FileEntry {
        try await move(item.trashed, to: item.original, disposition: .createNew)
    }

    public func watch(_ folder: FileLocation) async throws -> AsyncThrowingStream<FolderChange, any Error> {
        try await disk.look(at: folder) { path, _ in try watchFolder(path, folder) }
    }

    public func space(at location: FileLocation) async throws -> StorageSpace? {
        try await disk.look(at: location) { path, _ in
            var info = statfs()
            guard statfs(path, &info) == 0 else { throw failure(errno, at: location) }
            let block = Int64(info.f_bsize)
            return StorageSpace(available: Int64(clamping: info.f_bavail) * block, total: Int64(clamping: info.f_blocks) * block)
        }
    }
}

/// Enough for a tool or a test that only knows this Mac. The app has its own resolver, which will know connections too.
extension LocalFiles: FileSystemResolving {
    public func provider(for location: FileLocation) async throws -> any FileSystemProvider {
        guard location.remote == nil else { throw FileSystemError(.notFound, at: location) }
        return self
    }
}
