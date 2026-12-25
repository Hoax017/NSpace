import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: having as few connections as possible, and signing in

final class Pool: @unchecked Sendable {
    private struct Idle {
        let control: Control
        let since: SuspendingClock.Instant
    }

    /// What becomes of a caller who waits
    private enum Turn { case take(Control), tryAgain, giveUp }

    /// An idle connection is given up after this long. Servers do the same, and count each one against the user.
    private static let idleLimit: Duration = .seconds(60)
    private static let mostIdle = 2

    private let server: ChannelServer
    private let request: String?
    private let user: Data?
    private let connection: ConnectionID
    private let credentials: any CredentialSource
    private let trust: any ServerTrust
    private let patience: FTPPatience
    /// One at a time signs in, so the user is asked once
    private let door = Gate(1)

    private let lock = NSLock()
    // Guarded by the lock
    private var idle: [Idle] = []
    private var busy: [ObjectIdentifier: Control] = [:]
    private var waiting: [(key: UUID, wake: CheckedContinuation<Turn, Never>)] = []
    private var secret: Secret?
    /// The secret above was right once
    private var hasSignedIn = false
    /// Grows with every disconnect: what was opened before is not used again
    private var era = 0
    private var known = Locked(Control.Known())

    init(_ profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust, patience: FTPPatience) throws {
        let isEncrypted = profile.kind == "ftps", isImplicit = isEncrypted && profile.options["implicitTLS"] == "true"
        request = isEncrypted && !isImplicit ? "AUTH TLS" : nil
        let protection: ChannelServer.Protection = !isEncrypted ? .none : isImplicit ? .fromTheStart : .after(request: "AUTH TLS")
        guard ["ftp", "ftps"].contains(profile.kind),
              let server = ChannelServer(connection: profile.id, name: profile.host, port: profile.port ?? (isImplicit ? 990 : 21), protection: protection),
              profile.user.map({ Command.canHold(Data($0.utf8)) }) != false else { throw FileSystemError(.invalidRequest) }
        self.server = server
        user = profile.user.map { Data($0.utf8) }
        connection = profile.id
        self.credentials = credentials
        self.trust = trust
        self.patience = patience
    }

    deinit { disconnect() }

    private var isEncrypted: Bool { if case .none = server.protection { false } else { true } }
    private var place: FileLocation { .remote(RemoteLocation(connection: connection)) }

    // MARK: Lending

    /// A connection for one caller, to be given back
    func borrow() async throws -> Control {
        var hasPaused = false
        while true {
            if let control = try await takeIdle() { return control }
            do {
                return try await connect()
            } catch let refusal as Crowded {
                switch await waitForOne() {
                case .take(let control): return control
                case .tryAgain: continue
                case .giveUp:
                    try Task.checkCancellation()
                    // The server may not have noticed yet that one of ours has ended
                    guard hasPaused || lock.withLock({ !busy.isEmpty }) else {
                        hasPaused = true
                        try await Task.sleep(for: .seconds(1))
                        continue
                    }
                    throw FileSystemError(.throttled, at: place, detail: refusal.text.isEmpty ? Message.crowded : refusal.text)
                }
            }
        }
    }

    private func takeIdle() async throws -> Control? {
        while true {
            try Task.checkCancellation()
            let next = lock.withLock { () -> Idle? in
                guard let next = idle.popLast() else { return nil }
                busy[ObjectIdentifier(next.control)] = next.control
                return next
            }
            guard let next else { return nil }
            if await isUsable(next) { return next.control }
            next.control.drop()
            giveBack(next.control)
        }
    }

    private func isUsable(_ one: Idle) async -> Bool {
        guard await one.control.isQuiet() else { return false }
        // A connection that broke without a word shows only when it is used, and the first command may be one that changes something
        if .now - one.since < .seconds(5) { return true }
        return (try? await one.control.ask("NOOP", at: place, within: patience.cleaning)) != nil && one.control.isAlive
    }

    /// Also for one that is broken
    func giveBack(_ control: Control) {
        let (wake, turn, extra) = lock.withLock { () -> (CheckedContinuation<Turn, Never>?, Turn, Control?) in
            guard busy.removeValue(forKey: ObjectIdentifier(control)) != nil else { return (nil, .giveUp, nil) }
            if !waiting.isEmpty {
                let wake = waiting.removeFirst().wake
                guard control.isAlive else { return (wake, .tryAgain, nil) }
                busy[ObjectIdentifier(control)] = control
                return (wake, .take(control), nil)
            }
            guard control.isAlive else { return (nil, .giveUp, nil) }
            idle.append(Idle(control: control, since: .now))
            return (nil, .giveUp, idle.count > Self.mostIdle ? idle.removeFirst().control : nil)
        }
        extra?.drop()
        if let wake { return wake.resume(returning: turn) }
        guard control.isAlive else { return }
        Task.detached { [weak self] in
            try? await Task.sleep(for: Self.idleLimit + .seconds(1), clock: .suspending)
            self?.dropIdle()
        }
    }

    private func dropIdle() {
        let old = lock.withLock {
            let old = idle.filter { .now - $0.since > Self.idleLimit }
            idle.removeAll { .now - $0.since > Self.idleLimit }
            return old
        }
        for one in old { one.control.drop() }
    }

    /// The server allows no more, so somebody has to finish first
    private func waitForOne() async -> Turn {
        let key = UUID()
        @Sendable func stopWaiting() {
            let wake = lock.withLock { () -> CheckedContinuation<Turn, Never>? in
                guard let index = waiting.firstIndex(where: { $0.key == key }) else { return nil }
                return waiting.remove(at: index).wake
            }
            wake?.resume(returning: .giveUp)
        }
        let timer = Task.detached { [limit = patience.crowd] in
            try await Task.sleep(for: limit)
            stopWaiting()
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { wake in
                let isPointless = lock.withLock {
                    if Task.isCancelled || busy.isEmpty { return true }
                    waiting.append((key, wake))
                    return false
                }
                if isPointless { wake.resume(returning: .giveUp) }
            }
        } onCancel: {
            stopWaiting()
        }
    }

    func disconnect() {
        let (all, waiters) = lock.withLock {
            let all = idle.map(\.control) + Array(busy.values), waiters = waiting.map(\.wake)
            idle = []
            busy = [:]
            waiting = []
            secret = nil
            hasSignedIn = false
            era += 1
            known = Locked(Control.Known())
            return (all, waiters)
        }
        for one in all { one.drop() }
        for wake in waiters { wake.resume(returning: .giveUp) }
    }

    // MARK: Signing in

    /// The server refuses for the number of connections, and not for the password
    private struct Crowded: Error { let text: String }

    private func connect() async throws -> Control {
        try await door.enter()
        defer { door.leave() }
        // Somebody may have finished meanwhile
        if let free = lock.withLock({ () -> Control? in
            guard let next = idle.last, .now - next.since < .seconds(5) else { return nil }
            idle.removeLast()
            busy[ObjectIdentifier(next.control)] = next.control
            return next.control
        }) {
            if await free.isQuiet() { return free }
            free.drop()
            giveBack(free)
        }

        let era = lock.withLock { self.era }
        var isRejected = false
        for _ in 0..<4 {
            let control = try await open()
            do {
                guard try await signIn(control, isRejected: &isRejected) else {
                    // Either the password was wrong, or the user took longer to type it than the server waits. Both begin anew.
                    control.drop()
                    continue
                }
                try await control.settle(isEncrypted: isEncrypted, at: place)
            } catch {
                control.drop()
                throw error
            }
            let isWanted = lock.withLock {
                guard self.era == era else { return false }
                hasSignedIn = true
                busy[ObjectIdentifier(control)] = control
                return true
            }
            guard isWanted else {
                control.drop()
                throw FileSystemError(.interrupted, at: place)
            }
            return control
        }
        throw FileSystemError(.authenticationFailed, at: place)
    }

    private func open() async throws -> Control {
        let channel: CheckedChannel
        do {
            channel = try await CheckedChannel.open(to: server, trust: trust, within: patience.connecting)
        } catch let failure as WireFailure {
            throw Control.secured(failure.error(at: place, isChange: false), failure)
        }
        let control = Control(channel, lock.withLock { known }, patience)
        do {
            try await control.greet(request, at: place)
        } catch let refusal as Refusal {
            control.drop()
            if refusal.reply.saysCrowded { throw Crowded(text: refusal.reply.text) }
            throw FileSystemError(.serverFailure, at: place, detail: refusal.reply.text)
        }
        return control
    }

    /// False when it is worth another try on a new connection
    private func signIn(_ control: Control, isRejected: inout Bool) async throws -> Bool {
        var answer = try await control.ask("USER", user ?? Data("anonymous".utf8), at: place)
        var usedSecret = false
        if answer.code == 331 {
            let password: Data
            if user != nil {
                let (known, isNew) = try await knownPassword(isRejected: isRejected)
                password = known
                usedSecret = true
                if isNew, !(await control.isQuiet()) {
                    isRejected = false      // It was never sent
                    return false
                }
            } else {
                password = Data("anonymous@".utf8)
            }
            // A password that holds the end of a line would be cut there, and its rest sent as a command
            guard Command.canHold(password) else {
                lock.withLock { secret = nil }
                throw FileSystemError(.authenticationFailed, at: place)
            }
            answer = try await control.ask("PASS", password, at: place)
        }
        if answer.isDone { return true }
        // A right password that is refused now, next to a connection that has it, is one connection too many
        let isOneTooMany = lock.withLock { hasSignedIn && !(busy.isEmpty && idle.isEmpty) }
        if answer.saysCrowded || isOneTooMany { throw Crowded(text: answer.text) }
        if answer.wantsMore { throw FileSystemError(.unsupported, at: place, detail: Message.account) }
        guard usedSecret, answer.code == 530 || answer.code == 430 else {
            throw FileSystemError(user == nil ? .authenticationRequired : .authenticationFailed, at: place, detail: answer.text)
        }
        lock.withLock {
            secret = nil
            hasSignedIn = false
        }
        isRejected = true
        return false
    }

    private func knownPassword(isRejected: Bool) async throws -> (Data, isNew: Bool) {
        if let secret = lock.withLock({ secret }) { return (secret.reveal(), false) }
        let answer: Secret?
        do {
            answer = try await credentials.secret(.password, for: connection, rejected: isRejected)
        } catch let error as FileSystemError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FileSystemError(.authenticationRequired, at: place, detail: error.localizedDescription)
        }
        try Task.checkCancellation()
        guard let answer else { throw FileSystemError(isRejected ? .authenticationFailed : .authenticationRequired, at: place) }
        lock.withLock { secret = answer }
        return (answer.reveal(), true)
    }
}
