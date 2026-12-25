import Foundation
import NSpaceContracts

/// SSH host keys the user accepted, TLS certificates accepted although the system does not trust them, and connections allowed to
/// go without encryption. One per process.
///
/// A server that is known, and now shows anything else, is `.changed`, a different key type included: otherwise someone in the
/// middle would only need to offer a type NSpace has not seen. A provider should therefore ask for `algorithms(for:)` first.
public actor TrustStore {
    public static let fileName = "trusted-servers.json"

    public static let clearTextFileName = "clear-text-consents.json"

    private var file: DocumentFile<[TrustedServer]>
    /// Losing it is harmless: the user is asked again
    private var clearText: DocumentFile<[ClearTextConsent]>

    public init(directory: URL) {
        file = DocumentFile(url: directory.appendingPathComponent(Self.fileName), format: "nspace-trusted-servers",
                            label: "trusted servers", empty: [])
        clearText = DocumentFile(url: directory.appendingPathComponent(Self.clearTextFileName), format: "nspace-clear-text-consents",
                                 label: "connections allowed without encryption", empty: [])
    }

    /// Throws while the loss of a damaged file has not been taken with `takeProblem`: until the user knows, a server whose
    /// key was on record must not pass for a new one.
    public func check(_ identity: ServerIdentity, for connection: ConnectionID) throws -> TrustVerdict {
        let known = try trusted(like: identity, for: connection)
        if known.contains(where: { $0.sha256 == identity.sha256 }) { return .trusted }
        return known.isEmpty ? .unknown : .changed(trusted: known)
    }

    /// Accepts a server seen for the first time. Refused when it is known under another identity.
    public func trust(_ identity: ServerIdentity, for connection: ConnectionID, on date: Date = Date()) throws {
        switch try check(identity, for: connection) {
        case .trusted: return
        case .changed: throw Self.changed
        case .unknown: try add(identity, for: connection, on: date)
        }
    }

    /// Records one more key of a server whose trusted key was just verified, such as a second key type
    public func trust(_ identity: ServerIdentity, vouchedForBy trustedKey: ServerIdentity, for connection: ConnectionID,
                      on date: Date = Date()) throws {
        guard trustedKey.kind == identity.kind, trustedKey.endpoint == identity.endpoint,
              try check(trustedKey, for: connection) == .trusted else { throw Self.changed }
        guard try check(identity, for: connection) != .trusted else { return }
        try add(identity, for: connection, on: date)
    }

    /// The user removes what was accepted, which is also the only way to accept another identity afterwards
    public func forget(_ server: TrustedServer) throws {
        try file.save(try file.load().filter { $0 != server })
    }

    /// What was accepted for this connection, for its settings: the host keys of its server, and its own exceptions for certificates
    public func servers(of connection: SavedConnection) throws -> [TrustedServer] {
        let endpoint = connection.endpoint
        return try file.load().filter {
            switch $0.identity.kind {
            case .sshHostKey: connection.kind == .sftp && $0.identity.endpoint == endpoint
            case .tlsCertificate: $0.connection == connection.id
            }
        }
    }

    /// What was accepted for a connection that was deleted. Nothing else could remove it, and it names its server.
    public func forgetExceptions(of connection: ConnectionID) throws {
        try removeAll(where: { $0.connection == connection }, { $0.connection == connection })
    }

    /// Drops what was accepted for another host, port or scheme than the connection has now. Going back to the old one asks again.
    public func settle(_ connection: SavedConnection) throws {
        try removeAll(where: { $0.connection == connection.id && !(connection.isEncrypted && $0.identity.endpoint == connection.endpoint) },
                      { $0.connection == connection.id && !(!connection.isEncrypted && $0.endpoint == connection.endpoint) })
    }

    /// One file that cannot be written must not keep the other as it was
    private func removeAll(where server: (TrustedServer) -> Bool, _ consent: (ClearTextConsent) -> Bool) throws {
        let consents = Result {
            let all = try clearText.load(), kept = all.filter { !consent($0) }
            if kept.count != all.count { try clearText.save(kept) }
        }
        let all = try file.load(), kept = all.filter { !server($0) }
        if kept.count != all.count { try file.save(kept) }
        try consents.get()
    }

    // MARK: Without encryption

    public func allowsClearText(to endpoint: ServerEndpoint, for connection: ConnectionID) throws -> Bool {
        try clearText.load().contains { $0.connection == connection && $0.endpoint == endpoint }
    }

    public func allowClearText(to endpoint: ServerEndpoint, for connection: ConnectionID, on date: Date = Date()) throws {
        let others = try clearText.load().filter { $0.connection != connection }
        try clearText.save(others + [ClearTextConsent(connection: connection, host: endpoint.host, port: endpoint.port, added: date)])
    }

    /// For the settings of the connection
    public func clearTextConsent(of connection: SavedConnection) throws -> ClearTextConsent? {
        try clearText.load().first { $0.connection == connection.id && $0.endpoint == connection.endpoint }
    }

    /// The user takes it back
    public func forgetClearText(of connection: ConnectionID) throws {
        try clearText.save(try clearText.load().filter { $0.connection != connection })
    }

    public func all() throws -> [TrustedServer] { try file.load() }

    /// The host key types on record, to ask the server for
    public func algorithms(for endpoint: ServerEndpoint) throws -> [String] {
        try file.load().filter { $0.identity.kind == .sshHostKey && $0.identity.endpoint == endpoint }.map(\.identity.label)
    }

    public func takeProblem() -> ConnectionError? {
        _ = try? file.load()        // A failure stays, and `check` reports it
        defer { file.problem = nil }
        return file.problem
    }

    private func trusted(like identity: ServerIdentity, for connection: ConnectionID) throws -> [ServerIdentity] {
        let all = try file.load()
        if let problem = file.problem { throw problem }
        return all.filter {
            $0.identity.kind == identity.kind && $0.identity.endpoint == identity.endpoint
                && $0.connection == Self.scope(identity, connection)
        }.map(\.identity)
    }

    private func add(_ identity: ServerIdentity, for connection: ConnectionID, on date: Date) throws {
        try file.save(try file.load() + [TrustedServer(identity: identity, connection: Self.scope(identity, connection), added: date)])
    }

    private static func scope(_ identity: ServerIdentity, _ connection: ConnectionID) -> ConnectionID? {
        switch identity.kind {
        case .sshHostKey: nil
        case .tlsCertificate: connection
        }
    }

    private static var changed: ConnectionError {
        ConnectionError(.identityChanged, "This server is known under another identity, so the new one was not trusted.")
    }
}
