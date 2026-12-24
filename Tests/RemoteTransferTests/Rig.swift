import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
import RemoteTransfer

let profiles: [(name: String, profile: InMemoryFileSystem.Profile)] = [
    ("full", .full), ("sftp", .sftp), ("ftp", .ftp), ("webDAV", .webDAV), ("smb", .smb), ("s3", .s3), ("drive", .googleDrive),
]

struct Resolver: FileSystemResolving {
    let systems: [any FileSystemProvider]
    let connections: [ConnectionID?]

    func provider(for location: FileLocation) async throws -> any FileSystemProvider {
        guard let index = connections.firstIndex(of: location.remote?.connection) else { throw FileSystemError(.notFound, at: location) }
        return systems[index]
    }
}

/// Collects what a run reports and asks
final class Observer: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [NodeEvent] = []
    private var storedQuestions: [[RemoteTransferQuestion]] = []

    var events: [NodeEvent] { lock.withLock { storedEvents } }
    var questions: [[RemoteTransferQuestion]] { lock.withLock { storedQuestions } }
    func add(_ event: NodeEvent) { lock.withLock { storedEvents.append(event) } }
    func add(_ asked: [RemoteTransferQuestion]) { lock.withLock { storedQuestions.append(asked) } }
}

typealias Decide = @Sendable ([RemoteTransferQuestion]) async -> [FileLocation: ConflictDecision]?

/// The same answer to every question
func always(_ decision: ConflictDecision) -> Decide {
    { questions in Dictionary(questions.map { ($0.source.location, decision) }) { first, _ in first } }
}

/// Two servers and a node between them
struct Rig {
    let from: InMemoryFileSystem
    let to: InMemoryFileSystem
    let node: RemoteTransferNode
    let observer = Observer()

    init(_ from: InMemoryFileSystem.Profile = .full, _ to: InMemoryFileSystem.Profile = .full,
         limits: RemoteTransferLimits = RemoteTransferLimits(chunkSize: 4)) {
        self.from = InMemoryFileSystem(from)
        self.to = InMemoryFileSystem(to)
        node = RemoteTransferNode(files: Resolver(systems: [self.from, self.to],
                                                  connections: [self.from.connection, self.to.connection]), limits: limits)
    }

    /// From one server to the other. Paths are looked up first, as a pane would have done.
    func run(_ mode: RemoteTransferRequest.Mode, _ paths: String..., into folder: String = "/", newName: String? = nil,
             decide: @escaping Decide = always(.skip)) async throws -> RemoteTransferReceipt {
        try await run(mode, paths.map(from.location), into: to.location(folder), newName: newName, decide: decide)
    }

    func run(_ mode: RemoteTransferRequest.Mode, _ sources: [FileLocation], into folder: FileLocation, newName: String? = nil,
             decide: @escaping Decide = always(.skip)) async throws -> RemoteTransferReceipt {
        let request = RemoteTransferRequest(mode: mode, sources: sources, destination: folder, newName: newName.flatMap(RemoteName.init))
        let observer = observer
        return try await node.execute(request, context: RemoteTransferContext(report: { observer.add($0) }, decide: {
            observer.add($0)
            return await decide($0)
        }))
    }
}

/// This Mac, played by a server in memory: locations are paths under /Volumes/Fake. It can also break its promises.
final class FakeMac: FileSystemProvider, Sendable {
    struct Quirks: Sendable {
        /// Reads end after so many bytes, without an error
        var readsEndAfter: Int?
        /// Commits store the file and report this size
        var reportedSize: Int64?
        /// Commits fail without an answer and store nothing
        var losesCommits = false
        var hidesVersions = false
        var hidesDates = false
        /// Told as the size of every file listed
        var listedSize: Int64?
    }

    static let base = "/Volumes/Fake"
    let system: InMemoryFileSystem
    let quirks: Quirks

    init(_ system: InMemoryFileSystem, quirks: Quirks = Quirks()) {
        self.system = system
        self.quirks = quirks
    }

    static func location(_ path: String) -> FileLocation { FileLocation(fileURL: URL(fileURLWithPath: base + path))! }

    func inside(_ location: FileLocation) throws -> FileLocation {
        guard let path = location.localURL?.path, path == Self.base || path.hasPrefix(Self.base + "/") else {
            throw FileSystemError(.invalidRequest, at: location)
        }
        return system.location(String(path.dropFirst(Self.base.count)))
    }

    private func outside(_ location: FileLocation) -> FileLocation {
        Self.location("/" + location.remote!.components.map(\.name.value).joined(separator: "/"))
    }

    func outside(_ entry: FileEntry, size: Int64? = nil) -> FileEntry {
        FileEntry(location: outside(entry.location), kind: entry.kind, size: size ?? entry.size,
                  modified: quirks.hidesDates ? nil : entry.modified, created: entry.created, isHidden: entry.isHidden,
                  version: quirks.hidesVersions ? nil : entry.version)
    }

    func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        try await system.capabilities(at: inside(location))
    }
    func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage {
        let page = try await system.list(inside(folder), after: cursor)
        return ListPage(entries: page.entries.map { outside($0, size: $0.kind == .file ? quirks.listedSize : nil) },
                        next: page.next, unsafeNames: page.unsafeNames)
    }
    func stat(_ location: FileLocation) async throws -> FileEntry { outside(try await system.stat(inside(location))) }
    func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        let reader = try await system.read(inside(file), range: range, expecting: version)
        return FakeReader(reader: reader, entry: outside(reader.entry), endsAfter: quirks.readsEndAfter)
    }
    func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter {
        FakeWriter(mac: self, writer: try await system.write(inside(file), options: options), file: file)
    }
    func createFolder(_ folder: FileLocation) async throws -> FileEntry { outside(try await system.createFolder(inside(folder))) }
    func createSymlink(_ link: FileLocation, target: String) async throws -> FileEntry {
        outside(try await system.createSymlink(inside(link), target: target))
    }
    func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        try await system.delete(inside(item), recursively: recursively, expecting: version)
    }
}

private actor FakeReader: FileReader {
    let reader: any FileReader
    nonisolated let entry: FileEntry
    let endsAfter: Int?
    private var count = 0

    init(reader: any FileReader, entry: FileEntry, endsAfter: Int?) {
        self.reader = reader
        self.entry = entry
        self.endsAfter = endsAfter
    }

    func read(upTo limit: Int) async throws -> Data? {
        if let endsAfter, count >= endsAfter { return nil }
        let data = try await reader.read(upTo: min(limit, (endsAfter ?? .max) - count))
        count += data?.count ?? 0
        return data
    }

    func close() async { await reader.close() }
}

private struct FakeWriter: FileWriter {
    let mac: FakeMac
    let writer: any FileWriter
    let file: FileLocation

    func write(_ data: Data) async throws { try await writer.write(data) }
    func commit() async throws -> FileEntry {
        if mac.quirks.losesCommits { throw FileSystemError(.timedOut, at: file, effect: .unknown) }
        return mac.outside(try await writer.commit(), size: mac.quirks.reportedSize)
    }
    func abort() async throws { try await writer.abort() }
}

/// A server and this Mac
struct MacRig {
    let server: InMemoryFileSystem
    let disk: InMemoryFileSystem
    let node: RemoteTransferNode

    init(_ profile: InMemoryFileSystem.Profile = .full, quirks: FakeMac.Quirks = .init()) {
        self.init(server: InMemoryFileSystem(profile), disk: InMemoryFileSystem(.full), quirks: quirks)
    }

    /// Both sides show the same files when `disk` is `server`, as with a share that is also mounted
    init(server: InMemoryFileSystem, disk: InMemoryFileSystem, quirks: FakeMac.Quirks = .init()) {
        self.server = server
        self.disk = disk
        node = RemoteTransferNode(files: Resolver(systems: [server, FakeMac(disk, quirks: quirks)], connections: [server.connection, nil]),
                                  limits: RemoteTransferLimits(chunkSize: 4))
    }

    func run(_ mode: RemoteTransferRequest.Mode, _ sources: [FileLocation], into folder: FileLocation,
             decide: @escaping Decide = always(.skip)) async throws -> RemoteTransferReceipt {
        try await node.execute(RemoteTransferRequest(mode: mode, sources: sources, destination: folder),
                               context: RemoteTransferContext(report: { _ in }, decide: decide))
    }
}

extension RemoteTransferReceipt {
    /// Code of each failure that came from a server
    var codes: [FileSystemError.Code] {
        failures.compactMap {
            switch $0.reason {
            case .fileSystem(let error), .originalKept(let error): error.code
            default: nil
            }
        }
    }

    func has(_ matches: (RemoteTransferFailure.Reason) -> Bool) -> Bool { failures.contains { matches($0.reason) } }
    var isUnconfirmed: Bool { has { if case .unconfirmed = $0 { true } else { false } } }
    var keptOriginal: Bool { has { if case .originalKept = $0 { true } else { false } } }
}
