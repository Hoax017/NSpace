import Foundation
import NSpaceContracts

// Private concern: having one live connection, made when first needed and shared by everyone who calls meanwhile

final class Connector: Sendable {
    private struct State {
        var session: Session?
        var opening: Opening?
        /// Keys the user accepted, for as long as this provider lives. By host, as ssh spells it.
        var approved: [String: HostKey] = [:]
    }

    private final class Opening: @unchecked Sendable {
        let result = Promise<Session>()
        // Under the lock of the state
        var task: Task<Void, Never>?
        var callers = 0
    }

    private let profile: ConnectionProfile
    private let credentials: any CredentialSource
    private let trust: any ServerTrust
    private let settings: SFTPSettings
    private let state = Locked(State())

    init(profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust, settings: SFTPSettings) {
        self.profile = profile
        self.credentials = credentials
        self.trust = trust
        self.settings = settings
    }

    /// Readers and writers keep the connector, so a connection lives as long as anyone uses it
    deinit { disconnect() }

    func session() async throws -> Session {
        try Task.checkCancellation()
        let (session, opening) = state.withLock { state -> (Session?, Opening?) in
            if let session = state.session, session.isAlive { return (session, nil) }
            state.session = nil
            let opening = state.opening ?? Opening()
            opening.callers += 1
            if state.opening == nil {
                state.opening = opening
                opening.task = Task { await self.open(opening) }
            }
            return (nil, opening)
        }
        if let session { return session }
        guard let opening else { throw FileSystemError(.interrupted) }
        do {
            return try await opening.result.value()
        } catch {
            // The last one to leave turns off the light
            state.withLock { state in
                opening.callers -= 1
                guard opening.callers == 0, state.opening === opening else { return }
                opening.task?.cancel()
                state.opening = nil
            }
            throw error
        }
    }

    private func open(_ opening: Opening) async {
        let result: Result<Session, any Error>
        do { result = .success(try await connect()) } catch { result = .failure(error) }
        let isWanted = state.withLock { state in
            guard state.opening === opening else { return false }
            state.opening = nil
            state.session = try? result.get()
            return true
        }
        if !isWanted, case .success(let session) = result { session.stop() }
        opening.result.finish(isWanted ? result : .failure(FileSystemError(.interrupted)))
    }

    private func connect() async throws -> Session {
        // One more round for every server on the way that is new: jump hosts have keys too
        for _ in 0..<8 {
            let session = Session(settings)
            do {
                try await session.start(try launch())
                return session
            } catch let unknown as UnknownHostKey {
                let key = unknown.key
                // Accepted, given to ssh, and still unknown to it
                guard state.withLock({ $0.approved[key.host] }) != key else { throw FileSystemError(.untrustedServer) }
                let isTrusted = await trust.isTrusted(key.identity, for: profile.id)
                try Task.checkCancellation()
                guard isTrusted else { throw FileSystemError(.untrustedServer) }
                state.withLock { $0.approved[key.host] = key }
            } catch let failure as LaunchFailure {
                throw FileSystemError(.serverFailure, detail: failure.reason)
            }
        }
        throw FileSystemError(.untrustedServer)
    }

    private func launch() throws -> Launch {
        switch settings.route {
        case .program(let path, let arguments):
            return Launch(path: path, arguments: arguments, environment: ProcessInfo.processInfo.environment)
        case .ssh(let tool):
            return try SSHCommand.launch(profile, tool: tool, approved: state.withLock { $0.approved }) { [credentials, id = profile.id] in
                try await credentials.secret($0, for: id, rejected: $1)
            }
        }
    }

    func disconnect() {
        let (session, opening) = state.withLock { state in
            defer {
                state.session = nil
                state.opening = nil
            }
            return (state.session, state.opening)
        }
        session?.stop()
        opening?.task?.cancel()
        opening?.result.finish(.failure(FileSystemError(.interrupted)))
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T { try lock.withLock { try body(&value) } }
}
