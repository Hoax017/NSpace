import Foundation

// A small server that does what its script says, for what needs a real connection: silence, slowness, a connection
// that breaks halfway, and an answer that is lost after the work was done (V7b).
//
// It knows no protocol. A script is a list of steps, bytes in and bytes out:
//
//     try await ScriptedServer.run([.send("220 ready\r\n"), .receive(.line), .perform { _ in store.delete("a") }, .reset]) { server in
//         ... connect to 127.0.0.1, server.port ...
//         #expect(server.received() == Data("DELE a\r\n".utf8))
//         #expect(server.problems.isEmpty)
//     }
//
// Only this Mac can connect: it listens on 127.0.0.1, on a port the system chooses. A protocol with a second
// connection for the data (FTP) takes a second server, whose port goes into the script of the first.

public final class ScriptedServer: @unchecked Sendable {
    /// One thing that happened on a connection. Connections count from 0, in the order they came.
    public struct Event: Sendable, Equatable, CustomStringConvertible {
        public enum Kind: Sendable, Equatable {
            case connected
            /// All that came since the previous event of this connection: how the network cut it up does not show
            case received(Data)
            case sent(Data)
            /// The script waits for `release` with this name
            case holding(String)
            /// The client said that it sends nothing more, or left
            case clientClosed
            /// The client's side broke off without a goodbye
            case clientReset
            /// The server closed or reset the connection, as its script says
            case closed, reset
            /// The client did something the script does not allow
            case problem(String)
        }

        public let connection: Int
        public let kind: Kind

        public var description: String {
            let what = switch kind {
            case .connected: "connected"
            case .received(let data): "client: \(readable(data))"
            case .sent(let data): "server: \(readable(data))"
            case .holding(let name): "holding \(name)"
            case .clientClosed: "client closed"
            case .clientReset: "client reset"
            case .closed: "server closed"
            case .reset: "server reset"
            case .problem(let text): "PROBLEM: \(text)"
            }
            return "#\(connection) \(what)"
        }
    }

    public let port: UInt16

    private let script: @Sendable (Int) -> [Step]?
    private let listener: any DispatchSourceRead
    /// Guards everything below, and wakes the scripts that wait
    private let condition = NSCondition()
    private var log: [Event] = []
    private var open: [Int: Int32] = [:]
    private var released: Set<String> = []
    private var connections = 0
    private var isStopped = false

    /// `script` gives the steps for each connection, or nil for one that should not have come: it is reset, and is a problem.
    /// The server runs until `stop`, even when nobody holds it.
    public init(script: @escaping @Sendable (Int) -> [Step]?) throws {
        let (descriptor, port) = try Self.listen()
        self.port = port
        self.script = script
        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: DispatchQueue(label: "nspace.scripted-server"))
        listener.setEventHandler { [self] in accept(from: descriptor) }
        listener.setCancelHandler { Darwin.close(descriptor) }
        listener.activate()
    }

    /// One script for each connection expected, in order
    public convenience init(connections: [[Step]]) throws {
        try self.init { connections.indices.contains($0) ? connections[$0] : nil }
    }

    /// A server for the time of `body`, with one connection
    public static func run<T>(_ steps: [Step], _ body: (ScriptedServer) async throws -> T) async throws -> T {
        try await run(connections: [steps], body)
    }

    public static func run<T>(connections: [[Step]], _ body: (ScriptedServer) async throws -> T) async throws -> T {
        let server = try ScriptedServer(connections: connections)
        defer { server.stop() }
        return try await body(server)
    }

    /// Ends every connection, wherever its script is, and takes no more
    public func stop() {
        condition.withLock {
            isStopped = true
            // Wakes a script blocked in a system call. Its own thread closes the descriptor.
            // Both sides apart: SHUT_RDWR does nothing once the client has closed its own.
            for descriptor in open.values {
                shutdown(descriptor, SHUT_WR)
                shutdown(descriptor, SHUT_RD)
            }
            condition.broadcast()
        }
        listener.cancel()
    }

    /// Lets the scripts go on that wait, or will wait, at `.hold(name)`
    public func release(_ name: String) {
        condition.withLock {
            released.insert(name)
            condition.broadcast()
        }
    }

    // MARK: What happened

    public var events: [Event] { condition.withLock { log } }

    public func events(on connection: Int) -> [Event.Kind] { events.filter { $0.connection == connection }.map(\.kind) }

    /// Every byte the client sent on this connection, as far as the script has read
    public func received(on connection: Int = 0) -> Data {
        events(on: connection).reduce(into: Data()) { if case .received(let data) = $1 { $0 += data } }
    }

    /// Check that this is empty at the end of a test
    public var problems: [String] {
        events.compactMap { if case .problem = $0.kind { $0.description } else { nil } }
    }

    /// Connections that came, whether or not they are still open
    public var connectionCount: Int { condition.withLock { connections } }

    /// Connections the server has not let go of
    public var openConnections: Int { condition.withLock { open.count } }

    // MARK: Accepting

    private static func listen() throws -> (Int32, UInt16) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError.last }
        do {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let isReady = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 && Darwin.listen(descriptor, 64) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            }
            guard isReady, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0, fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
                throw POSIXError.last
            }
            return (descriptor, UInt16(bigEndian: address.sin_port))
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private func accept(from listener: Int32) {
        while true {
            let descriptor = Darwin.accept(listener, nil, nil)
            guard descriptor >= 0 else {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            // The listener's O_NONBLOCK is inherited. A write to a client that left must fail, not end the process.
            var on: Int32 = 1
            _ = fcntl(descriptor, F_SETFL, 0)
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
            let index: Int? = condition.withLock {
                guard !isStopped else { return nil }
                defer { connections += 1 }
                open[connections] = descriptor
                log.append(Event(connection: connections, kind: .connected))
                return connections
            }
            guard let index else { Darwin.close(descriptor); continue }
            // A thread each, because the steps block
            Thread.detachNewThread { [self] in serve(Connection(server: self, index: index, descriptor: descriptor)) }
        }
    }

    private func serve(_ connection: Connection) {
        do {
            if let steps = script(connection.index) {
                for step in steps { try step.run(connection) }
                try connection.close()
            } else {
                connection.note(.problem("a connection the script does not expect"))
                try connection.reset()
            }
        } catch {
            // The conversation is over, and the log says how
        }
        condition.withLock {
            open[connection.index] = nil
            // Under the lock, so that `stop` never meets a descriptor that already belongs to someone else
            Darwin.close(connection.descriptor)
        }
    }

    fileprivate func note(_ kind: Event.Kind, on connection: Int) {
        condition.withLock {
            guard !isStopped else { return }
            if case .received(let more) = kind, let last = log.lastIndex(where: { $0.connection == connection }),
               case .received(let before) = log[last].kind {
                log[last] = Event(connection: connection, kind: .received(before + more))
            } else {
                log.append(Event(connection: connection, kind: kind))
            }
        }
    }

    fileprivate var hasStopped: Bool { condition.withLock { isStopped } }

    /// Waits until the name is released, or for a time. Throws when the server stops.
    fileprivate func wait(for name: String?, until deadline: Date) throws {
        try condition.withLock {
            while !isStopped, name.map(released.contains) != true, deadline > Date() { _ = condition.wait(until: deadline) }
            if isStopped { throw Over() }
        }
    }
}

// MARK: - Scripts

extension ScriptedServer {
    /// Where a message of the client ends
    public struct Framing: Sendable {
        fileprivate enum Rule: Sendable {
            /// The length of the first whole message, or nil while more must come
            case length(@Sendable (Data) -> Int?)
            case end
        }

        fileprivate let rule: Rule

        public static func bytes(_ count: Int) -> Framing { whole { $0.count >= count ? count : nil } }

        /// Up to and with these bytes
        public static func through(_ mark: String) -> Framing {
            whole { data in data.range(of: Data(mark.utf8)).map { $0.upperBound - data.startIndex } }
        }

        public static let line = through("\n")

        /// Until the client closes its side. A client that breaks off has not finished its message, so the script ends there.
        public static let toEnd = Framing(rule: .end)

        /// For anything else, such as a header that gives the length of what follows: gets the bytes that are there, and
        /// returns the length of the first whole message, or nil while more must come
        public static func whole(_ length: @escaping @Sendable (Data) -> Int?) -> Framing { Framing(rule: .length(length)) }
    }

    /// One thing the server does. After the last one it does `close`.
    public struct Step: Sendable {
        fileprivate let run: @Sendable (Connection) throws -> Void

        // Bytes in

        /// Waits for a message. `perform` and `reply` get the last one.
        public static func receive(_ framing: Framing) -> Step { Step { try $0.receive(framing) } }

        /// Waits for exactly these bytes. Anything else is a problem in the log, and resets the connection.
        public static func expect(_ data: Data) -> Step { Step { try $0.expect(data) } }
        public static func expect(_ text: String) -> Step { expect(Data(text.utf8)) }

        // Bytes out

        public static func send(_ data: Data) -> Step { Step { try $0.send(data) } }
        public static func send(_ text: String) -> Step { send(Data(text.utf8)) }

        /// A slow answer: so many bytes at a time, with a pause before each part
        public static func send(_ data: Data, slowlyBy count: Int, every pause: Duration) -> Step {
            Step { connection in
                for start in stride(from: 0, to: data.count, by: max(1, count)) {
                    try connection.pause(pause)
                    try connection.send(Data(data.dropFirst(start).prefix(max(1, count))))
                }
            }
        }

        /// An answer made from the last message
        public static func reply(_ answer: @escaping @Sendable (Data) -> Data) -> Step { Step { try $0.send(answer($0.message)) } }

        /// What the request asks for, done on this side. With `.reset` or `.silence` next, its answer is lost.
        public static func perform(_ work: @escaping @Sendable (Data) -> Void) -> Step { Step { work($0.message) } }

        /// Steps that depend on the last message. A client may use one connection for all its requests or a new one for each, so a
        /// script that counts on their order on one connection fails now and then.
        public static func next(_ steps: @escaping @Sendable (Data) -> [Step]) -> Step {
            Step { connection in for step in steps(connection.message) { try step.run(connection) } }
        }

        // Misbehaving

        /// Says nothing for that time, and reads nothing
        public static func pause(_ duration: Duration) -> Step { Step { try $0.pause(duration) } }

        /// Says and reads nothing until the test calls `release` with this name. A client that sends much gets stuck too.
        public static func hold(_ name: String) -> Step { Step { try $0.hold(name) } }

        /// Never answers again, and leaves the connection open. What comes is read and logged, until the client leaves.
        public static let silence = Step { try $0.drain(); throw Over() }

        /// Ends in an orderly way: the client gets all that was sent, and then the end. What it still sends is logged.
        public static let close = Step { try $0.close() }

        /// Breaks the connection off. Bytes sent just before may be lost with it: to cut an answer at an exact place, use `close`.
        public static let reset = Step { try $0.reset() }

        /// The same steps again and again, until the client leaves
        public static func forever(_ steps: [Step]) -> Step {
            Step { connection in
                while !steps.isEmpty {
                    try connection.checkStopped()
                    for step in steps { try step.run(connection) }
                }
            }
        }
    }
}

/// The conversation is over. The log already says why.
private struct Over: Error {}

/// Used on its own thread only
private final class Connection {
    let index: Int
    let descriptor: Int32
    private let server: ScriptedServer
    /// Read but not yet asked for by a step
    private var buffer = Data()
    private var clientIsDone = false
    private(set) var message = Data()

    init(server: ScriptedServer, index: Int, descriptor: Int32) {
        self.server = server
        self.index = index
        self.descriptor = descriptor
    }

    func note(_ kind: ScriptedServer.Event.Kind) { server.note(kind, on: index) }

    func checkStopped() throws { if server.hasStopped { throw Over() } }

    /// Adds to the buffer. False once the client has closed its side.
    private func readMore() throws -> Bool {
        guard !clientIsDone else { return false }
        var part = [UInt8](repeating: 0, count: 1 << 16)
        var count: Int
        repeat { count = recv(descriptor, &part, part.count, 0) } while count < 0 && errno == EINTR
        try checkStopped()
        guard count >= 0 else {
            note(.clientReset)
            throw Over()
        }
        guard count > 0 else {
            clientIsDone = true
            note(.clientClosed)
            return false
        }
        note(.received(Data(part.prefix(count))))
        buffer += part.prefix(count)
        return true
    }

    func receive(_ framing: ScriptedServer.Framing) throws {
        switch framing.rule {
        case .end:
            while try readMore() {}
            take(buffer.count)
        case .length(let length):
            while true {
                if let count = length(buffer) { return take(min(max(0, count), buffer.count)) }
                guard try readMore() else { throw Over() }
            }
        }
    }

    func expect(_ expected: Data) throws {
        while buffer.count < expected.count, expected.starts(with: buffer) {
            guard try readMore() else {
                note(.problem("expected \(readable(expected)), and the client closed after \(readable(buffer))"))
                throw Over()
            }
        }
        guard buffer.starts(with: expected) else {
            note(.problem("expected \(readable(expected)), and got \(readable(buffer))"))
            try reset()
            return
        }
        take(expected.count)
    }

    private func take(_ count: Int) {
        message = Data(buffer.prefix(count))
        // A new Data, so that its indices begin at 0 again
        buffer = Data(buffer.dropFirst(count))
    }

    func send(_ data: Data) throws {
        guard !data.isEmpty else { return }
        // Noted first, or a test could see the client's answer to bytes that are not in the log yet
        note(.sent(data))
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else {
                    try checkStopped()
                    note(.clientReset)
                    throw Over()
                }
                sent += count
            }
        }
    }

    func pause(_ duration: Duration) throws {
        try server.wait(for: nil, until: Date(timeIntervalSinceNow: duration / .seconds(1)))
    }

    func hold(_ name: String) throws {
        note(.holding(name))
        try server.wait(for: name, until: .distantFuture)
    }

    func drain() throws { while try readMore() { buffer = Data() } }

    func close() throws {
        note(.closed)
        shutdown(descriptor, SHUT_WR)
        // Closing with unread bytes would reset the connection and could take the answer with it
        try drain()
        throw Over()
    }

    func reset() throws {
        note(.reset)
        var now = linger(l_onoff: 1, l_linger: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size))
        throw Over()
    }
}

/// Text where it is text, for a log a person reads. Long content is cut.
private func readable(_ data: Data) -> String {
    let text = String(data: data.prefix(200), encoding: .utf8)?.debugDescription
        ?? data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
    return data.count > 200 ? "\(text)... (\(data.count) bytes)" : text
}

extension POSIXError {
    fileprivate static var last: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
