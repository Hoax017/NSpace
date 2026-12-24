import Foundation
import NSpaceTestSupport
import Synchronization
import Testing

/// A plain connection to 127.0.0.1 that knows no protocol. Blocking calls run on a thread of their own.
private final class Client: Sendable {
    enum Ending: Error, Equatable { case refused, broken(Int32) }

    private let descriptor: Int32

    init(_ port: UInt16) throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = port.bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { throw Ending.refused }
    }

    deinit { close(descriptor) }

    private func blocking<T: Sendable>(_ body: @escaping @Sendable (Int32) throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread { [self] in continuation.resume(with: Result { try body(descriptor) }) }
            }
        } onCancel: { leave() }
    }

    func send(_ data: Data) async throws {
        try await blocking { descriptor in
            var sent = 0
            while sent < data.count {
                let count = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress! + sent, data.count - sent, 0) }
                guard count >= 0 else { throw Ending.broken(errno) }
                sent += count
            }
        }
    }

    func send(_ text: String) async throws { try await send(Data(text.utf8)) }

    /// The next bytes, empty at the end
    func read(upTo limit: Int = 1 << 16) async throws -> Data {
        try await blocking { descriptor in
            var part = [UInt8](repeating: 0, count: limit)
            let count = recv(descriptor, &part, limit, 0)
            guard count >= 0 else { throw Ending.broken(errno) }
            return Data(part.prefix(count))
        }
    }

    func read(exactly count: Int) async throws -> String {
        var data = Data()
        while data.count < count {
            let part = try await read(upTo: count - data.count)
            if part.isEmpty { break }
            data += part
        }
        return String(decoding: data, as: UTF8.self)
    }

    func readToEnd() async throws -> Data {
        var data = Data()
        while true {
            let part = try await read()
            if part.isEmpty { return data }
            data += part
        }
    }

    func finishSending() { shutdown(descriptor, SHUT_WR) }
    /// Both sides apart: SHUT_RDWR does nothing once one of them is closed
    func leave() { shutdown(descriptor, SHUT_WR); shutdown(descriptor, SHUT_RD) }
}

@Suite(.timeLimit(.minutes(5))) struct ScriptedServerTests {
    @Test func aConversationFollowsTheScriptAndIsLogged() async throws {
        let script: [ScriptedServer.Step] = [
            .send("ready\n"), .expect("HELLO\n"), .receive(.bytes(3)), .reply { Data($0.reversed()) }, .receive(.line), .send("bye"),
        ]
        try await ScriptedServer.run(script) { server in
            let client = try Client(server.port)
            #expect(try await client.read(exactly: 6) == "ready\n")
            // In one go: what a step does not take waits for the next one
            try await client.send("HELLO\nabcQUIT\n")
            #expect(try await client.readToEnd() == Data("cbabye".utf8))
            client.leave()
            #expect(await eventually { server.openConnections == 0 })
            #expect(server.received() == Data("HELLO\nabcQUIT\n".utf8))
            #expect(server.events.map(\.description) == [
                "#0 connected", #"#0 server: "ready\n""#, #"#0 client: "HELLO\nabcQUIT\n""#, #"#0 server: "cba""#, #"#0 server: "bye""#,
                "#0 server closed", "#0 client closed",
            ])
            #expect(server.problems.isEmpty)
        }
    }

    @Test func aMessageCanGiveItsOwnLength() async throws {
        let framing = ScriptedServer.Framing.whole { data in
            data.first.flatMap { data.count > Int($0) ? Int($0) + 1 : nil }
        }
        try await ScriptedServer.run([.receive(framing), .reply { $0.dropFirst() }, .receive(framing), .reply { $0.dropFirst() }]) { server in
            let client = try Client(server.port)
            try await client.send(Data([3, 65]))
            try await client.send(Data([66, 67, 1, 68]))
            #expect(try await client.readToEnd() == Data("ABCD".utf8))
        }
    }

    @Test func aSilentServerNoticesThatTheClientGaveUp() async throws {
        try await ScriptedServer.run([.receive(.line), .silence]) { server in
            let client = try Client(server.port)
            try await client.send("LIST\n")
            let answer = Task { try await client.read() }
            try await client.send("still there?")
            #expect(await eventually { server.received() == Data("LIST\nstill there?".utf8) })
            #expect(server.openConnections == 1)
            answer.cancel()
            #expect(try await answer.value.isEmpty)
            #expect(await eventually { server.openConnections == 0 })
            #expect(server.events(on: 0).last == .clientClosed)
        }
    }

    @Test func aHeldAnswerComesWhenTheTestSaysSo() async throws {
        try await ScriptedServer.run([.receive(.line), .hold("answer"), .send("done")]) { server in
            let client = try Client(server.port)
            try await client.send("LIST\n")
            #expect(await eventually { server.events(on: 0).last == .holding("answer") })
            server.release("something else")
            #expect(server.events(on: 0).last == .holding("answer"))
            server.release("answer")
            #expect(try await client.readToEnd() == Data("done".utf8))
        }
    }

    @Test func aSlowAnswerTakesItsTime() async throws {
        try await ScriptedServer.run([.send(Data("0123456789".utf8), slowlyBy: 4, every: .milliseconds(20))]) { server in
            let start = ContinuousClock.now
            let client = try Client(server.port)
            #expect(try await client.readToEnd() == Data("0123456789".utf8))
            #expect(ContinuousClock.now - start >= .milliseconds(55))
            #expect(server.events(on: 0).prefix(4) == [
                .connected, .sent(Data("0123".utf8)), .sent(Data("4567".utf8)), .sent(Data("89".utf8)),
            ])
        }
    }

    @Test func aDownloadCanStopHalfway() async throws {
        try await ScriptedServer.run([.receive(.line), .send("size 10\n01234"), .close]) { server in
            let client = try Client(server.port)
            try await client.send("GET\n")
            // Exactly the half, and then the end
            #expect(try await client.readToEnd() == Data("size 10\n01234".utf8))
        }
    }

    @Test func anUploadCanBreakHalfway() async throws {
        try await ScriptedServer.run([.receive(.bytes(1000)), .reset]) { server in
            let client = try Client(server.port)
            // Far more than the buffers between the two can hold
            await #expect(throws: Client.Ending.self) { try await client.send(Data(count: 32 << 20)) }
            #expect(await eventually { server.openConnections == 0 })
            #expect(server.received().count >= 1000 && server.received().count < 32 << 20)
            #expect(server.events(on: 0).last == .reset)
        }
    }

    @Test func aClientThatBreaksOffHasNotFinishedItsMessage() async throws {
        let stored = Mutex<[Data]>([])
        let store = ScriptedServer.Step.perform { data in stored.withLock { $0.append(data) } }
        try await ScriptedServer.run(connections: [[.receive(.line), store], [.receive(.toEnd), store]]) { server in
            let first = try Client(server.port)
            try await first.send("half a li")
            first.leave()
            #expect(await eventually { server.connectionCount == 1 && server.openConnections == 0 })
            #expect(stored.withLock { $0.isEmpty })

            let second = try Client(server.port)
            try await second.send("whole")
            second.finishSending()
            #expect(try await second.readToEnd().isEmpty)
            #expect(stored.withLock { $0 } == [Data("whole".utf8)])
        }
    }

    @Test func anAnswerIsLostAfterTheWorkWasDone() async throws {
        let files = Mutex<Set<String>>(["a", "b"])
        let delete = ScriptedServer.Step.perform { message in
            files.withLock { $0 = $0.filter { "DELETE \($0)\n" != String(decoding: message, as: UTF8.self) } }
        }
        try await ScriptedServer.run(connections: [[.receive(.line), delete, .reset], [.receive(.line), .send("no a\n")]]) { server in
            let client = try Client(server.port)
            try await client.send("DELETE a\n")
            await #expect(throws: Client.Ending.broken(ECONNRESET)) { try await client.read() }
            #expect(files.withLock { $0 } == ["b"])
            // Looking again is another connection, with its own script and log
            let second = try Client(server.port)
            try await second.send("STAT a\n")
            #expect(try await second.readToEnd() == Data("no a\n".utf8))
            #expect(server.received(on: 1) == Data("STAT a\n".utf8))
            #expect(server.problems.isEmpty)
        }
    }

    @Test func whatTheScriptDoesNotExpectIsAProblem() async throws {
        try await ScriptedServer.run([.expect("HELLO\n"), .send("welcome")]) { server in
            let client = try Client(server.port)
            try await client.send("HELP\n")
            await #expect(throws: Client.Ending.broken(ECONNRESET)) { try await client.read() }
            #expect(server.problems == [#"#0 PROBLEM: expected "HELLO\n", and got "HELP\n""#])

            // Reset at once, perhaps before the client has asked anything
            _ = try? Client(server.port)
            #expect(await eventually { server.problems.count == 2 })
            #expect(server.problems.last == "#1 PROBLEM: a connection the script does not expect")
        }
    }

    @Test func stepsCanRepeatForAsManyClientsAsCome() async throws {
        let server = try ScriptedServer { index in [.forever([.receive(.line), .reply { Data("\(index):".utf8) + $0 }])] }
        defer { server.stop() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let client = try Client(server.port)
                    for text in ["one\n", "two\n", "three\n"] {
                        try await client.send(text)
                        #expect(try await client.read(exactly: text.utf8.count + 2).hasSuffix(":\(text)"))
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(server.connectionCount == 8)
        #expect(await eventually { server.openConnections == 0 })
        #expect((0..<8).allSatisfy { server.received(on: $0) == Data("one\ntwo\nthree\n".utf8) })
    }

    /// Whatever the script is waiting for, stopping ends it, so a failed test leaves no thread behind
    @Test(arguments: ["receive", "silence", "hold", "pause", "send", "close"]) func stopEndsEveryStep(_ name: String) async throws {
        let steps: [String: [ScriptedServer.Step]] = [
            "receive": [.receive(.line)], "silence": [.silence], "hold": [.hold("never")], "pause": [.pause(.seconds(3600))],
            "send": [.send(Data(count: 32 << 20))], "close": [.close],
        ]
        let server = try ScriptedServer(connections: [try #require(steps[name])])
        let client = try Client(server.port)
        #expect(await eventually { server.openConnections == 1 })
        server.stop()
        #expect(await eventually { server.openConnections == 0 })
        // The client is not left hanging either
        _ = try? await client.readToEnd()
        #expect(await eventually { (try? Client(server.port)) == nil })
        #expect(server.problems.isEmpty)
    }

    /// The harness has to serve a real client of a real protocol, not only the one above
    @Test func itCanSpeakHTTP() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let ok: [ScriptedServer.Step] = [
            .receive(.through("\r\n\r\n")), .send("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"),
        ]
        try await ScriptedServer.run(connections: [ok, [.receive(.through("\r\n\r\n")), .silence]]) { server in
            let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/file"))
            #expect(try await session.data(from: url).0 == Data("hello".utf8))
            #expect(String(decoding: server.received(), as: UTF8.self).hasPrefix("GET /file HTTP/1.1\r\n"))

            let stuck = Task { try await session.data(from: url).0 }
            #expect(await eventually { server.received(on: 1).suffix(4) == Data("\r\n\r\n".utf8) })
            stuck.cancel()
            await #expect(throws: (any Error).self) { try await stuck.value }
            #expect(await eventually { server.openConnections == 0 })
            #expect(server.problems.isEmpty)
        }
    }
}
