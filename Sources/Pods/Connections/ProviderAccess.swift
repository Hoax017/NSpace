import Foundation
import NSpaceContracts

// What a provider is handed: the stores of this pod, with the user's answer where they have none. The app supplies the questions.

/// Secrets from the Keychain, or from the user when none is saved or the server refused the saved one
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

    /// The last argument is true when the server refused the last answer. nil = the user declined.
    public typealias Ask = @Sendable (CredentialKind, SavedConnection, Bool) async -> Answer?

    private let library: ConnectionLibrary
    private let ask: Ask

    public init(library: ConnectionLibrary, ask: @escaping Ask) {
        self.library = library
        self.ask = ask
    }

    public func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool) async throws -> Secret? {
        let saved = try await library.connection(connection)
        if !rejected, let secret = try await library.secret(kind, of: connection) { return secret }
        guard let answer = await ask(kind, saved, rejected) else { return nil }
        try Task.checkCancellation()
        if answer.isKept { try await library.keep(answer.secret, as: kind, for: connection) }
        return answer.secret
    }

    public func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {
        try await library.keep(secret, as: kind, for: connection)
    }
}

/// Trusts what the user accepted before, asks about a server never seen, and refuses a server whose identity changed.
/// Anything that goes wrong is a no.
public struct SavedServerTrust: ServerTrust {
    /// Shows the fingerprint of a server never seen, and returns whether the user accepts it
    public typealias Confirm = @Sendable (ServerIdentity, ConnectionID) async -> Bool
    /// Says why a server was refused without a question: `.identityChanged`, or a store that failed
    public typealias Report = @Sendable (ConnectionError, ServerIdentity, ConnectionID) async -> Void

    private let store: TrustStore
    private let confirm: Confirm
    private let report: Report

    public init(store: TrustStore, confirm: @escaping Confirm, report: @escaping Report) {
        self.store = store
        self.confirm = confirm
        self.report = report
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
