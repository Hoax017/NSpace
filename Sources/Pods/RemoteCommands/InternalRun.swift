import Foundation
import NSpaceContracts
import NSpaceSSH

// Private concern: one run, from the first start of ssh to its last word

/// Follows the run across the starts of ssh: a server that is new to NSpace takes two
final class Run: @unchecked Sendable {
    let output = CommandOutput()
    let phases: AsyncStream<CommandPhase>
    private let report: AsyncStream<CommandPhase>.Continuation

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var session: Session?
    private var isStopped = false
    private var isOver = false

    init() { (phases, report) = AsyncStream.makeStream() }

    func begin(_ command: RemoteCommand, _ door: SSHDoor, _ settings: CommandSettings) {
        report.yield(.connecting)
        lock.withLock {
            task = Task {
                self.finish(await self.carryOut(command, door, settings))
            }
        }
    }

    private func carryOut(_ command: RemoteCommand, _ door: SSHDoor, _ settings: CommandSettings) async -> CommandOutcome {
        do {
            let script = try Script(command)
            let session = try await door.enter(.command(script.greeting), tool: settings.tool) { launch in
                let session = Session(script, self.output, settings)
                try self.keep(session)
                try await session.start(launch)
                return session
            }
            return await session.run { [report] in report.yield($0) }
        } catch let reason as CommandOutcome.Reason {
            return .notStarted(reason)
        } catch let error as FileSystemError {
            return .notStarted(lock.withLock { isStopped } ? .stopped : .connection(error))
        } catch {
            return .notStarted(error is CancellationError ? .stopped : .connection(FileSystemError(.serverFailure)))
        }
    }

    private func keep(_ session: Session) throws {
        try lock.withLock {
            guard !isStopped else { throw CancellationError() }
            self.session = session
        }
    }

    func finish(_ outcome: CommandOutcome) {
        guard lock.withLock({ () -> Bool in defer { isOver = true }; return !isOver }) else { return }
        output.close()
        report.yield(.finished(outcome))
        report.finish()
    }

    func stop() {
        let (task, session) = lock.withLock { () -> (Task<Void, Never>?, Session?) in
            isStopped = true
            return isOver ? (nil, nil) : (self.task, self.session)
        }
        // First the session, which knows whether the command was sent. Then what may be waiting for the user.
        session?.stop()
        task?.cancel()
    }

    /// Returns once its ssh is gone, which takes two seconds at most. For quitting: an ssh left alone would wait for the command.
    func stopAndWait() async {
        stop()
        await lock.withLock { session }?.waitUntilGone()
    }

    var processID: pid_t? { lock.withLock { session }?.processID }
}

/// One ssh. All state lives on `queue`.
private final class Session: @unchecked Sendable {
    /// Text that comes before the shell answers, such as a greeting from a startup file. A server that sends more has no shell for us.
    private static let mostNoise = 64 * 1024
    /// 64 KB each. Between two rounds a click on Stop gets its turn.
    private static let burst = 8

    private let queue = DispatchQueue(label: "nspace.command", qos: .userInitiated)
    private let script: Script
    private let output: CommandOutput
    private let limit: Duration
    private let ready = Once<Result<Void, any Error>>()
    private let ended = Once<CommandOutcome>()
    private let gone = Once<Void>()

    private var child: ChildProcess?
    private var channel: Duplex?
    private var conversation: SSHConversation?
    private var folder: URL?
    private var noise = Data()
    private var reader: MarkReader
    private var isReady = false
    private var wasSent = false
    private var status: Int?
    private var foundNoFolder = false
    private var isOver = false
    private var lastHeard = DispatchTime.now()
    private var report: ((CommandPhase) -> Void)?

    init(_ script: Script, _ output: CommandOutput, _ settings: CommandSettings) {
        self.script = script
        self.output = output
        limit = settings.connectLimit
        reader = MarkReader(script.mark)
    }

    var processID: pid_t? { queue.sync { child?.pid } }

    // MARK: Until the shell answers

    /// Returns once there is a POSIX shell that waits for the command. Nothing of the command has been sent then.
    func start(_ launch: Launch) async throws {
        queue.async { [self] in
            folder = launch.ssh?.folder
            guard !isOver else { return removeFolder() }
            do {
                let child = try ChildProcess(launch.path, launch.arguments, environment: launch.environment, on: queue) { [weak self] in
                    self?.childExited()
                }
                self.child = child
                conversation = SSHConversation(with: child, launch.ssh, on: queue, burst: Self.burst,
                                               heard: { [weak self] in self?.lastHeard = .now() }, refuse: { [weak self] in self?.fail($0) })
                channel = Duplex(child.channel, on: queue, burst: Self.burst, received: { [weak self] in self?.receive($0) },
                                 ended: { [weak self] in self?.windDown() })
                lastHeard = .now()
                watchStart()
            } catch {
                fail(FileSystemError(.serverFailure, detail: (error as? LaunchFailure)?.reason))
            }
        }
        try await withTaskCancellationHandler { try await ready.value().get() } onCancel: { stop() }
    }

    private func watchStart() {
        queue.asyncAfter(deadline: .now() + limit.seconds / 4) { [weak self] in
            guard let self, !isReady, !isOver else { return }
            // The user may take a while to find a password
            if conversation?.openQuestions ?? 0 > 0 { lastHeard = .now() }
            let silence = Double(DispatchTime.now().uptimeNanoseconds - lastHeard.uptimeNanoseconds) / 1e9
            if silence >= limit.seconds { return fail(CommandOutcome.Reason.silent) }
            watchStart()
        }
    }

    private func greet(_ data: Data) {
        lastHeard = .now()
        noise.append(data)
        guard let answer = noise.range(of: script.ready) else {
            if noise.count > Self.mostNoise { fail(CommandOutcome.Reason.noShell(saidByServer)) }
            return
        }
        let rest = Data(noise[answer.upperBound...])
        noise = Data()
        isReady = true
        // ssh has asked all it will ask. From here its standard error is that of the command.
        conversation?.output = { [output] in output.append($0, from: .errors) }
        removeFolder()
        ready.finish(.success(()))
        if !rest.isEmpty { receive(rest) }
    }

    private var saidByServer: String? {
        let words = conversation?.lastWords ?? String(decoding: noise.suffix(1000), as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init)
        return words.map { UntrustedText.display(String($0.prefix(300))) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    // MARK: Running

    func run(_ report: @escaping @Sendable (CommandPhase) -> Void) async -> CommandOutcome {
        queue.async { [self] in
            guard !isOver else { return }
            self.report = report
            wasSent = true
            channel?.write(script.body)
            report(.running)
        }
        return await ended.value()
    }

    private func receive(_ data: Data) {
        guard !isOver else { return }
        guard isReady else { return greet(data) }
        for piece in reader.read(data) {
            switch piece {
            case .output(let data): output.append(data, from: .output)
            case .word(let word): note(word)
            }
        }
    }

    private func note(_ word: String) {
        guard status == nil else { return }
        if word == "folder" {
            foundNoFolder = true
        } else if word.hasPrefix("end "), let number = Int(word.dropFirst(4)) {
            status = number
            // Usually ssh ends at the same moment. If not, something is left that writes to it.
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !isOver else { return }
                report?(.lingering(number))
            }
        }
    }

    // MARK: Ending

    private func windDown() {
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.finishAsEnded() }
    }

    private func childExited() {
        channel?.readAll()
        conversation?.readAll()
        finishAsEnded()
        gone.finish(())
    }

    func waitUntilGone() async { await gone.value() }

    private func finishAsEnded() {
        guard !isOver else { return }
        if isReady { return finish(outcome(orElse: wasSent ? .connectionLost : .notStarted(.connection(FileSystemError(.interrupted))))) }
        // 255 is ssh's own. Any other status comes from what the server ran in place of our shell.
        if let code = child?.exitCode, code != 255 { return fail(CommandOutcome.Reason.noShell(saidByServer)) }
        if conversation?.lastWords?.contains("request failed on channel") == true { return fail(CommandOutcome.Reason.noShell(nil)) }
        fail(conversation?.reason() ?? FileSystemError(.interrupted))
    }

    /// What the server said itself counts, however the connection ended
    private func outcome(orElse other: CommandOutcome) -> CommandOutcome {
        if let status { return .exited(status) }
        return foundNoFolder ? .notStarted(.folder) : other
    }

    private func fail(_ error: any Error) {
        ready.finish(.failure(error))
        finish(.notStarted(error as? CommandOutcome.Reason ?? .connection(error as? FileSystemError ?? FileSystemError(.untrustedServer))))
    }

    /// Nothing of the connection stays: process, sockets and files
    private func finish(_ outcome: CommandOutcome) {
        guard !isOver else { return }
        isOver = true
        output.append(reader.rest(), from: .output)
        ready.finish(.failure(CancellationError()))
        ended.finish(outcome)
        channel?.close()
        conversation?.close()
        if let child { child.stop(after: .zero) } else { gone.finish(()) }
        removeFolder()
    }

    func stop() {
        queue.async { [self] in finish(outcome(orElse: wasSent ? .stopped : .notStarted(.stopped))) }
    }

    private func removeFolder() {
        if let folder { try? FileManager.default.removeItem(at: folder) }     // Our own, and without a secret in it
        folder = nil
    }
}

/// A value that arrives once, for one that waits. What comes later is ignored.
private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Value?
    private var waiting: CheckedContinuation<Value, Never>?

    func finish(_ value: Value) {
        let waiting = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            guard result == nil else { return nil }
            result = value
            defer { self.waiting = nil }
            return self.waiting
        }
        waiting?.resume(returning: value)
    }

    func value() async -> Value {
        await withCheckedContinuation { continuation in
            let known = lock.withLock { () -> Value? in
                if result == nil { waiting = continuation }
                return result
            }
            if let known { continuation.resume(returning: known) }
        }
    }
}
