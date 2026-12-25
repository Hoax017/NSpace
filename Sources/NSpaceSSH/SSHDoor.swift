import Foundation
import NSpaceContracts

/// Starts ssh for one connection until the server is a known one: whom to trust is decided here, for every use of ssh.
/// known_hosts decides first, then `ServerTrust`. Keys the user accepted count for as long as this object lives.
package final class SSHDoor: Sendable {
    private let profile: ConnectionProfile
    private let credentials: any CredentialSource
    private let trust: any ServerTrust
    /// By host, as ssh spells it
    private let approved = Locked<[String: HostKey]>([:])

    package init(profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust) {
        self.profile = profile
        self.credentials = credentials
        self.trust = trust
    }

    /// `start` returns once the server answers, and throws `UnknownHostKey` or `ChangedHostKey` when ssh stopped because of its
    /// key. After a yes of the user it is called again. Nothing has reached the server at that point, not even the user's name.
    package func enter<T: Sendable>(_ service: SSHCommand.Service, tool: SSHTool, _ start: (Launch) async throws -> T) async throws -> T {
        // One more round for every server on the way that is new: jump hosts have keys too
        for _ in 0..<8 {
            do {
                let launch = try launch(service, tool, await trust.hostKeyTypes(host: server.host, port: server.port))
                do { return try await start(launch) } catch {
                    // Whoever started ssh removed them. When it was not even started, nobody did. They hold no secret.
                    if let folder = launch.ssh?.folder { try? FileManager.default.removeItem(at: folder) }
                    throw error
                }
            } catch let unknown as UnknownHostKey {
                let key = unknown.seen.key
                // Accepted, given to ssh, and still unknown to it
                guard approved.withLock({ $0[key.host] }) != key else { throw FileSystemError(.untrustedServer) }
                let isTrusted = await trust.isTrusted(identity(unknown.seen), for: profile.id)
                try Task.checkCancellation()
                guard isTrusted else { throw FileSystemError(.untrustedServer) }
                approved.withLock { $0[key.host] = key }
            } catch let changed as ChangedHostKey {
                await trust.report(HostKeyConflict(identity: identity(changed.seen), recordedHost: changed.host, records: changed.records), for: profile.id)
                throw FileSystemError(.untrustedServer, detail: String(localized: "The key of this server is not the one in your known_hosts file. Someone may be in between, or the server was set up again."))
            } catch let failure as LaunchFailure {
                throw FileSystemError(.serverFailure, detail: failure.reason)
            }
        }
        throw FileSystemError(.untrustedServer)
    }

    /// By the names the user knows it, whatever ~/.ssh/config makes of them
    private var server: (host: String, port: Int) { (profile.host, profile.port ?? 22) }

    private func identity(_ seen: SeenKey) -> ServerIdentity { seen.key.identity(of: seen.isOwn ? server : nil) }

    private func launch(_ service: SSHCommand.Service, _ tool: SSHTool, _ knownTypes: [String]) throws -> Launch {
        try SSHCommand.launch(profile, service, tool: tool, approved: approved.withLock { $0 }, knownTypes: knownTypes) { [credentials, id = profile.id] in
            try await credentials.secret($0, for: id, rejected: $1, prompt: $2)
        }
    }
}

package final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    package init(_ value: Value) { self.value = value }
    package func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T { try lock.withLock { try body(&value) } }
}

extension Duration {
    package var seconds: Double { self / .seconds(1) }
}
