import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: the keys, in memory only, asked for when they are first needed and again when the server refuses them.

actor SignIn {
    struct Key: Sendable {
        let id: String
        let secret: Data
        let token: String?
        /// Tells a refused key from one that was replaced since
        let login: Int
    }

    private let connection: ConnectionID
    /// nil: requests are not signed, for a bucket that is open to everybody
    private let id: String?
    private let credentials: any CredentialSource
    private let turn = Gate(1)

    private var key: Key?
    private var login = 0
    private var needsToken: Bool

    init(_ profile: ConnectionProfile, credentials: any CredentialSource) throws {
        connection = profile.id
        id = profile.user.flatMap { $0.isEmpty ? nil : $0 }
        self.credentials = credentials
        guard Self.fitsHeader(id ?? "") else { throw FileSystemError(.invalidRequest) }
        // Amazon marks temporary keys so. Others say it themselves, by refusing a key without its token.
        needsToken = id?.hasPrefix("ASIA") ?? false
    }

    private static func fitsHeader(_ text: String) -> Bool { text.utf8.allSatisfy { $0 > 32 && $0 < 127 && $0 != UInt8(ascii: ",") } }

    var logins: Int { login }

    /// nil for requests that are not signed
    func current(at location: FileLocation) async throws -> Key? {
        guard id != nil else { return nil }
        if let key { return key }
        try await turn.enter()
        defer { turn.leave() }
        if let key { return key }
        return try await ask(rejected: false, at: location)
    }

    /// The server refused this key
    func renew(after refused: Key, token: Bool, at location: FileLocation) async throws {
        try await turn.enter()
        defer { turn.leave() }
        // Somebody else has asked in the meantime
        guard login == refused.login else { return }
        if token { needsToken = true }
        key = nil
        _ = try await ask(rejected: true, at: location)
    }

    func forget() { key = nil }

    private func ask(rejected: Bool, at location: FileLocation) async throws -> Key {
        guard let id else { throw FileSystemError(.authenticationRequired, at: location) }
        do {
            guard let secret = try await credentials.secret(.password, for: connection, rejected: rejected) else {
                throw FileSystemError(.authenticationRequired, at: location)
            }
            var token: String?
            if needsToken {
                guard let found = try await credentials.secret(.accessToken, for: connection, rejected: rejected) else {
                    throw FileSystemError(.authenticationRequired, at: location)
                }
                token = String(decoding: found.reveal(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.fitsHeader(token ?? "") else { throw FileSystemError(.authenticationFailed, at: location) }
            }
            try Task.checkCancellation()
            login += 1
            let key = Key(id: id, secret: secret.reveal(), token: token, login: login)
            self.key = key
            return key
        } catch let error as FileSystemError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FileSystemError(.authenticationRequired, at: location)
        }
    }
}
