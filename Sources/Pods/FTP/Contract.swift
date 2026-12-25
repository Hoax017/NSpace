import Foundation
import NSpaceContracts
import NSpaceWeb

// FTP pod's sole public contract surface (Axiom 3): an FTP server as a FileSystemProvider, with or without TLS.
// It speaks FTP itself, over the sockets of NSpaceWeb. Design and reasons: docs/design/virtual-file-system.md, 4.4.

/// One FTP connection: `profile.kind` is "ftp" (never encrypted) or "ftps".
///
/// From `profile.options`: "implicitTLS" ("true" for TLS from the first byte, on port 990; otherwise AUTH TLS on port 21).
/// The root of the connection is "/" on the server; `locate` finds the folder the server puts the user in.
///
/// What a caller should know beyond the contract:
/// - Nothing is sent without encryption to a server outside the local network before `ServerTrust` agreed. FTPS never goes on in
///   the clear: a server that will not encrypt the commands and the files is refused. See `CheckedChannel`.
/// - Versions are weak: size and date in seconds. A server that only has the old `LIST` gives dates to the minute, or to the day,
///   and in its own time zone. They are for the eyes, and its files have no version at all.
/// - Replacing takes three steps: the old file gets a hidden name, the new one its own, and then the old one goes. While that
///   lasts, the old content is on the server under one name or the other. If the last step fails the hidden copy stays.
/// - "Only if the name is free" is a look just before, so a small gap is left.
/// - Each open reader or writer needs a connection of its own. Servers allow few: a further one waits for one that is given back,
///   then fails with `.throttled`.
/// - A change that was sent is waited for up to a second after a cancel.
public final class FTP: FileSystemProvider {
    static let maxConcurrentRequests = 2

    let connection: ConnectionID
    let pool: Pool
    let patience: FTPPatience
    let gate = Gate(FTP.maxConcurrentRequests)

    /// Throws `.invalidRequest` for a host, port or user that cannot be part of a connection
    public init(profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust, patience: FTPPatience = FTPPatience()) throws {
        connection = profile.id
        self.patience = patience
        pool = try Pool(profile, credentials: credentials, trust: trust, patience: patience)
    }

    public func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        _ = try place(location)
        return try await visit(location) { Self.capabilities($0.facts) }
    }

    /// The server knows one such place: the folder it puts the user in stands for "~" as well, and a relative path starts there
    public func locate(_ path: String, from root: FileLocation) async throws -> FileLocation {
        guard try place(root).isRoot else { throw FileSystemError(.invalidRequest, at: root) }
        var start = RemoteLocation(connection: connection), rest = path
        if !path.hasPrefix("/") {
            start = RemoteLocation(connection: connection, components: try await visit(root) { $0.home })
            if path == "~" || path.hasPrefix("~/") { rest = String(path.dropFirst(2)) }
        }
        guard let place = start.following(rest) else { throw FileSystemError(.invalidName, at: root) }
        return .remote(place)
    }

    /// One page: FTP has no way to go on with a listing
    public func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage {
        let folder = try place(folder)
        guard cursor == nil else { throw FileSystemError(.cursorExpired, at: folder.location) }
        return try await visit(folder.location) { try await $0.list(folder) }
    }

    public func stat(_ location: FileLocation) async throws -> FileEntry {
        let place = try place(location)
        return try await visit(location) { try await $0.entry(place) }
    }

    public func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        let place = try place(file)
        return try await passing { try await self.openReader(place, range: range, expecting: version) }
    }

    public func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter {
        let place = try newPlace(file)
        return try await passing { try await self.openWriter(place, options) }
    }

    public func createFolder(_ folder: FileLocation) async throws -> FileEntry {
        let place = try newPlace(folder)
        return try await change(folder) { control, _ in try await control.makeFolder(place) }
    }

    public func setModificationDate(_ date: Date, of item: FileLocation) async throws -> FileEntry {
        let place = try place(item)
        return try await change(item) { control, _ in try await control.setDate(date, of: place) }
    }

    public func move(_ item: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        let source = try place(item), destination = try newPlace(target)
        guard !source.isRoot, !destination.path.starts(with: source.path + Place.slash) else { throw FileSystemError(.invalidRequest, at: target) }
        return try await change(item) { control, grace in try await self.moveItem(source, to: destination, disposition, control, grace) }
    }

    /// Never recursive: the caller goes item by item, which it can show and stop
    public func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        let place = try place(item)
        guard !place.isRoot else { throw FileSystemError(.invalidRequest, at: item) }
        guard !recursively else { throw FileSystemError(.unsupported, at: item) }
        try await change(item) { control, _ in try await control.delete(place, expecting: version) }
    }

    public func disconnect() async { pool.disconnect() }

    static func capabilities(_ facts: Facts) -> ProviderCapabilities {
        var features: ProviderCapabilities.Features = [.serverMove, .realFolders]
        if facts.canRestart { features.insert(.rangedRead) }
        // A date set to the second reads back to the minute from a server without MLSD, so it is not promised there
        if facts.canDate, facts.hasMachineListing { features.formUnion([.modificationDate, .settableDates]) }
        // Nothing in FTP tells whether letter case counts, or how long a name can be. A line break would end the command.
        return ProviderCapabilities(features: features, changes: .manual, names: NameRules(forbiddenCharacters: ["\r", "\n"]),
                                    maxConcurrentRequests: maxConcurrentRequests)
    }
}

/// Everything that is waited for has an end, even when the server says nothing
public struct FTPPatience: Sendable {
    /// Connecting, the handshake, and the greeting. The time the user needs to answer does not count.
    public var connecting: Duration
    /// Nothing at all from the server, while an answer or more bytes are due
    public var silence: Duration
    /// The server's own work: storing an upload whose last byte has arrived, or sending a whole listing
    public var work: Duration
    /// Clearing up after something that ended early
    public var cleaning: Duration
    /// How long to wait for another connection to be given back, when the server allows no more
    public var crowd: Duration

    public init(connecting: Duration = .seconds(30), silence: Duration = .seconds(60), work: Duration = .seconds(900),
                cleaning: Duration = .seconds(10), crowd: Duration = .seconds(20)) {
        self.connecting = connecting
        self.silence = silence
        self.work = work
        self.cleaning = cleaning
        self.crowd = crowd
    }
}
