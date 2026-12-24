import Foundation
import NSpaceContracts

// Private concern: one connection. It owns the process, numbers the requests and matches the answers to them.
// All state lives on `queue`. Many requests can be on their way at once: that is what keeps a distant server fast.

typealias Answer = Promise<Reply>

final class Session: @unchecked Sendable {
    /// Larger than any packet OpenSSH accepts, so an honest answer always fits
    static let longestPacket = 256 * 1024 + 1024

    private let queue = DispatchQueue(label: "nspace.sftp", qos: .userInitiated)
    private let settings: SFTPSettings
    private let ready = Promise<Void>()

    // On the queue only
    private var child: ChildProcess?
    private var channel: Duplex?
    private var errors: Duplex?
    private var dialog: SSHDialog?
    private var folder: URL?
    private var questions: [Task<Void, Never>] = []
    private var openQuestions = 0
    private var inbound = Data()
    private var waiting: [UInt32: (answer: Answer, changes: Bool)] = [:]
    private var lastID: UInt32 = 0
    private var isReady = false
    private var isWindingDown = false
    private var end: FileSystemError?
    private var lastHeard = DispatchTime.now()
    private var isWatchingSilence = false

    /// Written before `start` returns, and never after
    private(set) var extensions = Extensions()
    private(set) var chunkSize = 32 * 1024

    private let state = NSLock()
    private var isOver = false
    /// False as soon as the connection is of no more use
    var isAlive: Bool { state.withLock { !isOver } }

    init(_ settings: SFTPSettings) { self.settings = settings }

    // MARK: Starting

    /// Returns once the server speaks SFTP. Throws `UnknownHostKey` when the user has to be asked about the server.
    func start(_ launch: Launch) async throws {
        queue.async { [self] in
            folder = launch.ssh?.folder
            do {
                let child = try ChildProcess(launch.path, launch.arguments, environment: launch.environment, on: queue) { [weak self] in
                    self?.childExited()
                }
                self.child = child
                attach(to: child, launch.ssh)
            } catch {
                finish(FileSystemError(.serverFailure, detail: (error as? LaunchFailure)?.reason))
            }
        }
        do {
            try await ready.value()
            if extensions.limits { try await readLimits() }
        } catch {
            stop()
            throw error
        }
    }

    private func attach(to child: ChildProcess, _ context: SSHContext?) {
        let errors = Duplex(child.errors, on: queue, received: { [weak self] in self?.dialog?.receive($0) }, ended: {})
        self.errors = errors
        dialog = SSHDialog(context, pid: child.pid, reply: { [weak self] in self?.reply($0) },
                           ask: { [weak self] in self?.ask($0, rejected: $1, prompt: $2, context) },
                           refuse: { [weak self] in self?.finish($0) })
        channel = Duplex(child.channel, on: queue, received: { [weak self] in self?.receive($0) },
                         ended: { [weak self] in self?.windDown() })
        var packet = PacketBuilder()
        packet.add(PacketType.initialize.rawValue)
        packet.add(UInt32(3))
        post(packet.bytes)
        lastHeard = .now()
        watchStart()
    }

    private func watchStart() {
        queue.asyncAfter(deadline: .now() + settings.connectLimit.seconds / 4) { [weak self] in
            guard let self, !isReady, end == nil else { return }
            // The user may take a while to find a password
            if openQuestions > 0 { lastHeard = .now() }
            if silence >= settings.connectLimit.seconds { return finish(FileSystemError(.timedOut)) }
            watchStart()
        }
    }

    private var silence: Double { Double(DispatchTime.now().uptimeNanoseconds - lastHeard.uptimeNanoseconds) / 1e9 }

    // MARK: Questions of ssh

    private func reply(_ line: String) { errors?.write(Data("\(line)\n".utf8)) }

    private func ask(_ kind: CredentialKind, rejected: Bool, prompt: ServerPrompt?, _ context: SSHContext?) {
        guard let context else { return reply("-") }
        openQuestions += 1
        questions.append(Task { [weak self] in
            let result: Result<Secret?, any Error>
            do { result = .success(try await context.secret(kind, rejected, prompt)) } catch { result = .failure(error) }
            self?.answered(result)
        })
    }

    private func answered(_ result: Result<Secret?, any Error>) {
        queue.async { [self] in
            openQuestions -= 1
            lastHeard = .now()
            guard end == nil else { return }
            switch result {
            case .success(let secret?):
                let bytes = secret.reveal()
                // ssh reads one line, so anything after it would be left for the next question
                guard !bytes.contains(where: { $0 == 0 || $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") }) else {
                    return finish(FileSystemError(.authenticationFailed))
                }
                errors?.write(Data("+".utf8) + bytes + Data("\n".utf8))
            case .success(nil):
                finish(FileSystemError(.authenticationRequired))
            case .failure(let error):
                finish(error as? FileSystemError ?? FileSystemError(.authenticationRequired))
            }
        }
    }

    // MARK: Requests

    /// Sends a request. `changes` marks one that alters something: when its answer is lost, the error says that it may have worked.
    func send(_ type: PacketType, changes: Bool = false, _ fill: (inout PacketBuilder) -> Void) -> Answer {
        var body = PacketBuilder()
        fill(&body)
        let answer = Answer(), bytes = body.bytes
        queue.async { [self] in
            if let end { return answer.finish(.failure(end)) }
            guard !isWindingDown else { return answer.finish(.failure(FileSystemError(.interrupted))) }
            if waiting.isEmpty { lastHeard = .now() }
            repeat { lastID &+= 1 } while waiting[lastID] != nil
            waiting[lastID] = (answer, changes)
            var packet = PacketBuilder()
            packet.add(type.rawValue)
            packet.add(lastID)
            post(packet.bytes + bytes)
            watchSilence()
        }
        return answer
    }

    func extended(_ name: String, changes: Bool = false, _ fill: (inout PacketBuilder) -> Void) -> Answer {
        send(.extended, changes: changes) {
            $0.add(name)
            fill(&$0)
        }
    }

    private func post(_ body: Data) {
        var length = PacketBuilder()
        length.add(UInt32(body.count))
        channel?.write(length.bytes + body)
    }

    /// Runs only while an answer is due, so an idle connection costs nothing
    private func watchSilence() {
        guard !isWatchingSilence else { return }
        isWatchingSilence = true
        check(after: settings.silenceLimit.seconds)
    }

    private func check(after delay: Double) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard !waiting.isEmpty, end == nil else {
                isWatchingSilence = false
                return
            }
            let left = settings.silenceLimit.seconds - silence
            if left <= 0 { finish(FileSystemError(.timedOut)) } else { check(after: left) }
        }
    }

    // MARK: Answers

    private func receive(_ data: Data) {
        guard end == nil else { return }
        lastHeard = .now()
        inbound.append(data)
        var position = inbound.startIndex
        while end == nil, inbound.endIndex - position >= 4 {
            let length = inbound[position..<position + 4].reduce(0) { $0 << 8 | Int($1) }
            // Looked at before the rest arrives: a false length must not make us wait or keep memory for it
            guard (1...Self.longestPacket).contains(length) else { return isReady ? breach() : noProtocol() }
            if !isReady, inbound.endIndex - position >= 5, inbound[position + 4] != PacketType.version.rawValue { return noProtocol() }
            guard inbound.endIndex - position >= 4 + length else { break }
            let packet = Data(inbound[position + 4..<position + 4 + length])
            position += 4 + length
            if isReady { deliver(packet) } else { begin(packet) }
        }
        if end == nil { inbound = Data(inbound[position...]) }
    }

    private func begin(_ packet: Data) {
        var parser = PacketParser(packet)
        _ = parser.byte()
        guard let version = parser.uint32(), let rest = parser.take(packet.count - 5), let extensions = Extensions(rest) else { return breach() }
        guard version == 3 else { return finish(FileSystemError(.unsupported, detail: "SFTP \(version)")) }
        self.extensions = extensions
        isReady = true
        removeFolder()
        ready.finish(.success(()))
    }

    private func deliver(_ packet: Data) {
        var parser = PacketParser(packet)
        guard let type = parser.byte(), let id = parser.uint32(), let body = parser.take(packet.count - 5),
              let reply = Reply(type: type, body: body),
              // Never asked, or answered already. What else it says cannot be trusted either.
              let (answer, _) = waiting.removeValue(forKey: id) else { return breach() }
        answer.finish(.success(reply))
    }

    private func breach() {
        finish(FileSystemError(.serverFailure, detail: String(localized: "The answer of the server does not follow the SFTP protocol.")))
    }

    private func noProtocol() {
        finish(FileSystemError(.serverFailure, detail: String(localized: "The server sent text where SFTP should begin. A startup file there, such as .bashrc, may print something.")))
    }

    private func readLimits() async throws {
        guard case .extended(let body) = try await extended("limits@openssh.com", { _ in }).value() else { return }
        var parser = PacketParser(body)
        guard parser.uint64() != nil, let read = parser.uint64(), let write = parser.uint64() else { return }
        // 0 means that the server does not say
        let own = UInt64(chunkSize)
        for limit in [read, write] where limit > 0 { chunkSize = Int(max(512, min(own, limit, UInt64(chunkSize)))) }
    }

    // MARK: Ending

    /// The server's side is closed. The process says why, if it ends soon.
    private func windDown() {
        guard end == nil, !isWindingDown else { return }
        isWindingDown = true
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.finishAsEnded() }
    }

    private func childExited() {
        // Its last answers and words may still be in the sockets
        channel?.readAll()
        errors?.readAll()
        finishAsEnded()
    }

    private func finishAsEnded() {
        guard end == nil else { return }
        if isReady { return finish(FileSystemError(.interrupted, detail: dialog?.lastWords)) }
        let reason = dialog?.reason() ?? FileSystemError(.interrupted)
        ready.finish(.failure(reason))
        finish(reason as? FileSystemError ?? FileSystemError(.untrustedServer))
    }

    /// Ends the connection. Nothing of it stays: process, sockets, timer and files.
    private func finish(_ error: FileSystemError, grace: Duration = .zero) {
        guard end == nil else { return }
        end = error
        state.withLock { isOver = true }
        ready.finish(.failure(error))
        for (answer, changes) in waiting.values {
            answer.finish(.failure(FileSystemError(error.code, effect: changes ? .unknown : .none, detail: error.detail)))
        }
        waiting = [:]
        inbound = Data()
        questions.forEach { $0.cancel() }
        questions = []
        channel?.close()
        errors?.close()
        child?.stop(after: grace)
        removeFolder()
    }

    /// Lets go. An ssh that listens leaves by itself, and says goodbye to the server.
    func stop() {
        queue.async { [self] in finish(FileSystemError(.interrupted), grace: .milliseconds(500)) }
    }

    /// Nothing secret is in it, and ssh reads it only while it connects
    private func removeFolder() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }

    /// For tests
    var processID: pid_t? { queue.sync { child?.pid } }
}
