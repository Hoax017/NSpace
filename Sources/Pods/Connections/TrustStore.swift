import Foundation

/// SSH host keys the user accepted, and TLS certificates accepted although the system does not trust them. One per process.
///
/// A server that is known, and now shows anything else, is `.changed`, a different key type included: otherwise someone in the
/// middle would only need to offer a type NSpace has not seen. A provider should therefore ask for `algorithms(for:)` first.
public actor TrustStore {
    public static let fileName = "trusted-servers.json"

    private var file: DocumentFile<[TrustedServer]>

    public init(directory: URL) {
        file = DocumentFile(url: directory.appendingPathComponent(Self.fileName), format: "nspace-trusted-servers",
                            label: "trusted servers", empty: [])
    }

    /// Throws while the loss of a damaged file has not been taken with `takeProblem`: until the user knows, a server whose
    /// key was on record must not pass for a new one.
    public func check(_ identity: ServerIdentity, at endpoint: ServerEndpoint) throws -> TrustVerdict {
        let known = try trusted(identity.kind, at: endpoint)
        if known.contains(identity) { return .trusted }
        if known.isEmpty { return .unknown }
        return .changed(ChangedIdentity(endpoint: endpoint, trusted: known, presented: identity))
    }

    /// Accepts a server seen for the first time. Refused when it is known under another identity.
    public func trust(_ identity: ServerIdentity, at endpoint: ServerEndpoint, on date: Date = Date()) throws {
        switch try check(identity, at: endpoint) {
        case .trusted: return
        case .changed: throw Self.changed
        case .unknown:
            try file.save(try file.load() + [TrustedServer(endpoint: endpoint, identity: identity, added: date)])
        }
    }

    /// Records one more key of a server whose trusted key was just verified, such as a second key type
    public func trust(_ identity: ServerIdentity, vouchedForBy trustedKey: ServerIdentity, at endpoint: ServerEndpoint,
                      on date: Date = Date()) throws {
        let known = try trusted(identity.kind, at: endpoint)
        guard known.contains(trustedKey) else { throw Self.changed }
        guard !known.contains(identity) else { return }
        try file.save(try file.load() + [TrustedServer(endpoint: endpoint, identity: identity, added: date)])
    }

    /// The user looked at the change and accepts it. Refused when what is on record is no longer what they were shown.
    public func replaceIdentity(_ change: ChangedIdentity, on date: Date = Date()) throws {
        guard try trusted(change.presented.kind, at: change.endpoint) == change.trusted else { throw Self.changed }
        var all = try file.load()
        all.removeAll { $0.endpoint == change.endpoint && $0.identity.kind == change.presented.kind }
        all.append(TrustedServer(endpoint: change.endpoint, identity: change.presented, added: date))
        try file.save(all)
    }

    public func forget(_ kind: ServerIdentity.Kind, at endpoint: ServerEndpoint) throws {
        try file.save(try file.load().filter { !($0.endpoint == endpoint && $0.identity.kind == kind) })
    }

    public func all() throws -> [TrustedServer] { try file.load() }

    /// The host key types on record, to ask the server for
    public func algorithms(for endpoint: ServerEndpoint) throws -> [String] {
        try trusted(.sshHostKey, at: endpoint).map(\.algorithm)
    }

    public func takeProblem() -> ConnectionError? {
        _ = try? file.load()        // A failure stays, and `check` reports it
        defer { file.problem = nil }
        return file.problem
    }

    private func trusted(_ kind: ServerIdentity.Kind, at endpoint: ServerEndpoint) throws -> [ServerIdentity] {
        let all = try file.load()
        if let problem = file.problem { throw problem }
        return all.filter { $0.endpoint == endpoint && $0.identity.kind == kind }.map(\.identity)
    }

    private static var changed: ConnectionError {
        ConnectionError(.identityChanged, "This server is known under another identity, so the new one was not trusted.")
    }
}
