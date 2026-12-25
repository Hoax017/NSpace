import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: one signed-in connection to the server. One caller at a time, who borrowed it from the pool.
//
// Commands and answers have no numbers, so an answer that is late or left over would pass for that of the next command. Whenever that
// could be, the connection is dropped: after an error, a silence or a cancel, and when something came that nobody asked for.

final class Control: @unchecked Sendable {
    let patience: FTPPatience
    private let channel: CheckedChannel
    private let isBroken = Locked(false)
    /// What the server showed on an earlier connection still counts
    let known: Locked<Known>

    struct Known: Sendable {
        var facts: Facts?
        var home: [RemoteLocation.Component] = []
        var refusesExtendedPassive = false
        /// Whether `LIST -a` gives hidden files, or is taken for the name of one
        var listing = Style.unknown
        /// What to add to a time in a list to have it in UTC
        var offset: TimeInterval?

        enum Style { case unknown, all, plain }
    }

    var facts: Facts { known.withLock { $0.facts ?? Facts() } }
    var home: [RemoteLocation.Component] { known.withLock { $0.home } }

    init(_ channel: CheckedChannel, _ known: Locked<Known>, _ patience: FTPPatience) {
        self.channel = channel
        self.known = known
        self.patience = patience
    }

    var isAlive: Bool { !isBroken.withLock { $0 } }

    /// At once, from anywhere. What waits for an answer fails.
    func drop() {
        isBroken.withLock { $0 = true }
        channel.close()
    }

    /// Whether it can take a command: alive, and nothing came that nobody asked for. A server that closed an idle connection says so.
    func isQuiet() async -> Bool {
        guard isAlive else { return false }
        return await channel.isQuiet()
    }

    // MARK: Commands

    /// Turns what went wrong with the connection into what the caller throws, and gives the connection up
    private func failure(_ error: any Error, at location: FileLocation, isChange: Bool) -> any Error {
        drop()
        return (error as? WireFailure)?.error(at: location, isChange: isChange) ?? error
    }

    func readReply(within limit: Duration) async throws -> Reply {
        let start = SuspendingClock.now
        func line() async throws -> Data {
            // A byte now and then must not keep us here
            let left = limit - (SuspendingClock.now - start)
            guard left > .zero else { throw WireFailure.silent }
            guard let line = try await channel.receiveLine(atMost: Reply.longestLine, within: left) else { throw WireFailure.broken }
            return line
        }
        let first = try await line()
        guard let (code, goesOn) = Reply.head(first) else { throw WireFailure.malformed }
        var lines = [Data(first.dropFirst(4))], isOpen = goesOn
        while isOpen {
            guard lines.count < Reply.mostLines else { throw WireFailure.tooLong }
            let next = try await line()
            isOpen = !(Reply.head(next).map { $0.code == code && !$0.goesOn } ?? false)
            lines.append(isOpen ? next : Data(next.dropFirst(4)))
        }
        // The server is about to close
        if code == 421 { isBroken.withLock { $0 = true } }
        return Reply(code: code, lines: lines)
    }

    /// One command and its answer. When it could have changed something and the answer does not come, the effect is unknown.
    /// It is never sent twice.
    func ask(_ verb: StaticString, _ argument: Data? = nil, at location: FileLocation, isChange: Bool = false, within limit: Duration? = nil) async throws -> Reply {
        let line = try Command.line(verb, argument)
        guard await isQuiet() else {
            drop()
            try Task.checkCancellation()
            throw FileSystemError(.interrupted, at: location)
        }
        do {
            try await channel.send(line, within: patience.silence)
            return try await readReply(within: limit ?? patience.silence)
        } catch {
            throw failure(error, at: location, isChange: isChange)
        }
    }

    // MARK: Beginning

    /// From the greeting to TLS. Throws the answer as it is when the server refuses.
    func greet(_ request: String?, at location: FileLocation) async throws {
        do {
            var greeting = try await readReply(within: patience.connecting)
            if greeting.code == 120 { greeting = try await readReply(within: patience.silence) }
            guard greeting.isDone else { throw Refusal(reply: greeting) }
            guard let request else { return }
            try await channel.send(Data((request + "\r\n").utf8), within: patience.silence)
            let answer = try await readReply(within: patience.connecting)
            guard answer.code == 234 || answer.code == 334 else {
                throw answer.code == 421 ? Refusal(reply: answer) : FileSystemError(.unsupported, at: location, detail: Message.noEncryption)
            }
            try await channel.secure(within: patience.connecting)
        } catch WireFailure.malformed, WireFailure.tooLong {
            drop()
            throw FileSystemError(.serverFailure, at: location, detail: Message.notFTP)
        } catch {
            throw Self.secured(failure(error, at: location, isChange: false), error)
        }
    }

    /// Says more about a handshake that failed than the wire can
    static func secured(_ shown: any Error, _ error: any Error) -> any Error {
        guard error as? WireFailure == .notSecure, let place = (shown as? FileSystemError)?.location else { return shown }
        return FileSystemError(.serverFailure, at: place, detail: Message.noAgreement)
    }

    /// After signing in: how to speak to this server, and where it put us
    func settle(isEncrypted: Bool, at location: FileLocation) async throws {
        if known.withLock({ $0.facts }) == nil {
            let facts = Facts(try await ask("FEAT", at: location))
            known.withLock { $0.facts = facts }
        }
        if isEncrypted {
            // The sockets would refuse to go on in the clear in any case. This is to say why.
            _ = try await ask("PBSZ", Data("0".utf8), at: location)
            let answer = try await ask("PROT", Data("P".utf8), at: location)
            guard answer.isDone else {
                drop()
                throw FileSystemError(.unsupported, at: location, detail: Message.openFiles)
            }
        }
        // Many servers are in UTF-8 without it and refuse the command, so its answer says nothing
        if facts.hasUTF8 { _ = try await ask("OPTS", Data("UTF8 ON".utf8), at: location) }
        if let wanted = facts.wantedFacts, !(try await ask("OPTS", wanted, at: location).isDone) { known.withLock { $0.facts?.hasMachineListing = false } }
        // Otherwise a server may change line ends inside a file
        let binary = try await ask("TYPE", Data("I".utf8), at: location)
        guard binary.isDone else {
            drop()
            throw binary.error(at: location)
        }
        if let folder = Answers.folder(try await ask("PWD", at: location)), folder.first == UInt8(ascii: "/") {
            let names = folder.split(separator: UInt8(ascii: "/")).map { ServerName.component(Data($0)) }
            known.withLock { $0.home = names.contains(nil) ? [] : names.compactMap { $0 } }
        }
    }

    // MARK: Data connections

    /// Opens a data connection, sends the command, and returns once the server begins
    func transfer(_ verb: StaticString, _ argument: Data? = nil, from offset: Int64 = 0, at location: FileLocation) async throws -> Transfer {
        let data = try await openData(at: location)
        do {
            if offset > 0 {
                let answer = try await ask("REST", Data(String(offset).utf8), at: location)
                guard answer.wantsMore else { throw FileSystemError(.unsupported, at: location, detail: answer.text) }
            }
            // Begun before the answer to the command, because some servers give it only after the handshake. The others find it waiting.
            let isEncrypted = data.isEncrypted
            let handshake = Task { [limit = patience.connecting] in if isEncrypted { try await data.secure(within: limit) } }
            do {
                let answer = try await ask(verb, argument, at: location)
                guard answer.isBeginning else {
                    // Without a beginning nobody knows what was sent
                    if answer.isDone { throw FileSystemError(.serverFailure, at: location, detail: answer.text) }
                    throw Refusal(reply: answer)
                }
            } catch {
                data.close()
                _ = await handshake.result
                throw error
            }
            do {
                try await withTaskCancellationHandler { try await handshake.value } onCancel: { data.close() }
            } catch {
                data.close()
                try Task.checkCancellation()
                // The server knows better what it did not like: many want the TLS session of the control connection
                let answer = error as? WireFailure == .untrusted ? nil : try? await readReply(within: .seconds(3))
                drop()
                if let answer, !answer.isDone { throw FileSystemError(.serverFailure, at: location, detail: answer.text) }
                throw Self.secured(failure(error, at: location, isChange: false), error)
            }
            return Transfer(control: self, data: data, location: location)
        } catch {
            data.close()
            // After REST and a refusal, the next transfer would begin in the middle
            if !(error is Refusal) || offset > 0 { drop() }
            throw error
        }
    }

    private func openData(at location: FileLocation) async throws -> CheckedChannel {
        var port: Int?
        if !known.withLock({ $0.refusesExtendedPassive }) {
            let answer = try await ask("EPSV", at: location)
            port = Answers.extendedPort(answer)
            if port == nil {
                guard !answer.isDone, answer.code != 421 else { throw unusable(answer, location) }
                known.withLock { $0.refusesExtendedPassive = true }
            }
        }
        if port == nil {
            let answer = try await ask("PASV", at: location)
            port = Answers.passivePort(answer)
            if port == nil { throw unusable(answer, location) }
        }
        do {
            return try await channel.companion(port: port ?? 0, within: patience.connecting)
        } catch {
            throw failure(error, at: location, isChange: false)
        }
    }

    private func unusable(_ answer: Reply, _ location: FileLocation) -> FileSystemError {
        drop()
        return FileSystemError(answer.code == 421 ? .interrupted : .unsupported, at: location, detail: Message.noPassive)
    }

    fileprivate func readFinalReply(at location: FileLocation) async throws -> Reply {
        do { return try await readReply(within: patience.work) } catch { throw failure(error, at: location, isChange: false) }
    }
}

/// The server said no to a command. Whoever sent it knows what that means.
struct Refusal: Error { let reply: Reply }

/// Bytes on their way over a data connection. After an end that was not read to the last byte, the control connection is dropped.
final class Transfer: Sendable {
    private let control: Control
    private let data: CheckedChannel
    private let location: FileLocation
    /// The last word of the server was read, so none is to come
    private let isAnswered = Locked(false)

    init(control: Control, data: CheckedChannel, location: FileLocation) {
        self.control = control
        self.data = data
        self.location = location
    }

    /// nil at the end
    func receive(upTo count: Int = 1 << 16) async throws -> Data? {
        do {
            return try await data.receive(upTo: count, within: control.patience.silence)
        } catch {
            if let reason = await reason(for: error) { throw reason }
            stop()
            throw (error as? WireFailure)?.error(at: location, isChange: false) ?? error
        }
    }

    /// When the data breaks off, the server says why on the other connection: a full disk, or a TLS session that it wants resumed
    private func reason(for error: any Error) async -> FileSystemError? {
        guard error as? WireFailure == .broken, let answer = try? await control.readReply(within: .seconds(3)), !answer.isDone else { return nil }
        isAnswered.withLock { $0 = true }
        data.close()
        return answer.error(at: location)
    }

    /// Whether the server ended the data itself. Only encryption can tell: see `CheckedChannel`.
    func endWasMeant() async throws -> Bool { try await data.endWasMeant() }

    func send(_ part: Data) async throws {
        do {
            try await data.send(part, within: control.patience.silence)
        } catch {
            data.close()
            try Task.checkCancellation()
            if let reason = await reason(for: error) { throw reason }
            control.drop()
            throw (error as? WireFailure)?.error(at: location, isChange: false) ?? error
        }
    }

    /// No more bytes from us. Throws unless the server says that it has them all.
    func finishSending() async throws {
        do {
            try await data.finish(within: control.patience.silence)
        } catch {
            data.close()
            control.drop()
            throw (error as? WireFailure)?.error(at: location, isChange: false) ?? error
        }
        try await finish()
    }

    /// The last word of the server about this transfer
    func finish() async throws {
        let answer = try await control.readFinalReply(at: location)
        isAnswered.withLock { $0 = true }
        data.close()
        guard answer.isDone else { throw answer.error(at: location) }
    }

    /// Ends an upload that nobody wants any more. It is answered once, whatever the server makes of it, and the connection stays.
    func cut(within limit: Duration) async {
        data.close()
        guard !isAnswered.withLock({ $0 }) else { return }
        if (try? await control.readReply(within: limit)) == nil { control.drop() }
    }

    /// Ends it early. Whether and how often the server still answers differs, so the control connection goes too.
    func stop() {
        data.close()
        control.drop()
    }
}
