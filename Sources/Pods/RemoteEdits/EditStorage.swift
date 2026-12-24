import CoreServices
import CryptoKit
import Foundation
import NSpaceContracts

/// Content told apart by its bytes
struct Fingerprint: Sendable, Hashable, Codable {
    let digest: Data
    let size: Int64
}

/// The manifest of one edit
struct EditRecord: Sendable, Codable {
    struct Base: Sendable, Codable {
        var version: ContentVersion?
        var content: Fingerprint
        /// File in the edit's folder that holds it
        var file: RemoteName
    }

    /// Something that was sent, or was about to be, and whose arrival was never confirmed
    struct Sent: Sendable, Codable {
        let content: Fingerprint
        let target: FileLocation
    }

    enum Trouble: Sendable, Codable {
        case conflict(RemoteEditConflict)
        case failed(RemoteEditFailure)
    }

    static let currentFormat = 1

    var format = Self.currentFormat
    let id: UUID
    var location: FileLocation
    /// A `RemoteName`, so that a damaged manifest cannot name a file somewhere else
    let fileName: RemoteName
    let openedAt: Date
    var base: Base
    var sent: [Sent] = []
    var trouble: Trouble?
}

/// Runs work that blocks away from the threads of Swift's own pool
func offPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { done in
        DispatchQueue.global(qos: .userInitiated).async { done.resume(with: Result(catching: work)) }
    }
}

/// Collects bytes into a file, or only into a fingerprint. One caller at a time.
final class ContentSink: @unchecked Sendable {
    private let handle: FileHandle?
    private var hasher = SHA256()
    private(set) var count: Int64 = 0

    init(file: URL?) throws {
        guard let file else { handle = nil; return }
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func add(_ data: Data) throws {
        try handle?.write(contentsOf: data)
        hasher.update(data: data)
        count += Int64(data.count)
    }

    func finish() throws -> Fingerprint {
        try handle?.close()
        return Fingerprint(digest: Data(hasher.finalize()), size: count)
    }
}

/// The folders of the edits:
///
///     <root>/<id>/manifest.json
///     <root>/<id>/base-<uuid>      the content the edit started from
///     <root>/<id>/work/<name>      the copy the user edits
///
/// A folder gets its final name when it is complete, and loses it before it is removed. So whatever carries the name of an
/// edit may hold the user's work, and whatever begins with ".partial-" or ".closed-" does not.
struct EditStorage: Sendable {
    /// Tells whether a file was written to, without reading it
    struct Stamp: Equatable, Sendable {
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
    }

    struct Loaded: Sendable {
        /// With the content of each copy, nil when it is gone
        var records: [(record: EditRecord, copy: Fingerprint?)] = []
        var damaged: [(folder: URL, reason: String)] = []
    }

    static let partial = ".partial-", closed = ".closed-"
    private static let manifest = "manifest.json"

    let root: URL

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func copy(of record: EditRecord) -> URL { Self.copy(in: folder(record.id), record.fileName) }
    static func copy(in folder: URL, _ name: RemoteName) -> URL {
        folder.appendingPathComponent("work", isDirectory: true).appendingPathComponent(name.value, isDirectory: false)
    }
    static func newBaseName() -> RemoteName { RemoteName(sanitizing: "base-\(UUID().uuidString)") }

    // MARK: Whole edits

    func load() throws -> Loaded {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        } catch CocoaError.fileReadNoSuchFile {
            return Loaded()
        }
        var loaded = Loaded()
        for name in names.sorted() {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            if name.hasPrefix(Self.partial) || name.hasPrefix(Self.closed) {
                // Tried again at the next launch
                try? FileManager.default.removeItem(at: folder)
                continue
            }
            guard let id = UUID(uuidString: name) else { continue }
            do {
                let record = try JSONDecoder().decode(EditRecord.self, from: Data(contentsOf: folder.appendingPathComponent(Self.manifest)))
                guard record.id == id, record.format == EditRecord.currentFormat else { throw CocoaError(.fileReadCorruptFile) }
                loaded.records.append((record, try Self.read(copy(of: record))?.content))
                removeOldBases(of: record)
            } catch {
                loaded.damaged.append((folder, error.localizedDescription))
            }
        }
        return loaded
    }

    /// A folder to download into
    func makePartial(_ id: UUID) throws -> URL {
        let folder = root.appendingPathComponent(Self.partial + id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("work"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    /// Completes a downloaded folder
    func prepare(_ partial: URL, for record: EditRecord) throws {
        let copy = Self.copy(in: partial, record.fileName)
        try FileManager.default.copyItem(at: partial.appendingPathComponent(record.base.file.value), to: copy)
        try Self.quarantine(copy)
        try save(record, in: partial)
    }

    /// Gives a complete folder its name
    func adopt(_ partial: URL, as record: EditRecord) throws {
        try FileManager.default.moveItem(at: partial, to: folder(record.id))
    }

    func save(_ record: EditRecord) throws { try save(record, in: folder(record.id)) }

    private func save(_ record: EditRecord, in folder: URL) throws {
        try JSONEncoder().encode(record).write(to: folder.appendingPathComponent(Self.manifest), options: .atomic)
    }

    /// Removes the edit. With a stamp, only if the copy was not written to since. False when it was.
    func remove(_ record: EditRecord, ifStill stamp: Stamp?) throws -> Bool {
        if let stamp, try Self.stamp(copy(of: record)) != stamp { return false }
        let aside = root.appendingPathComponent(Self.closed + record.id.uuidString, isDirectory: true)
        do {
            try FileManager.default.moveItem(at: folder(record.id), to: aside)
        } catch {
            // Someone removed it already
            if try Self.stamp(folder(record.id)) == nil { return true }
            throw error
        }
        // The edit is gone with its name. What cannot be removed now is removed at the next launch.
        try? FileManager.default.removeItem(at: aside)
        return true
    }

    // MARK: Files of an edit

    /// Copies the working file, so that saving again during an upload does not mix two states
    func snapshot(_ record: EditRecord) throws -> (file: RemoteName, content: Fingerprint)? {
        let name = Self.newBaseName(), target = folder(record.id).appendingPathComponent(name.value)
        do {
            try FileManager.default.copyItem(at: copy(of: record), to: target)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        do {
            guard let content = try Self.read(target)?.content else { throw CocoaError(.fileReadNoSuchFile) }
            return (name, content)
        } catch {
            removeBase(name, of: record)
            throw error
        }
    }

    /// Puts downloaded content in place of the working copy, in one step. False when the copy was written to meanwhile.
    func replaceCopy(of record: EditRecord, with base: RemoteName, ifStill stamp: Stamp?) throws -> Bool {
        let folder = folder(record.id), staged = folder.appendingPathComponent(Self.newBaseName().value)
        try FileManager.default.copyItem(at: folder.appendingPathComponent(base.value), to: staged)
        do {
            try Self.quarantine(staged)
            if let stamp, try Self.stamp(copy(of: record)) != stamp {
                try FileManager.default.removeItem(at: staged)
                return false
            }
            guard rename(staged.path, copy(of: record).path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return true
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
    }

    /// Only a copy of something: what the user works on is in "work"
    func removeBase(_ name: RemoteName, of record: EditRecord) {
        try? FileManager.default.removeItem(at: folder(record.id).appendingPathComponent(name.value))
    }

    private func removeOldBases(of record: EditRecord) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder(record.id).path)) ?? []
        for name in names where name.hasPrefix("base-") && name != record.base.file.value {
            try? FileManager.default.removeItem(at: folder(record.id).appendingPathComponent(name))
        }
    }

    /// Files an app saved beside the copy, except its lock files and other hidden ones
    func otherFiles(of record: EditRecord) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: copy(of: record).deletingLastPathComponent().path)
            .filter { $0 != record.fileName.value && !$0.hasPrefix(".") && !$0.hasPrefix("~$") }
            .filter { !Self.isSameFile(copy(of: record), $0) }
            .sorted()
    }

    /// The disk can spell a name in another way than the manifest does
    private static func isSameFile(_ copy: URL, _ name: String) -> Bool {
        guard let own = try? stamp(copy), let other = try? stamp(copy.deletingLastPathComponent().appendingPathComponent(name)) else { return false }
        return own.inode == other.inode
    }

    static func stamp(_ file: URL) throws -> Stamp? {
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return stamp(info)
    }

    private static func stamp(_ info: stat) -> Stamp {
        Stamp(inode: info.st_ino, size: info.st_size, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    /// The content of a regular file, or nil when there is none. A link is not followed: it could lead to any file of the user.
    static func read(_ file: URL) throws -> (content: Fingerprint, stamp: Stamp)? {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        let sink = try ContentSink(file: nil)
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { try sink.add(data) }
        // The stamp from before reading: a write during the reading then shows as a difference
        return (try sink.finish(), stamp(info))
    }

    /// Marks a file as downloaded, so that Gatekeeper checks an app that came from a server
    private static func quarantine(_ file: URL) throws {
        var file = file, values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
                                       kLSQuarantineAgentNameKey as String: "NSpace"]
        try file.setResourceValues(values)
    }
}
