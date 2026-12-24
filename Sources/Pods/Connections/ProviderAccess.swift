import Foundation
import NSpaceContracts

// What a provider is handed: the stores of this pod, with the user's answer where they have none. The app supplies the questions.

/// Secrets from the Keychain, or from the user when none is saved or the server refused the saved one. Made for one connection
/// while it is open: what the user typed without saving it stays in memory until `forget`, so a reconnect does not ask again.
public struct SavedCredentialSource: CredentialSource {
    public struct Answer: Sendable {
        public let secret: Secret
        /// The user wants it in the Keychain
        public let isKept: Bool
        public init(_ secret: Secret, isKept: Bool) {
            self.secret = secret
            self.isKept = isKept
        }
    }

    /// The Bool is true when the server refused the last answer. The prompt is the server's own text. nil = the user declined.
    public typealias Ask = @Sendable (CredentialKind, SavedConnection, Bool, ServerPrompt?) async -> Answer?

    private let library: ConnectionLibrary
    private let ask: Ask
    private let typed = TypedSecrets()

    public init(library: ConnectionLibrary, ask: @escaping Ask) {
        self.library = library
        self.ask = ask
    }

    public func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret? {
        let saved = try await library.connection(connection)
        let isSavable = CredentialKind.savable.contains(kind)
        if rejected { typed[kind, connection] = nil }
        if isSavable, !rejected {
            // What was typed last is newer than what is saved
            if let secret = typed[kind, connection] { return secret }
            if let secret = try await library.secret(kind, of: connection) { return secret }
        }
        guard let answer = await ask(kind, saved, rejected, prompt) else { return nil }
        try Task.checkCancellation()
        guard isSavable else { return answer.secret }
        if answer.isKept {
            try await library.keep(answer.secret, as: kind, for: connection)
        } else {
            typed[kind, connection] = answer.secret
        }
        return answer.secret
    }

    /// Drops what the user typed, for good: an answer that comes later is not remembered either
    public func forget() { typed.close() }

    public func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {
        try await library.keep(secret, as: kind, for: connection)
    }
}

/// In memory only
private final class TypedSecrets: @unchecked Sendable {
    private struct Key: Hashable { let kind: CredentialKind, connection: ConnectionID }
    private let lock = NSLock()
    private var secrets: [Key: Secret] = [:]
    private var isClosed = false

    subscript(kind: CredentialKind, connection: ConnectionID) -> Secret? {
        get { lock.withLock { secrets[Key(kind: kind, connection: connection)] } }
        set { lock.withLock { if !isClosed { secrets[Key(kind: kind, connection: connection)] = newValue } } }
    }

    func close() {
        lock.withLock {
            isClosed = true
            secrets = [:]
        }
    }
}

/// Trusts what the user accepted before, asks about a server never seen, and refuses a server whose identity changed.
/// Anything that goes wrong is a no.
public struct SavedServerTrust: ServerTrust {
    /// Shows the fingerprint of a server never seen, and returns whether the user accepts it
    public typealias Confirm = @Sendable (ServerIdentity, ConnectionID) async -> Bool
    /// Says why a server was refused without a question: `.identityChanged`, or a store that failed
    /// The identity is nil when it was about going without encryption.
    public typealias Report = @Sendable (ConnectionError, ServerIdentity?, ConnectionID) async -> Void
    /// Shows that a file of the user has another key for this server
    public typealias Conflict = @Sendable (HostKeyConflict, ConnectionID) async -> Void

    /// Asks whether everything may travel unencrypted to this server
    public typealias ConfirmClearText = @Sendable (ServerEndpoint, ConnectionID) async -> Bool

    private let store: TrustStore
    private let confirm: Confirm
    private let report: Report
    private let conflict: Conflict
    private let confirmClearText: ConfirmClearText

    public init(store: TrustStore, confirm: @escaping Confirm, report: @escaping Report, conflict: @escaping Conflict = { _, _ in },
                confirmClearText: @escaping ConfirmClearText = { _, _ in false }) {
        self.store = store
        self.confirm = confirm
        self.report = report
        self.conflict = conflict
        self.confirmClearText = confirmClearText
    }

    /// A list that cannot be read gives no types here, and a refusal in `isTrusted`
    public func hostKeyTypes(host: String, port: Int) async -> [String] {
        (try? await store.algorithms(for: ServerEndpoint(host: host, port: port))) ?? []
    }

    public func report(_ conflict: HostKeyConflict, for connection: ConnectionID) async { await self.conflict(conflict, connection) }

    public func allowsClearText(host: String, port: Int, for connection: ConnectionID) async -> Bool {
        let endpoint = ServerEndpoint(host: host, port: port)
        do {
            if try await store.allowsClearText(to: endpoint, for: connection) { return true }
            guard await confirmClearText(endpoint, connection), !Task.isCancelled else { return false }
            try await store.allowClearText(to: endpoint, for: connection)
            return true
        } catch {
            // An answer that cannot be kept could not be shown or taken back either
            await report(error as? ConnectionError ?? ConnectionError(.unreadableFile, "\(error.localizedDescription)"), nil, connection)
            return false
        }
    }

    public func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool {
        do {
            if try await store.check(identity, for: connection) == .unknown {
                guard await confirm(identity, connection), !Task.isCancelled else { return false }
            }
            // Checks again: throws for a changed identity, one that changed during the question included
            try await store.trust(identity, for: connection)
            return true
        } catch let error as ConnectionError {
            await report(error, identity, connection)
        } catch {
            await report(ConnectionError(.unreadableFile, "\(error.localizedDescription)"), identity, connection)
        }
        return false
    }
}
