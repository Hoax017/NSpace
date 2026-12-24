import Foundation
import NSpaceContracts

// Connections pod's sole public contract surface (Axiom 3): saved connections to servers, their secrets, and the identities
// of servers the user decided to trust. Nothing here opens a connection: a saved connection is plain data that a protocol
// provider reads later.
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
    public var passive: Bool
    public init(passive: Bool = true) { self.passive = passive }
}

public struct FTPSOptions: Codable, Sendable, Hashable {
    /// TLS from the first byte, on port 990, rather than AUTH TLS on port 21
    public var implicit: Bool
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
    public var share: String
    public var domain: String
    public init(share: String = "", domain: String = "") {
        self.share = share
        self.domain = domain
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

    /// The secrets this connection can use, in the order a form asks for them
    public var secretKinds: [SecretKind] {
        switch self {
        case .sftp(let options):
            switch options.authentication {
            case .password: [.password]
            case .key: [.keyPassphrase]
            case .agent: []
            }
        case .ftp, .ftps, .smb: [.password]
        case .webdav(let options): options.authentication == .token ? [.token] : [.password]
        case .s3: [.accessKeyID, .secretAccessKey, .token]
        }
    }
}

public struct SavedConnection: Sendable, Hashable, Identifiable {
    public let id: UUID
    public var name: String
    /// nil = at the top level
    public var folderID: UUID?
    /// Empty for S3 means Amazon's own endpoint for the region
    public var host: String
    /// nil = the usual port of the kind
    public var port: Int?
    /// Empty = guest or anonymous
    public var user: String
    /// Where browsing starts. Empty = wherever the server puts the user.
    public var initialPath: String
    public var options: ConnectionOptions

    public init(id: UUID = UUID(), name: String, folderID: UUID? = nil, host: String, port: Int? = nil, user: String = "",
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
    case shareMissing, shareInvalid
    case domainInvalid
    case regionMissing, regionInvalid
    case bucketInvalid
}

// MARK: - Secrets

public enum SecretKind: String, Sendable, CaseIterable, Hashable {
    case password, keyPassphrase, accessKeyID, secretAccessKey
    /// A bearer token for WebDAV, a session token for S3
    case token
}

/// A secret in memory. It prints, dumps and interpolates as a placeholder; only `reveal` gives the text.
public struct Secret: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let value: String
    public init(_ value: String) { self.value = value }
    public func reveal() -> String { value }
    public var isEmpty: Bool { value.isEmpty }
    public var description: String { "<secret>" }
    public var debugDescription: String { "<secret>" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

public enum SecretChange: Sendable, Equatable {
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

public struct ServerEndpoint: Codable, Sendable, Hashable {
    public let host: String
    public let port: Int

    /// Case and a trailing dot make no difference in a host name
    public init(host: String, port: Int) {
        let lower = host.lowercased()
        self.host = lower.hasSuffix(".") ? String(lower.dropLast()) : lower
        self.port = port
    }
}

/// The public key or certificate a server presented. Nothing in it is secret.
public struct ServerIdentity: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case sshHostKey, tlsCertificate }
    public let kind: Kind
    /// Such as ssh-ed25519 for a host key. Empty for a certificate.
    public let algorithm: String
    /// The key blob in SSH wire format, or the certificate in DER
    public let data: Data

    private init(kind: Kind, algorithm: String, data: Data) {
        self.kind = kind
        self.algorithm = algorithm
        self.data = data
    }

    public static func hostKey(algorithm: String, blob: Data) -> ServerIdentity {
        ServerIdentity(kind: .sshHostKey, algorithm: algorithm, data: blob)
    }

    public static func certificate(der: Data) -> ServerIdentity {
        ServerIdentity(kind: .tlsCertificate, algorithm: "", data: der)
    }
}

/// A server that no longer shows the identity the user trusted: a reinstalled server, or someone in the middle.
/// Only `TrustStore.check` makes one, and `replaceIdentity` needs it, so a changed key can never be accepted as a new one.
public struct ChangedIdentity: Sendable, Equatable {
    public let endpoint: ServerEndpoint
    public let trusted: [ServerIdentity]
    public let presented: ServerIdentity

    init(endpoint: ServerEndpoint, trusted: [ServerIdentity], presented: ServerIdentity) {
        self.endpoint = endpoint
        self.trusted = trusted
        self.presented = presented
    }
}

public enum TrustVerdict: Sendable, Equatable {
    case trusted
    /// Never seen: ask the user, showing `fingerprint`
    case unknown
    /// Refuse to connect, and say so loudly
    case changed(ChangedIdentity)
}

public struct TrustedServer: Codable, Sendable, Hashable {
    public let endpoint: ServerEndpoint
    public let identity: ServerIdentity
    public let added: Date
}
