import Foundation
import NSpaceContracts

// Connections pod's sole public contract surface (Axiom 3): saved connections to servers, their secrets, and the identities
// of servers the user decided to trust. Nothing here opens a connection: a saved connection is plain data that a protocol
// provider reads later.
//
// What a provider sees is in NSpaceContracts: `ConnectionProfile`, `CredentialSource` and `ServerTrust`. This pod stores what is
// behind them, and `SavedCredentialSource` and `SavedServerTrust` put the user's answer in between.
//
// Secrets live in the Keychain and nowhere else. `SavedConnection` has no field for one, and `Secret` is not Codable and
// prints as a placeholder, so neither a file, a log nor an error message can carry one by accident. A provider must hand a
// secret to its library in memory or through a pipe, never in an argument list, which every process on the Mac can read.

// MARK: - Errors

public struct ConnectionError: ClassifiedError, LocalizedError, Equatable {
    public enum Reason: Sendable, Equatable {
        case invalid([ConnectionProblem])
        case notFound
        /// The file could not be used and was moved to a new name beside it
        case damagedFile
        case unreadableFile
        /// Written by a later NSpace. It is left as it is, and nothing is saved over it.
        case newerFile
        case saveFailed
        /// The user, or the Keychain's access list, said no
        case keychainDenied
        case keychainLocked
        case keychainFailed
        /// The server is known under another identity: see `TrustStore`
        case identityChanged
    }

    public let reason: Reason
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }
    /// The connection itself is on disk, and only its secrets are not
    public let connectionWasSaved: Bool

    /// Never pass a value the user typed: it could be a secret in the wrong field
    init(_ reason: Reason, _ message: LocalizedStringResource, class errorClass: ErrorClass = .external, connectionWasSaved: Bool = false) {
        self.reason = reason
        self.errorClass = errorClass
        var english = message
        english.locale = Locale(identifier: "en")
        self.localizedDescription = String(localized: message)
        self.technicalDescription = String(localized: english)
        self.connectionWasSaved = connectionWasSaved
    }
}

// MARK: - Saved connections

public enum ConnectionKind: String, Codable, Sendable, CaseIterable {
    case sftp, ftp, ftps, webdav, smb, s3
}

public struct SFTPOptions: Codable, Sendable, Hashable {
    public enum Authentication: String, Codable, Sendable, CaseIterable { case password, key, agent }
    public var authentication: Authentication
    /// Where the private key is, absolute or starting with ~/. Only the path: NSpace never copies the key.
    public var identityPath: String

    public init(authentication: Authentication = .password, identityPath: String = "") {
        self.authentication = authentication
        self.identityPath = identityPath
    }
}

public struct FTPOptions: Codable, Sendable, Hashable {
    /// Not used: NSpace is always passive, since the other way lets a server connect to this Mac. Older versions cannot read the
    /// file without it.
    public var passive: Bool
    public init(passive: Bool = true) { self.passive = passive }
}

public struct FTPSOptions: Codable, Sendable, Hashable {
    /// TLS from the first byte, on port 990, rather than AUTH TLS on port 21
    public var implicit: Bool
    /// Not used, like that of FTP
    public var passive: Bool
    public init(implicit: Bool = false, passive: Bool = true) {
        self.implicit = implicit
        self.passive = passive
    }
}

public struct WebDAVOptions: Codable, Sendable, Hashable {
    public enum Authentication: String, Codable, Sendable, CaseIterable { case password, token }
    public var usesTLS: Bool
    public var authentication: Authentication
    public init(usesTLS: Bool = true, authentication: Authentication = .password) {
        self.usesTLS = usesTLS
        self.authentication = authentication
    }
}

public struct SMBOptions: Codable, Sendable, Hashable {
    /// Empty: macOS shows the shares of the server
    public var share: String
    public var domain: String
    /// Without an account. Without this and without a user, macOS asks who connects.
    public var guest: Bool
    public init(share: String = "", domain: String = "", guest: Bool = false) {
        self.share = share
        self.domain = domain
        self.guest = guest
    }

    public init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        self.init(share: try box.decode(String.self, forKey: .share), domain: try box.decode(String.self, forKey: .domain),
                  guest: try box.decodeIfPresent(Bool.self, forKey: .guest) ?? false)
    }
}

public struct S3Options: Codable, Sendable, Hashable {
    public var region: String
    public var bucket: String
    /// endpoint/bucket rather than bucket.endpoint, which many S3-compatible servers need
    public var pathStyle: Bool
    public var usesTLS: Bool
    public init(region: String = "", bucket: String = "", pathStyle: Bool = false, usesTLS: Bool = true) {
        self.region = region
        self.bucket = bucket
        self.pathStyle = pathStyle
        self.usesTLS = usesTLS
    }
}

/// What only one kind of connection has. The kind follows from it, so the two can never disagree.
public enum ConnectionOptions: Sendable, Hashable {
    case sftp(SFTPOptions)
    case ftp(FTPOptions)
    case ftps(FTPSOptions)
    case webdav(WebDAVOptions)
    case smb(SMBOptions)
    case s3(S3Options)

    public var kind: ConnectionKind {
        switch self {
        case .sftp: .sftp
        case .ftp: .ftp
        case .ftps: .ftps
        case .webdav: .webdav
        case .smb: .smb
        case .s3: .s3
        }
    }

    public var defaultPort: Int {
        switch self {
        case .sftp: 22
        case .ftp: 21
        case .ftps(let options): options.implicit ? 990 : 21
        case .webdav(let options): options.usesTLS ? 443 : 80
        case .smb: 445
        case .s3(let options): options.usesTLS ? 443 : 80
        }
    }

    /// The secrets this connection can use, in the order a form asks for them. For S3 the secret access key is the password and
    /// the session token the access token; the access key ID is the user name.
    public var secretKinds: [CredentialKind] {
        switch self {
        case .sftp(let options):
            switch options.authentication {
            case .password: [.password]
            case .key: [.keyPassphrase]
            case .agent: []
            }
        case .ftp, .ftps: [.password]
        case .smb(let options): options.guest ? [] : [.password]
        case .webdav(let options): options.authentication == .token ? [.accessToken] : [.password]
        case .s3: [.password, .accessToken]
        }
    }

    /// The above, and what a server may renew without the user
    var keptSecretKinds: [CredentialKind] {
        if case .webdav(let options) = self, options.authentication == .token { secretKinds + [.refreshToken] } else { secretKinds }
    }
}

public struct SavedConnection: Sendable, Hashable, Identifiable {
    public let id: ConnectionID
    public var name: String
    /// nil = at the top level
    public var folderID: UUID?
    /// Empty for S3 means Amazon's own endpoint for the region
    public var host: String
    /// nil = the usual port of the kind
    public var port: Int?
    /// Empty = guest or anonymous, and for SMB that macOS asks. The access key ID for S3.
    public var user: String
    /// Where browsing starts. Empty = wherever the server puts the user.
    public var initialPath: String
    public var options: ConnectionOptions

    public init(id: ConnectionID = ConnectionID(), name: String, folderID: UUID? = nil, host: String, port: Int? = nil, user: String = "",
                initialPath: String = "", options: ConnectionOptions) {
        self.id = id
        self.name = name
        self.folderID = folderID
        self.host = host
        self.port = port
        self.user = user
        self.initialPath = initialPath
        self.options = options
    }

    public var kind: ConnectionKind { options.kind }
    public var effectivePort: Int { port ?? options.defaultPort }

    /// False when names, contents and in most cases the password travel as clear text. For SMB macOS and the server agree on that, and NSpace
    /// is not told: see `docs/design/virtual-file-system.md`, 4.5.
    public var isEncrypted: Bool {
        switch options {
        case .ftp: false
        case .webdav(let webdav): webdav.usesTLS
        case .s3(let s3): s3.usesTLS
        case .sftp, .ftps, .smb: true
        }
    }

    /// Whether both lead one user to the same files, even by another protocol. Two connections to one account are two file
    /// systems for the app: a lock on one does not hold the other.
    public func sharesAccount(with other: SavedConnection) -> Bool {
        guard ServerEndpoint(host: host, port: 0) == ServerEndpoint(host: other.host, port: 0), user == other.user else { return false }
        return switch (options, other.options) {
        case (.smb(let one), .smb(let two)): one.share.lowercased() == two.share.lowercased()
        case (.s3(let one), .s3(let two)): one.bucket == two.bucket && one.region == two.region
        case (.s3, _), (_, .s3): false
        default: true
        }
    }

    /// Whether a provider made for one would still be right for the other: everything but the name and the folder it is listed in
    public func opensLike(_ other: SavedConnection) -> Bool {
        var other = other
        other.name = name
        other.folderID = folderID
        return self == other
    }

    /// What a provider gets. The keys of `options` are part of the contract with the provider pods; a flag is "true" or "false".
    public var profile: ConnectionProfile {
        var settings: [String: String] = switch options {
        case .sftp(let sftp): ["authentication": sftp.authentication.rawValue, "identityPath": sftp.identityPath]
        case .ftp(let ftp): ["passive": String(ftp.passive)]
        case .ftps(let ftps): ["passive": String(ftps.passive), "implicitTLS": String(ftps.implicit)]
        case .webdav(let webdav): ["tls": String(webdav.usesTLS), "authentication": webdav.authentication.rawValue]
        case .smb(let smb): ["share": smb.share, "domain": smb.domain, "guest": String(smb.guest)]
        case .s3(let s3): ["region": s3.region, "bucket": s3.bucket, "pathStyle": String(s3.pathStyle), "tls": String(s3.usesTLS)]
        }
        settings["initialPath"] = initialPath
        return ConnectionProfile(id: id, name: name, kind: kind.rawValue, host: host, port: port, user: user.isEmpty ? nil : user,
                                 options: settings.filter { !$0.value.isEmpty })
    }
}

public struct ConnectionFolder: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

/// Everything saved. The order of both lists is the user's own.
public struct ConnectionList: Codable, Sendable, Equatable {
    public internal(set) var folders: [ConnectionFolder] = []
    public internal(set) var connections: [SavedConnection] = []

    public init() {}

    public func connections(in folder: UUID?) -> [SavedConnection] {
        connections.filter { $0.folderID == folder }
    }
}

// MARK: - Validation

/// Why a connection cannot be saved. See `SavedConnection.problems`.
public enum ConnectionProblem: String, Sendable, Equatable, CaseIterable {
    case nameMissing, nameInvalid
    case hostMissing, hostInvalid
    case portInvalid
    case userMissing, userInvalid
    case pathInvalid
    case identityMissing, identityInvalid
    case shareInvalid
    case domainInvalid
    case regionMissing, regionInvalid
    case bucketInvalid
}

// MARK: - Secrets

public enum SecretChange: Sendable {
    case set(Secret)
    case remove
}

public enum CredentialStoreError: Error, Sendable, Equatable {
    case denied
    case locked
    /// The system's message, never the data
    case failed(String)
}

/// Where secrets are kept: the Keychain in the app, memory in tests. One item per account name. Calls may block while
/// macOS asks the user, so they never run on the main actor (`ConnectionLibrary` has its own queue).
public protocol CredentialStore: Sendable {
    /// nil = no such item
    func read(account: String) throws -> Data?
    /// Must not need the user's approval
    func contains(account: String) throws -> Bool
    func write(_ data: Data, account: String) throws
    /// An item already gone is not an error
    func delete(account: String) throws
}

/// Generic password items in the login Keychain
public struct KeychainCredentialStore: CredentialStore {
    let service: String
    public init(service: String = "com.nspace.NSpace.connections") { self.service = service }

    public func read(account: String) throws -> Data? { try readItem(account) }
    public func contains(account: String) throws -> Bool { try hasItem(account) }
    public func write(_ data: Data, account: String) throws { try writeItem(data, account) }
    public func delete(account: String) throws { try deleteItem(account) }
}

/// Forgets everything with the process. For tests and UI test runs.
public final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    public init() {}

    public var accounts: Set<String> { lock.withLock { Set(items.keys) } }
    public func read(account: String) throws -> Data? { lock.withLock { items[account] } }
    public func contains(account: String) throws -> Bool { lock.withLock { items[account] != nil } }
    public func write(_ data: Data, account: String) throws { lock.withLock { items[account] = data } }
    public func delete(account: String) throws { lock.withLock { items[account] = nil } }
}

// MARK: - Server identities

public struct ServerEndpoint: Sendable, Hashable {
    public let host: String
    public let port: Int

    /// Case and a trailing dot make no difference in a host name
    public init(host: String, port: Int) {
        let lower = host.lowercased()
        self.host = lower.hasSuffix(".") ? String(lower.dropLast()) : lower
        self.port = port
    }
}

public enum TrustVerdict: Sendable, Equatable {
    case trusted
    /// Never seen: ask the user, showing `fingerprint`
    case unknown
    /// The server no longer shows an identity the user trusted: it was reinstalled, or someone is in the middle. Refuse, and say
    /// so loudly. The only way on is to `forget` the old identity in the connection's settings.
    case changed(trusted: [ServerIdentity])
}

public struct TrustedServer: Codable, Sendable, Hashable {
    public let identity: ServerIdentity
    /// An SSH host key counts for every connection to its server, and an exception for a certificate for this one only
    public let connection: ConnectionID?
    public let added: Date
}

/// The user agreed that one connection reaches its server without encryption. Another host, port or scheme needs a new answer.
public struct ClearTextConsent: Codable, Sendable, Hashable {
    public let connection: ConnectionID
    public let host: String
    public let port: Int
    public let added: Date

    var endpoint: ServerEndpoint { ServerEndpoint(host: host, port: port) }
}

extension SavedConnection {
    /// The names above the root of the connection. Over WebDAV the initial path is the root, because a server often speaks no
    /// WebDAV above it. Elsewhere it is only where browsing starts.
    var rootNames: [String] {
        guard kind == .webdav else { return [] }
        return initialPath.split(separator: "/").map(String.init)
    }

    /// Where browsing starts, seen from the root of the connection
    public var startPath: String { kind == .webdav ? "" : initialPath }

    public var endpoint: ServerEndpoint { ServerEndpoint(host: host, port: effectivePort) }

    /// Whether the connection is for the very share an address names, rather than for all of its server
    public func namesShare(of address: ConnectionAddress) -> Bool {
        guard case .smb(let mine) = options, case .smb(let wanted) = address.connection.options else { return true }
        return mine.share.lowercased() == wanted.share.lowercased()
    }
}
