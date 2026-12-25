import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import NSpaceWeb

private actor Person: ServerTrust {
    private let answer: Bool
    private(set) var clearText: [String] = []
    private(set) var certificates = 0
    init(_ answer: Bool) { self.answer = answer }
    func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool {
        certificates += 1
        return answer
    }
    func allowsClearText(host: String, port: Int, for connection: ConnectionID) async -> Bool {
        clearText.append("\(host):\(port)")
        return answer
    }
}

private func server(_ host: String, _ port: UInt16, _ protection: ChannelServer.Protection = .none) throws -> ChannelServer {
    try #require(ChannelServer(connection: ConnectionID(), name: host, port: Int(port), protection: protection))
}

private let limit = Duration.seconds(20)
private let loopback: LocalNetwork.Resolve = { _ in ["127.0.0.1"] }

/// The rules of the network over a socket. The encryption itself is tested in FTPTests, which has a server for it.
@Suite(.timeLimit(.minutes(1))) struct CheckedChannelTests {
    @Test func clearTextNeedsAYesOutsideTheLocalNetwork() async throws {
        try await ScriptedServer.run([.silence]) { tiny in
            let no = Person(false)
            let far = try server("ftp.example.com", tiny.port)
            await #expect(throws: WireFailure.clearText) { _ = try await CheckedChannel.open(to: far, trust: no, within: limit, resolve: loopback) }
            #expect(await no.clearText == ["ftp.example.com:\(tiny.port)"])
            #expect(tiny.connectionCount == 0, "nothing was sent, not even a greeting asked for")
            let yes = Person(true)
            let channel = try await CheckedChannel.open(to: far, trust: yes, within: limit, resolve: loopback)
            channel.close()
        }
        try await ScriptedServer.run([.silence]) { tiny in
            let person = Person(false)
            let channel = try await CheckedChannel.open(to: try server("nas.local", tiny.port), trust: person, within: limit, resolve: loopback)
            #expect(await person.clearText.isEmpty)
            channel.close()
        }
    }

    @Test func beforeTheEncryptionOnlyTheRequestForItGoesOut() async throws {
        try await ScriptedServer.run([.receive(.line), .silence]) { tiny in
            let channel = try await CheckedChannel.open(to: try server("127.0.0.1", tiny.port, .after(request: "AUTH TLS")), trust: Person(true), within: limit)
            for text in ["USER me\r\n", "AUTH TLS\r\nUSER me\r\n", "AUTH TLS"] {
                await #expect(throws: WireFailure.clearText) { try await channel.send(Data(text.utf8), within: limit) }
            }
            await #expect(throws: WireFailure.clearText) { _ = try await channel.companion(port: Int(tiny.port), within: limit) }
            try await channel.send(Data("AUTH TLS\r\n".utf8), within: limit)
            #expect(await eventually { tiny.received() == Data("AUTH TLS\r\n".utf8) })
            channel.close()
        }
    }

    /// A server that takes the request and then goes on without encryption
    @Test func aHandshakeThatIsNoneSendsNothingMore() async throws {
        try await ScriptedServer.run([.receive(.line), .send("234 ok\r\n"), .receive(.bytes(5)), .send("230 Just talk to me.\r\n"), .silence]) { tiny in
            let person = Person(true)
            let channel = try await CheckedChannel.open(to: try server("127.0.0.1", tiny.port, .after(request: "AUTH TLS")), trust: person, within: limit)
            try await channel.send(Data("AUTH TLS\r\n".utf8), within: limit)
            _ = try await channel.receiveLine(atMost: 100, within: limit)
            await #expect(throws: WireFailure.self) { try await channel.secure(within: .seconds(1)) }
            await #expect(throws: (any Error).self) { try await channel.send(Data("PASS secret\r\n".utf8), within: limit) }
            #expect(await person.certificates == 0)
            #expect(!String(decoding: tiny.received(), as: UTF8.self).contains("PASS"))
            channel.close()
        }
    }

    @Test func linesHaveALimitAndAnEnd() async throws {
        try await ScriptedServer.run([.send("one\r\ntwo\n\r\nfour"), .close]) { tiny in
            let channel = try await CheckedChannel.open(to: try server("127.0.0.1", tiny.port), trust: Person(true), within: limit)
            #expect(try await channel.receiveLine(atMost: 10, within: limit) == Data("one".utf8))
            #expect(try await channel.receiveLine(atMost: 10, within: limit) == Data("two".utf8))
            #expect(try await channel.receiveLine(atMost: 10, within: limit) == Data())
            await #expect(throws: WireFailure.broken) { _ = try await channel.receiveLine(atMost: 10, within: limit) }
        }
        try await ScriptedServer.run([.send(Data(repeating: 65, count: 100_000)), .silence]) { tiny in
            let channel = try await CheckedChannel.open(to: try server("127.0.0.1", tiny.port), trust: Person(true), within: limit)
            await #expect(throws: WireFailure.tooLong) { _ = try await channel.receiveLine(atMost: 100, within: limit) }
        }
    }

    @Test func aCloseWakesWhatWaits() async throws {
        try await ScriptedServer.run([.silence]) { tiny in
            let channel = try await CheckedChannel.open(to: try server("127.0.0.1", tiny.port), trust: Person(true), within: limit)
            #expect(await channel.isQuiet())
            let waiting = Task { try await channel.receive(upTo: 1, within: .seconds(600)) }
            await Task.yield()
            channel.close()
            await #expect(throws: WireFailure.closed) { _ = try await waiting.value }
            #expect(await !channel.isQuiet())
        }
    }

    @Test func aSecondChannelGoesToTheSameAddress() async throws {
        try await ScriptedServer.run(connections: [[.silence], [.send("data"), .close]]) { tiny in
            // The name leads elsewhere the second time, and nobody asks it again
            let count = Locked(0)
            let channel = try await CheckedChannel.open(to: try server("nas.local", tiny.port), trust: Person(false), within: limit) { _ in
                count.withLock { $0 += 1 }
                return ["127.0.0.1"]
            }
            let second = try await channel.companion(port: Int(tiny.port), within: limit)
            #expect(try await second.receive(upTo: 10, within: limit) == Data("data".utf8))
            #expect(count.withLock { $0 } == 1)
            channel.close()
        }
    }
}
