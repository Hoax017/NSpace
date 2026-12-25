import Foundation
import NSpaceContracts
import NSpaceWeb

// WebDAV pod's sole public contract surface (Axiom 3): a WebDAV server as a FileSystemProvider, over URLSession.
// Design and reasons: docs/design/virtual-file-system.md, 4.1.

/// One WebDAV connection.
///
/// What a caller should know beyond the contract:
/// - The root of the connection is `initialPath`. Above it a server usually speaks no WebDAV, so the path is not added again.
/// - A folder is one page, and has no version.
/// - An upload goes to a hidden name beside its target and is then renamed. `.atomicReplace` is not claimed: the protocol lets a
///   server delete the old file first, and nothing tells whether it does.
/// - Plain http to a server outside the local network needs the consent of `ServerTrust`, with or without a password. See `CheckedSession`.
/// - Open readers and writers do not count for `maxConcurrentRequests`. Counting them could make two transfers wait for each other.
/// - It keeps nothing on disk: no cache, no cookie, no password.
public final class WebDAV: FileSystemProvider {
    private let client: Client

    /// Throws `.invalidRequest` for a host, port or path that cannot be part of an address.
    ///
    /// From `profile.options`: "tls" ("false" for http), "authentication" ("token" for a bearer token), "initialPath".
    public init(profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust,
                patience: WebDAVPatience = WebDAVPatience()) throws {
        client = try Client(profile, credentials: credentials, trust: trust, patience: patience)
    }

    public func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        _ = try client.own(location)
        return try await client.capabilities()
    }

    public func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage {
        let folder = try client.own(folder)
        // Never handed out here, so it cannot be one of ours
        guard cursor == nil else { throw FileSystemError(.cursorExpired, at: .remote(folder)) }
        return try await client.list(folder)
    }

    public func stat(_ location: FileLocation) async throws -> FileEntry { try await client.stat(try client.own(location)) }

    public func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        try await client.read(try client.own(file), range: range, expecting: version)
    }

    public func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter {
        try await client.write(try client.own(file), options: options)
    }

    public func createFolder(_ folder: FileLocation) async throws -> FileEntry { try await client.createFolder(try client.own(folder)) }

    public func move(_ item: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        try await client.move(try client.own(item), to: try client.own(target), disposition)
    }

    public func copy(_ file: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        try await client.copy(try client.own(file), to: try client.own(target), disposition)
    }

    public func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        try await client.delete(try client.own(item), recursively: recursively, expecting: version)
    }

    public func space(at location: FileLocation) async throws -> StorageSpace? { try await client.space(at: try client.own(location)) }

    public func disconnect() async { client.disconnect() }
}

/// Everything that is waited for has an end, even when the server says nothing
public struct WebDAVPatience: Sendable {
    /// Nothing at all from the server, while an answer or more bytes are due
    public var silence: Duration
    /// The server's own work: moving or deleting a large folder, storing an upload whose last byte has arrived
    public var work: Duration
    /// Clearing up after an upload that ended early
    public var cleaning: Duration

    public init(silence: Duration = .seconds(60), work: Duration = .seconds(900), cleaning: Duration = .seconds(10)) {
        self.silence = silence
        self.work = work
        self.cleaning = cleaning
    }
}

extension Client {
    func capabilities() async throws -> ProviderCapabilities {
        if facts.classes == nil {
            let root = RemoteLocation(connection: address.connection)
            let answer = try await send("OPTIONS", root, asFolder: true)
            // Some servers do not know OPTIONS, or forbid it. That is no reason not to try the rest.
            guard answer.isSuccess || [400, 403, 404, 405, 501].contains(answer.status) else { throw error(answer, at: .remote(root), isReading: true) }
            func words(_ header: String) -> Set<String> {
                Set((answer.isSuccess ? answer.header(header) ?? "" : "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            }
            note {
                $0.classes = words("DAV")
                $0.methods = Set(words("Allow").map { $0.uppercased() })
            }
        }
        let facts = facts
        var features: ProviderCapabilities.Features = [.recursiveDelete, .realFolders]
        if facts.allows("MOVE") { features.insert(.serverMove) }
        if facts.allows("COPY") { features.insert(.serverCopy) }
        if !facts.ignoresRanges { features.insert(.rangedRead) }
        // Class 2 has locks, which work through the `If` header, and class 3 promises RFC 4918 as a whole
        if facts.classes?.isDisjoint(with: ["2", "3"]) == false, !facts.misreadsConditions { features.insert(.conditionalWrite) }
        return ProviderCapabilities(features: features, changes: .poll(minimumInterval: .seconds(30)), maxConcurrentRequests: Self.places)
    }
}
