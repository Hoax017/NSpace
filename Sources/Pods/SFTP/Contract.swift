import Foundation
import NSpaceContracts

// SFTP pod's sole public contract surface (Axiom 3): a server reached over SSH, as a FileSystemProvider.
// It speaks SFTP version 3 itself, through the system's /usr/bin/ssh. Reasons: docs/design/virtual-file-system.md, 3.10.

/// The ssh of this Mac, and the configuration it reads
public struct SSHTool: Sendable {
    public var executable: String
    /// Read in this order, below NSpace's own settings and above its defaults. They are only read. A missing one is no error.
    public var configurationFiles: [String]

    public init(executable: String = "/usr/bin/ssh", configurationFiles: [String] = ["~/.ssh/config", "/etc/ssh/ssh_config"]) {
        self.executable = executable
        self.configurationFiles = configurationFiles
    }
}

public struct SFTPSettings: Sendable {
    public enum Route: Sendable {
        case ssh(SSHTool)
        /// A program that speaks SFTP on its standard input and output, such as sftp-server itself. For tests: there is no
        /// host key to check and no secret to give.
        case program(String, arguments: [String])
    }

    public var route: Route
    /// How long a server may stay silent before the connection starts. The time the user needs to answer does not count.
    public var connectLimit: Duration
    /// How long it may stay silent while an answer is due
    public var silenceLimit: Duration
    /// Entries after which a listing hands out a page. A page can hold somewhat more.
    public var pageSize: Int

    public init(route: Route = .ssh(SSHTool()), connectLimit: Duration = .seconds(30), silenceLimit: Duration = .seconds(60),
                pageSize: Int = 1000) {
        self.route = route
        self.connectLimit = connectLimit
        self.silenceLimit = silenceLimit
        self.pageSize = max(1, pageSize)
    }
}

/// One SFTP connection.
///
/// `ConnectionProfile.options` it reads: "authentication" ("password", "key" or "agent") and "identityPath". Without a user or
/// a port, those of ~/.ssh/config count. The root of the connection is "/" on the server; `locate` finds the home.
///
/// What a caller should know beyond the contract:
/// - Versions are weak: size and date in whole seconds.
/// - A key that known_hosts has is accepted without a question. An unknown one goes to `ServerTrust`. One that differs from
///   known_hosts is refused with `.untrustedServer` and without a question, and `ServerTrust` is told which file and line
///   hold the old one. NSpace never writes to ~/.ssh.
/// - What a server asks besides the password goes to `CredentialSource` as a one-time code, with the server's words.
/// - Some features depend on the server: `.atomicReplace` on posix-rename, `.serverCopy` on copy-data.
/// - `move` between two file systems of the server answers `.unsupported`, if the server lets us see that.
/// - A change that was sent is waited for up to a second after a cancel. Then the call throws `CancellationError`, and the
///   change may have been made.
public final class SFTPFileSystem: FileSystemProvider {
    static let maxConcurrentRequests = 8

    let connection: ConnectionID
    let settings: SFTPSettings
    let connector: Connector
    let gate = Gate(SFTPFileSystem.maxConcurrentRequests)
    let listings = OpenListings()

    public init(profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust,
                settings: SFTPSettings = SFTPSettings()) {
        connection = profile.id
        self.settings = settings
        connector = Connector(profile: profile, credentials: credentials, trust: trust, settings: settings)
    }

    /// SFTP knows one such place: the folder the server puts the user in stands for "~" as well, and a relative path starts there
    public func locate(_ path: String, from root: FileLocation) async throws -> FileLocation {
        guard try self.path(root) == ServerPath.root else { throw FileSystemError(.invalidRequest, at: root) }
        return try await gate.pass { try await find(path, from: root) }
    }

    public func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        _ = try path(location)
        return try await gate.pass { Self.capabilities(try await session(at: location).extensions) }
    }

    public func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage {
        let path = try path(folder)
        return try await gate.pass { try await listPage(folder, path, after: cursor) }
    }

    public func stat(_ location: FileLocation) async throws -> FileEntry {
        let path = try path(location)
        return try await gate.pass { try await session(at: location).entry(path, location) }
    }

    public func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        let path = try path(file)
        return try await gate.pass { try await openReader(file, path, range: range, expecting: version) }
    }

    public func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter {
        let path = try newPath(file)
        return try await gate.pass { try await openWriter(file, path, options) }
    }

    public func createFolder(_ folder: FileLocation) async throws -> FileEntry {
        let path = try newPath(folder)
        return try await gate.pass { try await makeFolder(folder, path) }
    }

    public func createSymlink(_ link: FileLocation, target: String) async throws -> FileEntry {
        let path = try newPath(link)
        guard !target.isEmpty, !target.utf8.contains(0) else { throw FileSystemError(.invalidRequest, at: link) }
        return try await gate.pass { try await makeLink(link, path, target: target) }
    }

    public func setModificationDate(_ date: Date, of item: FileLocation) async throws -> FileEntry {
        let path = try path(item)
        return try await gate.pass { try await setDate(date, of: item, path) }
    }

    public func move(_ item: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        let path = try path(item), destination = try newPath(target)
        guard path != ServerPath.root, !destination.starts(with: path + ServerPath.root) else { throw FileSystemError(.invalidRequest, at: target) }
        return try await gate.pass { try await moveItem(item, path, to: target, destination, disposition) }
    }

    public func copy(_ file: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        let path = try path(file), destination = try newPath(target)
        return try await gate.pass { try await copyFile(file, path, to: target, destination, disposition) }
    }

    /// Never recursive: the caller goes item by item, which it can show and stop
    public func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        let path = try path(item)
        guard path != ServerPath.root else { throw FileSystemError(.invalidRequest, at: item) }
        guard !recursively else { throw FileSystemError(.unsupported, at: item) }
        try await gate.pass { try await deleteItem(item, path, expecting: version) }
    }

    public func space(at location: FileLocation) async throws -> StorageSpace? {
        let path = try path(location)
        return try await gate.pass {
            try await session(at: location).space(path, location).map { StorageSpace(available: $0.available, total: $0.total) }
        }
    }

    public func disconnect() async { connector.disconnect() }

    static func capabilities(_ extensions: Extensions) -> ProviderCapabilities {
        var features: ProviderCapabilities.Features = [
            .serverMove, .rangedRead, .realFolders, .symlinks, .modificationDate, .settableDates,
        ]
        if extensions.posixRename { features.insert(.atomicReplace) }
        if extensions.copyData { features.insert(.serverCopy) }
        // Nothing in SFTP tells whether letter case counts
        return ProviderCapabilities(features: features, changes: .poll(minimumInterval: .seconds(10)),
                                    names: NameRules(maxNameBytes: 255), maxConcurrentRequests: maxConcurrentRequests)
    }
}
