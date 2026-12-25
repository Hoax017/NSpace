import Foundation
import NSpaceContracts

// Private concern: an open read and an open write

func openForReading(_ path: String, _ file: FileLocation, expecting expected: ContentVersion?) throws -> (OpenFile, FileEntry) {
    // O_NONBLOCK: opening a pipe would otherwise wait for someone to write to it
    let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
        let code = errno
        // A socket cannot be opened at all
        if let info = fileInfo(path), !isKind(info, S_IFREG) { throw FileSystemError(.wrongKind, at: file) }
        throw failure(code, at: file)
    }
    let open = OpenFile(descriptor), info = try open.info(file)
    guard isKind(info, S_IFREG) else { throw FileSystemError(.wrongKind, at: file) }
    if let expected, expected != version(info) { throw FileSystemError(.changed, at: file) }
    return (open, try readEntry(path, file, info: info))
}

actor LocalReader: FileReader {
    nonisolated let entry: FileEntry
    private let disk: Disk
    private var file: OpenFile?
    private var offset: Int64
    private var remaining: Int64

    /// Larger requests get less, so that one call neither takes long to cancel nor fills the memory
    private static let largestChunk: Int64 = 8 << 20

    init(disk: Disk, file: OpenFile, entry: FileEntry, range: ByteRange) {
        self.disk = disk
        self.file = file
        self.entry = entry
        offset = range.offset
        remaining = range.length ?? .max
    }

    func read(upTo count: Int) async throws -> Data? {
        guard let file, count > 0 else { throw FileSystemError(.invalidRequest, at: entry.location) }
        let wanted = min(Int64(count), remaining, max(0, (entry.size ?? 0) - offset), Self.largestChunk)
        let data = try await disk.look(at: entry.location) { [entry, offset] _, _ in
            let data = try chunk(of: file, at: offset, count: Int(wanted), entry.location)
            // Looked at after the bytes: whatever came before belongs to the version the read began with
            guard try version(file.info(entry.location)) == entry.version, data.count > 0 || wanted == 0 else {
                throw FileSystemError(.changed, at: entry.location)
            }
            return data
        }
        guard !data.isEmpty else { return nil }
        offset += Int64(data.count)
        remaining -= Int64(data.count)
        return data
    }

    func close() async { file = nil }
}

private func chunk(of file: OpenFile, at offset: Int64, count: Int, _ location: FileLocation) throws -> Data {
    guard count > 0 else { return Data() }
    var data = Data(count: count)
    let length = data.withUnsafeMutableBytes { buffer in
        while true {
            let length = pread(file.descriptor, buffer.baseAddress, count, offset)
            if length >= 0 || errno != EINTR { return length }
        }
    }
    guard length >= 0 else { throw failure(errno, at: location) }
    data.count = length
    return data
}

/// Marks an item as downloaded. A volume that keeps no such marks takes it without.
func quarantine(_ path: String, _ location: FileLocation, from downloader: String?) throws {
    guard let downloader else { return }
    let mark = Data("0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));\(downloader.replacingOccurrences(of: ";", with: "_"));".utf8)
    let result = mark.withUnsafeBytes { setxattr(path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
    guard result == 0 || errno == ENOTSUP else { throw failure(errno, at: location) }
}

/// The new content under its temporary name
struct StagedFile: Sendable {
    let path: String
    let file: OpenFile

    init(for target: String, _ location: FileLocation, options: WriteOptions) throws {
        try checkParent(of: target, location)
        try checkTarget(target, location, options.disposition)
        if let size = options.size,
           let limit = try? URL(fileURLWithPath: parentPath(target)).resourceValues(forKeys: [.volumeMaximumFileSizeKey]).volumeMaximumFileSize,
           limit > 0, size > limit {
            throw FileSystemError(.fileTooLarge, at: location)
        }
        path = stagingPath(for: target)
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard descriptor >= 0 else { throw failure(errno, at: location) }
        file = OpenFile(descriptor)
        guard let size = options.size, size > 0 else { return }
        // Takes the space now, so that a full disk is found before anything is sent. Not every file system can.
        var room = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE, fst_offset: 0, fst_length: size, fst_bytesalloc: 0)
        if fcntl(descriptor, F_PREALLOCATE, &room) != 0, errno == ENOSPC {
            try discard(path, location)
            throw failure(ENOSPC, at: location)
        }
    }

    func write(_ data: Data, _ location: FileLocation) throws {
        try data.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let count = Darwin.write(file.descriptor, buffer.baseAddress! + sent, buffer.count - sent)
                guard count >= 0 || errno == EINTR else { throw failure(errno, at: location) }
                sent += max(0, count)
            }
        }
    }

    /// Dates and bytes reach the disk before the name does
    func seal(_ location: FileLocation, options: WriteOptions) throws {
        let info = try file.info(location)
        if let size = options.size, size != info.st_size { throw FileSystemError(.invalidRequest, at: location) }
        if let modified = options.modified {
            let date = timespec(modified)
            guard futimens(file.descriptor, [date, date]) == 0 else { throw failure(errno, at: location) }
        }
        guard fsync(file.descriptor) == 0 else { throw failure(errno, at: location) }
    }
}

extension timespec {
    init(_ date: Date) {
        let seconds = date.timeIntervalSince1970.rounded(.down)
        self.init(tv_sec: Int(seconds), tv_nsec: Int((date.timeIntervalSince1970 - seconds) * 1e9))
    }
}

actor LocalWriter: FileWriter {
    private enum State { case open, committed, failed, aborted }

    private let disk: Disk
    private let staged: StagedFile
    private let target: FileLocation
    private let options: WriteOptions
    private var state = State.open

    init(disk: Disk, staged: StagedFile, target: FileLocation, options: WriteOptions) {
        self.disk = disk
        self.staged = staged
        self.target = target
        self.options = options
    }

    func write(_ data: Data) async throws {
        guard state == .open else { throw FileSystemError(.invalidRequest, at: target) }
        do {
            try await disk.change(at: target) { [staged, target] _, _ in try staged.write(data, target) }
        } catch {
            // Part of the chunk may be there, so going on would put bytes in the wrong place
            state = .failed
            throw error
        }
    }

    func commit() async throws -> FileEntry {
        guard state == .open else { throw FileSystemError(.invalidRequest, at: target) }
        state = .failed
        try await disk.change(at: target) { [staged, target, options] path, _ in
            try staged.seal(target, options: options)
            try place(staged.path, at: path, target, options.disposition)
        }
        state = .committed
        return try await disk.change(at: target) { [target] path, _ in try resultingEntry(path, target) }
    }

    func abort() async throws {
        guard state != .committed, state != .aborted else { return }
        try await disk.finish(at: target) { [staged, target] in try discard(staged.path, target) }
        state = .aborted
    }
}
