import Foundation
import NSpaceContracts
import NSpaceSSH

// Private concern: having one live connection, made when first needed and shared by everyone who calls meanwhile

final class Connector: Sendable {
    private struct State {
        var session: Session?
        var opening: Opening?
    }

    private final class Opening: @unchecked Sendable {
        let result = Promise<Session>()
        // Under the lock of the state
        var task: Task<Void, Never>?
        var callers = 0
    }

    private let settings: SFTPSettings
    private let door: SSHDoor
    private let state = Locked(State())

    init(profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust, settings: SFTPSettings) {
        self.settings = settings
        door = SSHDoor(profile: profile, credentials: credentials, trust: trust)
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
        switch settings.route {
        case .program(let path, let arguments):
            return try await start(Launch(path: path, arguments: arguments, environment: ProcessInfo.processInfo.environment))
        case .ssh(let tool):
            return try await door.enter(.sftp, tool: tool) { try await start($0) }
        }
    }

    private func start(_ launch: Launch) async throws -> Session {
        let session = Session(settings)
        try await session.start(launch)
        return session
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
