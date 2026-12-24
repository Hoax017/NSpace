import Foundation

// What a provider needs to reach a server, and how it asks for secrets and trust. See docs/design/virtual-file-system.md.
// Protocol pods depend on these types only; V4 implements the Keychain and the dialogs behind them.

/// A saved connection. It is written to disk, so it has no field for a secret, and a URL is never stored in it.
public struct ConnectionProfile: Sendable, Hashable, Codable, Identifiable {
    public let id: ConnectionID
    public var name: String
    /// Which provider opens it: "sftp", "webdav", "s3"
    public var kind: String
    public var host: String
    public var port: Int?
    public var user: String?
    /// Provider settings that are not secret, for example a bucket or a region
    public var options: [String: String]

    public init(id: ConnectionID = ConnectionID(), name: String, kind: String, host: String, port: Int? = nil,
                user: String? = nil, options: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.kind = kind
        self.host = host
        self.port = port
        self.user = user
        self.options = options
    }
}

/// A password, key or token. It cannot be encoded, and printing or dumping it shows nothing.
public struct Secret: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let bytes: Data

    public init(_ bytes: Data) { self.bytes = bytes }
    public init(_ text: String) { bytes = Data(text.utf8) }

    /// Named so that every use is easy to find
    public func reveal() -> Data { bytes }

    public var description: String { "<secret>" }
    public var debugDescription: String { "<secret>" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public enum CredentialKind: String, Sendable, Codable, CaseIterable {
    case password, privateKey, keyPassphrase, accessToken, refreshToken
}

/// Hands secrets to a provider, from the Keychain or from the user
public protocol CredentialSource: Sendable {
    /// `rejected` is true when the server refused the last answer, so the user has to be asked again. nil: the user declined.
    func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool) async throws -> Secret?
    /// Keeps a secret the server renewed, such as an OAuth refresh token
    func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws
}

/// What a server showed to prove who it is
public struct ServerIdentity: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Codable {
        /// Always decided by NSpace: SSH has no authority to ask
        case sshHostKey
        /// Asked only when macOS does not trust the certificate
        case tlsCertificate
    }

    public let kind: Kind
    /// As the connection's profile has it, not what a configuration file, DNS or a redirect made of it: the user finds the
    /// identity again by it, in the settings of the connection. The port is the one connected to.
    public let host: String
    public let port: Int
    /// SSH key type, or the certificate's subject
    public let label: String
    /// SHA-256 of the public key or of the certificate
    public let sha256: Data

    public init(kind: Kind, host: String, port: Int, label: String, sha256: Data) {
        self.kind = kind
        self.host = host
        self.port = port
        self.label = label
        self.sha256 = sha256
    }
}

/// Decides whether to go on, before any secret is sent. A provider that gets `false` throws `.untrustedServer`.
public protocol ServerTrust: Sendable {
    func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool
}
