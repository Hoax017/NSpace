import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import NSpaceWeb

private actor Person: ServerTrust {
    private let answer: Bool
    private(set) var asked: [String] = []
    init(_ answer: Bool) { self.answer = answer }
    func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool { answer }
    func allowsClearText(host: String, port: Int, for connection: ConnectionID) async -> Bool {
        asked.append("\(host):\(port)")
        return answer
    }
}

private func answers(_ list: String...) -> LocalNetwork.Resolve { { _ in list } }

private func server(_ host: String, _ port: Int, isSecure: Bool = false) -> WebServer {
    WebServer(connection: ConnectionID(), name: host, port: port, isSecure: isSecure) { $0 == WebServer.plain(host) }
}

private let requestFraming = ScriptedServer.Framing.through("\r\n\r\n")

@Suite struct LocalNetworkTests {
    @Test(arguments: ["127.0.0.1", "127.9.9.9", "10.0.0.1", "10.255.255.255", "172.16.0.1", "172.31.255.255", "192.168.0.1", "169.254.10.10",
                      "::1", "fe80::1", "fe80::1%en0", "febf::1", "fc00::1", "fdff::1"])
    func isLocal(_ address: String) { #expect(LocalNetwork.isLocalAddress(address)) }

    /// The neighbours of each range, addresses that hide another one, and spellings two programs may read differently
    @Test(arguments: ["0.0.0.0", "9.255.255.255", "11.0.0.0", "172.15.255.255", "172.32.0.0", "192.167.255.255", "192.169.0.0", "169.253.0.1", "169.255.0.1",
                      "100.64.0.1", "8.8.8.8", "::", "::2", "fec0::1", "fe00::1", "2001:db8::1", "::ffff:10.0.0.1", "::ffff:127.0.0.1", "64:ff9b::a00:1",
                      "10.1", "127.1", "0x7f000001", "2130706433", "010.0.0.1", "10.0.0.1.", "10.0.0.1%en0", " 10.0.0.1", "", "localhost", "nas.local"])
    func isNotLocal(_ address: String) { #expect(!LocalNetwork.isLocalAddress(address)) }

    @Test func aNameMustBeLocalAndLeadToLocalAddressesOnly() async {
        func way(_ host: String, _ found: String...) async -> LocalNetwork.Way { await LocalNetwork.way(to: host) { _ in found } }
        #expect(await way("192.168.1.5", "8.8.8.8") == .direct("192.168.1.5"), "an address is not looked up")
        #expect(await way("nas.local", "192.168.1.5") == .direct("192.168.1.5"))
        #expect(await way("NAS.local.", "fe80::1%en0", "192.168.1.5") == .direct("192.168.1.5"))
        #expect(await way("nas.local", "fe80::1%en0") == .direct("fe80::1%en0"))
        #expect(await way("localhost", "127.0.0.1", "::1") == .direct("127.0.0.1"))
        #expect(await way("nas.local") == .nowhere)
        // A Bonjour name with a public address, alone or among others
        #expect(await way("nas.local", "8.8.8.8") == .ask)
        #expect(await way("nas.local", "192.168.1.5", "8.8.8.8") == .ask)
        #expect(await way("nas.local", "0.0.0.0") == .ask)
        // A public name with a private address
        for host in ["dav.example.com", "nas", "nas.lan", "local", ".local", "nas.local.example.com", "127.0.0.1.nip.io", "localhost.example.com", "10.1", "8.8.8.8"] {
            #expect(await way(host, "192.168.1.5") == .ask, "\(host)")
        }
    }

    @Test func anAddressThatDoesNotAnswerGoesLast() async {
        let both = answers("192.168.1.5", "fe80::1%en0")
        #expect(await LocalNetwork.way(to: "nas.local", avoiding: ["192.168.1.5"], resolve: both) == .direct("fe80::1%en0"))
        #expect(await LocalNetwork.way(to: "nas.local", avoiding: ["192.168.1.5", "fe80::1%en0"], resolve: both) == .direct("192.168.1.5"))
    }

    @Test func theSystemKnowsThisMac() async {
        #expect(await LocalNetwork.addresses("localhost").contains("127.0.0.1"))
        let waiting = Task { await LocalNetwork.addresses("nspace-nobody.invalid") }
        waiting.cancel()
        #expect(await waiting.value.isEmpty)
    }
}

@Suite(.timeLimit(.minutes(2))) struct CheckedSessionTests {
    private func get(_ session: CheckedSession, _ url: String) async throws -> (HTTPURLResponse, Data) {
        let wire = Wire(session)
        let exchange = try await wire.send(URLRequest(url: try #require(URL(string: url))), keeping: .collect(1 << 16))
        return (try await exchange.answerHead(within: .seconds(20)), try await exchange.answerBody(within: .seconds(20), atMost: .seconds(20)))
    }

    private func refusal(_ session: CheckedSession, _ url: String) async -> WireFailure? {
        do { _ = try await get(session, url); return nil } catch { return error as? WireFailure }
    }

    private func answering(_ text: String = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\n\r\nok") throws -> ScriptedServer {
        try ScriptedServer { _ in [.forever([.receive(requestFraming), .send(text)])] }
    }

    @Test func aLocalNameGoesToTheAddressThatWasChecked() async throws {
        let there = try answering()
        defer { there.stop() }
        let person = Person(false), port = Int(there.port)
        // The system has never heard of this name, so only the checked address can lead there
        let session = CheckedSession(server("nspace-test-nas.local", port), trust: person, resolve: answers("127.0.0.1"))
        let (head, body) = try await get(session, "http://nspace-test-nas.local:\(port)/a%2Fb%20c?x=%3D")
        #expect(head.statusCode == 200 && body == Data("ok".utf8))
        let sent = String(decoding: there.received(), as: UTF8.self)
        #expect(sent.hasPrefix("GET /a%2Fb%20c?x=%3D HTTP/1.1\r\n"))
        #expect(sent.contains("Host: nspace-test-nas.local:\(port)\r\n"))
        #expect(await person.asked.isEmpty)
    }

    @Test func aNameThatLeadsElsewhereTheNextTimeIsAskedAbout() async throws {
        let there = try answering()
        defer { there.stop() }
        let person = Person(false), port = Int(there.port), turn = Locked(0)
        let session = CheckedSession(server("nspace-test-nas.local", port), trust: person) { _ in
            turn.withLock { $0 += 1; return $0 == 1 ? ["127.0.0.1"] : ["203.0.113.7"] }
        }
        let wire = Wire(session), request = URLRequest(url: try #require(URL(string: "http://nspace-test-nas.local:\(port)/")))
        let first = try await wire.send(request, keeping: .collect(1 << 16))
        #expect(try await first.answerHead(within: .seconds(20)).statusCode == 200)
        await #expect(throws: WireFailure.clearText) { try await wire.send(request, keeping: .collect(1 << 16)) }
        #expect(await person.asked == ["nspace-test-nas.local:\(port)"])
        #expect(there.connectionCount == 1)
    }

    /// 127.1 leads to this Mac, but is not written like an address, so nobody can be sure of it
    @Test func anotherServerIsAskedAboutBeforeAConnectionIsMade() async throws {
        let there = try answering()
        defer { there.stop() }
        let port = Int(there.port), no = Person(false), yes = Person(true)
        #expect(await refusal(CheckedSession(server("127.1", port), trust: no), "http://127.1:\(port)/") == .clearText)
        #expect(await no.asked == ["127.1:\(port)"])
        #expect(there.connectionCount == 0)
        #expect(try await get(CheckedSession(server("127.1", port), trust: yes), "http://127.1:\(port)/").0.statusCode == 200)
        // A public name with the address of this Mac: only the user can say yes
        #expect(await refusal(CheckedSession(server("dav.example.com", port), trust: no, resolve: answers("127.0.0.1")), "http://dav.example.com:\(port)/") == .clearText)
        #expect(there.connectionCount == 1)
    }

    /// Consent, or being local, never leads to another server, and https never to http
    @Test func onlyTheServerOfTheConnectionIsAskedAnything() async throws {
        let there = try answering()
        defer { there.stop() }
        let port = Int(there.port), yes = Person(true)
        let plain = CheckedSession(server("127.0.0.1", port), trust: yes), secure = CheckedSession(server("127.0.0.1", port, isSecure: true), trust: yes)
        for url in ["http://localhost:\(port)/", "http://127.0.0.2:\(port)/", "http://127.0.0.1:\(port + 1)/", "http://127.0.0.1/", "https://127.0.0.1:\(port)/",
                    "http://me:pw@127.0.0.1:\(port)/", "ftp://127.0.0.1:\(port)/", "file:///etc/hosts"] {
            #expect(await refusal(plain, url) == .elsewhere, "\(url)")
        }
        #expect(await refusal(secure, "http://127.0.0.1:\(port)/") == .elsewhere)
        #expect(await yes.asked.isEmpty)
        #expect(there.connectionCount == 0)
    }

    @Test(arguments: [301, 302, 303, 307, 308]) func aRedirectIsAnAnswerAndNotAWay(_ status: Int) async throws {
        let elsewhere = try answering()
        defer { elsewhere.stop() }
        let there = try answering("HTTP/1.1 \(status) Moved\r\nLocation: http://127.0.0.1:\(elsewhere.port)/\r\nContent-Length: 0\r\n\r\n")
        defer { there.stop() }
        let person = Person(true)
        let (head, _) = try await get(CheckedSession(server("127.0.0.1", Int(there.port)), trust: person), "http://127.0.0.1:\(there.port)/")
        #expect(head.statusCode == status)
        #expect(elsewhere.connectionCount == 0)
        #expect(await person.asked.isEmpty)
    }

    @Test func aClosedSessionRefusesInsteadOfCrashing() async throws {
        let session = CheckedSession(server("127.0.0.1", 9), trust: Person(true))
        session.close()
        #expect(await refusal(session, "http://127.0.0.1:9/") == .closed)
    }

    @Test func theSecondAddressOfANameGetsItsTurn() async throws {
        // Nobody listens on a port that was just given back
        let gone = try answering(), port = Int(gone.port)
        gone.stop()
        let tried = Locked<[String]>([])
        let session = CheckedSession(server("nspace-test-nas.local", port), trust: Person(false), resolve: answers("127.0.0.1", "::1"))
        let wire = Wire(session), request = URLRequest(url: try #require(URL(string: "http://nspace-test-nas.local:\(port)/")))
        for _ in 0..<3 {
            tried.withLock { _ in }
            let task = try await session.task(for: request)
            tried.withLock { $0.append(task.originalRequest?.url?.host() ?? "") }
            let exchange = try await wire.send(request, keeping: .ignore)
            _ = try? await exchange.answerHead(within: .seconds(20))
        }
        #expect(tried.withLock { $0 } == ["127.0.0.1", "::1", "127.0.0.1"])
    }

    @Test func aRequestKeepsEverythingButItsHost() throws {
        func pinned(_ url: String, _ address: String) throws -> URLRequest { try #require(CheckedSession.request(URLRequest(url: URL(string: url)!), to: address)) }
        let one = try pinned("http://nas.local/a%2Fb/?q=%20", "192.168.1.5")
        #expect(one.url?.absoluteString == "http://192.168.1.5/a%2Fb/?q=%20" && one.value(forHTTPHeaderField: "Host") == "nas.local")
        let two = try pinned("http://nas.local:8080", "fe80::1%en0")
        #expect(two.url?.absoluteString == "http://[fe80::1%25en0]:8080" && two.value(forHTTPHeaderField: "Host") == "nas.local:8080")
        let three = try pinned("http://[fe80::1%25en0]:8080/x", "fe80::1%en0")
        #expect(three.url?.absoluteString == "http://[fe80::1%25en0]:8080/x")
    }

    /// Without the exception macOS refuses, and the user must learn that it was not the server
    @Test func aRefusalIsReadable() {
        let place = FileLocation.remote(RemoteLocation(connection: ConnectionID()))
        for (failure, text) in [(WireFailure.notAllowed, Message.notAllowed), (.notSecure, Message.notSecure), (.clearText, Message.clearText)] {
            let error = failure.error(at: place, isChange: true)
            #expect(error.detail == text && !text.isEmpty && error.effect == FileSystemError.Effect.none)
        }
    }
}
