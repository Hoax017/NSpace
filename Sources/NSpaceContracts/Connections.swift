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
    /// Works once, so it is asked for each time and never kept anywhere
    case oneTimeCode

    /// The kinds that may be saved
    public static let savable = allCases.filter { $0 != .oneTimeCode }
}

/// What a server wants to know, in its own words. They are untrusted: cleaned for the screen here, cut, and to be shown as a
/// quotation of the server only.
public struct ServerPrompt: Sendable, Hashable {
    public static let longest = 200
    public let text: String

    /// nil when nothing readable is left
    public init?(_ raw: String) {
        // Lines become spaces, so that it cannot be made to look like a part of the dialog
        let line = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let text = UntrustedText.display(String(line.prefix(Self.longest)))
        guard !text.isEmpty else { return nil }
        self.text = text
    }
}

/// Hands secrets to a provider, from the Keychain or from the user
public protocol CredentialSource: Sendable {
    /// `rejected` is true when the server refused the last answer, so the user has to be asked again. nil: the user declined.
    /// `prompt` is what the server asked, when its own words say more than the kind does.
    func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret?
    /// Keeps a secret the server renewed, such as an OAuth refresh token
    func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws
}

extension CredentialSource {
    public func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool) async throws -> Secret? {
        try await secret(kind, for: connection, rejected: rejected, prompt: nil)
    }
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
    /// identity again by it, in the settings of the connection. So does the port, or it is the usual one. Only a server on
    /// the way to that one, such as a jump host, has its own name here.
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

/// A server whose host key is not the one in a file of the user, such as ~/.ssh/known_hosts. NSpace neither changes such a
/// file nor lets the user go on past it. All texts are for the screen, and those from the file or the server are untrusted.
public struct HostKeyConflict: Sendable, Hashable {
    /// What the file has for this server
    public struct Record: Sendable, Hashable {
        /// The key type, when known
        public let type: String?
        public let file: String
        public let line: Int?

        public init(type: String?, file: String, line: Int?) {
            self.type = type
            self.file = file
            self.line = line
        }
    }

    /// What the server showed now
    public let identity: ServerIdentity
    /// The name the file has the server under, for example "[example.com]:2222"
    public let recordedHost: String
    public let records: [Record]

    public init(identity: ServerIdentity, recordedHost: String, records: [Record]) {
        self.identity = identity
        self.recordedHost = recordedHost
        self.records = records
    }
}

/// Decides whether to go on, before any secret is sent. A provider that gets `false` throws `.untrustedServer`.
public protocol ServerTrust: Sendable {
    /// Also tells the user when the server is known under another identity, with the types of the keys on record
    func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool
    /// The types of the host keys on record for this server. An SSH provider asks for these first: a server that shows a key
    /// of another type counts as changed. `host` and `port` as in `ServerIdentity`.
    func hostKeyTypes(host: String, port: Int) async -> [String]
    /// Tells the user why a server was refused without a question. The provider then throws `.untrustedServer`.
    func report(_ conflict: HostKeyConflict, for connection: ConnectionID) async
    /// Whether what goes to this server may travel unencrypted, a password included: anyone on the way can then read and change it.
    /// Asks the user unless the answer is known, which is kept for this connection and this server. A provider asks before it
    /// sends what must not be read, and never falls back from an encrypted connection to a question. `host` and `port` as in
    /// `ServerIdentity`.
    func allowsClearText(host: String, port: Int, for connection: ConnectionID) async -> Bool
}

extension ServerTrust {
    /// No, unless the implementation can ask
    public func allowsClearText(host: String, port: Int, for connection: ConnectionID) async -> Bool { false }
}

/// Only SSH needs these
extension ServerTrust {
    public func hostKeyTypes(host: String, port: Int) async -> [String] { [] }
    public func report(_ conflict: HostKeyConflict, for connection: ConnectionID) async {}
}
