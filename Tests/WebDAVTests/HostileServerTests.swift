import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
import NSpaceWeb
@testable import WebDAV

/// One request as it came
struct Request: Sendable {
    let method: String, path: String, headers: [String: String], body: Data

    init?(_ data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3 else { return nil }
        method = String(first[0])
        path = String(first[1])
        headers = Dictionary(lines.dropFirst().compactMap { line in
            line.firstIndex(of: ":").map { (line[..<$0].lowercased(), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
        }) { $1 }
        body = Data(data[end.upperBound...])
    }

    static let framing = ScriptedServer.Framing.whole { data in
        guard let request = Request(data) else { return nil }
        if request.headers["transfer-encoding"] == "chunked" { return data.suffix(5) == Data("0\r\n\r\n".utf8) ? data.count : nil }
        let whole = data.count - request.body.count + (Int(request.headers["content-length"] ?? "0") ?? 0)
        return data.count >= whole ? whole : nil
    }
}

func respond(_ status: Int, _ headers: [String: String] = [:], _ body: String = "") -> Data {
    var headers = headers
    // Without a type, URLSession waits for the first 512 bytes to guess one
    if headers["Content-Type"] == nil { headers["Content-Type"] = "application/octet-stream" }
    if headers["Content-Length"] == nil { headers["Content-Length"] = String(body.utf8.count) }
    return Data("HTTP/1.1 \(status) Test\r\n\(headers.map { "\($0): \($1)\r\n" }.joined())\r\n\(body)".utf8)
}

/// A 207 about these addresses. A size makes a file, and none a folder.
func listing(_ items: [(href: String, size: Int?, tag: String?)]) -> Data {
    respond(207, [:], "<?xml version=\"1.0\"?><D:multistatus xmlns:D=\"DAV:\">" + items.map { item in
        "<D:response><D:href>\(item.href)</D:href><D:propstat><D:prop>"
            + (item.size.map { "<D:resourcetype/><D:getcontentlength>\($0)</D:getcontentlength>" } ?? "<D:resourcetype><D:collection/></D:resourcetype>")
            + (item.tag.map { "<D:getetag>\($0)</D:getetag>" } ?? "")
            + "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    }.joined() + "</D:multistatus>")
}

func file(_ href: String, size: Int, tag: String? = "\"1\"") -> Data { listing([(href, size, tag)]) }

/// A server that answers each request on its own, on as many connections as the client likes
final class FakeServer: Sendable {
    private let server: ScriptedServer
    private let log: Locked<[Request]>
    var port: Int { Int(server.port) }
    var requests: [Request] { log.withLock { $0 } }
    var connectionCount: Int { server.connectionCount }

    init(_ answer: @escaping @Sendable (Request) -> Data) throws {
        let log = Locked<[Request]>([])
        self.log = log
        server = try ScriptedServer { _ in
            [.forever([.receive(Request.framing), .reply { data in
                guard let request = Request(data) else { return respond(400) }
                log.withLock { $0.append(request) }
                return answer(request)
            }])]
        }
    }

    func requests(_ method: String) -> [Request] { requests.filter { $0.method == method } }
    func stop() { server.stop() }
}

private let quick = WebDAVPatience(silence: .milliseconds(400), work: .milliseconds(400), cleaning: .seconds(5))

private func connect(_ port: Int, _ credentials: any CredentialSource = TestCredentials(nil), user: String? = nil, token: Bool = false,
                     patience: WebDAVPatience = WebDAVPatience()) throws -> (WebDAV, FileLocation) {
    let profile = profile(port: port, path: "/dav", user: user, token: token)
    return (try WebDAV(profile: profile, credentials: credentials, trust: TestTrust(false), patience: patience), profile.root)
}

@Suite(.timeLimit(.minutes(5))) struct HostileServerTests {
    // MARK: Listings

    @Test func aListingKeepsToItsFolder() async throws {
        let elsewhere = try FakeServer { _ in respond(200) }
        defer { elsewhere.stop() }
        let other = elsewhere.port
        let server = try FakeServer { _ in
            listing([("/dav/docs/", nil, nil), ("/dav/docs/good", 1, nil), ("http://127.0.0.1:\(other)/dav/docs/port", 1, nil), ("http://localhost:\(other)/dav/docs/a", 1, nil),
                     ("http://evil.example/dav/docs/b", 1, nil), ("/dav/other/c", 1, nil), ("/dav/docs/deep/d", 1, nil), ("/dav/docs/..%2F..%2Fetc", 1, nil),
                     ("/dav/docs/%2e%2e", 1, nil), ("/dav/docs/a%252Fb", 1, nil), ("/dav/docs/good", 2, nil), ("/dav", nil, nil)])
        }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        let found = try await provider.listing(of: root.child("docs"))
        #expect(found.entries.map { $0.location.remote?.name?.value } == ["good", "port", "a%2Fb"])
        #expect(found.entries.first?.size == 1, "the second item of one name does not replace the first")
        #expect(found.unsafeNames == 8)
        #expect(elsewhere.connectionCount == 0)
        // Reading what was listed goes to our own server, whatever host the listing named
        _ = await failure { _ = try await provider.stat(found.entries[1].location) }
        #expect(server.requests.last?.path == "/dav/docs/port")
        #expect(elsewhere.connectionCount == 0)
    }

    @Test func anAnswerAboutAnotherFolderIsNoAnswer() async throws {
        let server = try FakeServer { _ in listing([("/other/", nil, nil), ("/other/a", 1, nil)]) }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        #expect(await failure { _ = try await provider.list(root, after: nil) }?.code == .serverFailure)
        #expect(await failure { _ = try await provider.stat(root.child("a")) }?.code == .serverFailure)
    }

    @Test func aBodyWithoutAnEndIsCutOff() async throws {
        let part = Data(repeating: UInt8(ascii: " "), count: 1 << 20)
        try await ScriptedServer.run([.receive(Request.framing), .send("HTTP/1.1 207 Multi-Status\r\nTransfer-Encoding: chunked\r\n\r\n"),
                                      .forever([.send("100000\r\n"), .send(part), .send("\r\n")])]) { server in
            let (provider, root) = try connect(Int(server.port))
            #expect(await failure { _ = try await provider.list(root, after: nil) }?.code == .serverFailure)
            #expect(await eventually { server.openConnections == 0 })
        }
    }

    @Test func aWebPageIsNoFolder() async throws {
        let server = try FakeServer { _ in respond(200, [:], "<html>Welcome</html>") }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        #expect(await failure { _ = try await provider.list(root, after: nil) }?.code == .unsupported)
    }

    @Test(arguments: [(403, FileSystemError.Code.permissionDenied), (404, .notFound), (423, .permissionDenied), (429, .throttled), (500, .serverFailure), (507, .quotaExceeded)])
    func aStatusBecomesACode(_ status: Int, _ code: FileSystemError.Code) async throws {
        let server = try FakeServer { _ in respond(status, ["Retry-After": "7"]) }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        let error = await failure { _ = try await provider.stat(root.child("a")) }
        #expect(error?.code == code && error?.effect == FileSystemError.Effect.none && error?.retryAfter == .seconds(7))
        let change = await failure { _ = try await provider.createFolder(root.child("a")) }
        #expect(change?.effect == (status == 500 ? .unknown : FileSystemError.Effect.none))
    }

    // MARK: Credentials

    @Test func nothingFollowsARedirect() async throws {
        let elsewhere = try FakeServer { _ in respond(200, [:], "stolen") }
        defer { elsewhere.stop() }
        let port = elsewhere.port
        let server = try FakeServer { request in
            guard request.headers["authorization"] != nil else { return respond(401, ["WWW-Authenticate": "Basic realm=\"x\""]) }
            if request.method == "PROPFIND", request.path == "/dav/a" { return file("/dav/a", size: 6) }
            return respond(302, ["Location": "http://127.0.0.1:\(port)/dav/a"])
        }
        defer { server.stop() }
        let (provider, root) = try connect(server.port, TestCredentials("pw"), user: "me")
        #expect(await failure { _ = try await provider.read(root.child("a"), range: .all, expecting: nil) }?.code == .serverFailure)
        #expect(await failure { _ = try await provider.list(root, after: nil) }?.code == .serverFailure)
        #expect(await failure { try await provider.delete(root.child("a"), recursively: false, expecting: nil) }?.code == .serverFailure)
        #expect(await failure { _ = try await provider.stat(root.child("b")) }?.code == .serverFailure)
        #expect(elsewhere.connectionCount == 0)
    }

    @Test func onlyTheSlashOfAFolderIsFollowed() async throws {
        let server = try FakeServer { request in
            request.path == "/dav/docs" ? respond(301, ["Location": "http://evil.example/dav/docs/"]) :
                request.path == "/dav/papers" ? respond(301, ["Location": "/dav/papers/"]) : listing([(request.path, nil, nil)])
        }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        #expect(try await provider.stat(root.child("papers")).kind == .folder)
        #expect(await failure { _ = try await provider.stat(root.child("docs")) }?.code == .serverFailure)
    }

    /// 127.1 leads to this Mac, but is not written like an address, so nobody can be sure of it
    @Test func plainHTTPElsewhereNeedsTheUserBeforeAnythingIsSent() async throws {
        let server = try FakeServer { request in
            request.headers["authorization"] == nil && request.path.hasPrefix("/dav/private") ? respond(401, ["WWW-Authenticate": "Basic realm=\"x\""]) : listing([(request.path, nil, nil)])
        }
        defer { server.stop() }
        let profile = ConnectionProfile(name: "x", kind: "webdav", host: "127.1", port: server.port, user: "me", options: ["tls": "false", "initialPath": "/dav"])
        let no = TestTrust(false), yes = TestTrust(false, clearText: true), credentials = TestCredentials("pw")
        let refused = try WebDAV(profile: profile, credentials: credentials, trust: no)
        #expect(await failure { _ = try await refused.stat(profile.root) }?.code == .untrustedServer)
        #expect(await failure { _ = try await refused.createFolder(profile.root.child("private")) }?.effect == FileSystemError.Effect.none)
        #expect(server.connectionCount == 0)
        #expect(await credentials.questions.isEmpty)
        #expect(await no.askedForClearText.first == "127.1:\(server.port)")
        let accepted = try WebDAV(profile: profile, credentials: credentials, trust: yes)
        #expect(try await accepted.stat(profile.root).kind == .folder)
        #expect(try await accepted.stat(profile.root.child("private")).kind == .folder)
        #expect(server.requests.last?.headers["authorization"] == "Basic " + Data("me:pw".utf8).base64EncodedString())
    }

    /// The owner's rule: http on the local network asks nobody, a password included
    @Test func aLocalServerIsNotAskedAbout() async throws {
        let server = try FakeServer { request in
            request.headers["authorization"] == nil ? respond(401, ["WWW-Authenticate": "Basic realm=\"x\""]) : listing([("/dav/", nil, nil)])
        }
        defer { server.stop() }
        for (host, token, sent) in [("127.0.0.1", false, "Basic " + Data("me:pw".utf8).base64EncodedString()), ("localhost", true, "Bearer pw")] {
            let trust = TestTrust(false)
            let profile = ConnectionProfile(name: "x", kind: "webdav", host: host, port: server.port, user: "me",
                                            options: ["tls": "false", "initialPath": "/dav", "authentication": token ? "token" : "password"])
            _ = try await WebDAV(profile: profile, credentials: TestCredentials("pw"), trust: trust).list(profile.root, after: nil)
            #expect(server.requests.last?.headers["authorization"] == sent)
            #expect(server.requests.last?.headers["host"] == "\(host):\(server.port)")
            #expect(await trust.askedForClearText.isEmpty)
        }
    }

    @Test func aRefusedPasswordIsAskedForAgain() async throws {
        let right = "Basic " + Data("me:right".utf8).base64EncodedString()
        let server = try FakeServer { request in
            request.headers["authorization"] == right ? listing([("/dav/", nil, nil)]) : respond(401, ["WWW-Authenticate": "Basic realm=\"x\""])
        }
        defer { server.stop() }
        let credentials = TestCredentials("wrong", "right")
        let (provider, root) = try connect(server.port, credentials, user: "me")
        _ = try await provider.list(root, after: nil)
        _ = try await provider.list(root, after: nil)
        #expect(await credentials.questions == [false, true])

        let (declined, itsRoot) = try connect(server.port, TestCredentials(nil), user: "me")
        #expect(await failure { _ = try await declined.list(itsRoot, after: nil) }?.code == .authenticationRequired)
        let never = TestCredentials("wrong")
        let (stubborn, root3) = try connect(server.port, never, user: "me")
        #expect(await failure { _ = try await stubborn.list(root3, after: nil) }?.code == .authenticationFailed)
        #expect(await never.questions.count == 5)
        #expect(await failure { _ = try await connect(server.port, TestCredentials("x")).0.list(root, after: nil) } != nil)
    }

    @Test func aNonceThatRanOutAsksNobody() async throws {
        let turn = Locked(0)
        let server = try FakeServer { request in
            let nonce = "n\(turn.withLock { $0 } / 2)"
            guard request.headers["authorization"]?.contains("nonce=\"\(nonce)\"") == true else {
                return respond(401, ["WWW-Authenticate": "Digest realm=\"x\", nonce=\"\(nonce)\", qop=\"auth\""])
            }
            turn.withLock { $0 += 1 }
            return listing([("/dav/", nil, nil)])
        }
        defer { server.stop() }
        let credentials = TestCredentials("pw")
        let (provider, root) = try connect(server.port, credentials, user: "me")
        for _ in 0..<6 { _ = try await provider.list(root, after: nil) }
        #expect(await credentials.questions == [false])
        #expect(server.requests.allSatisfy { $0.headers["authorization"]?.contains("pw") != true })
    }

    @Test func noCookieComesBack() async throws {
        let server = try FakeServer { _ in
            var answer = String(decoding: listing([("/dav/", nil, nil)]), as: UTF8.self)
            answer.insert(contentsOf: "Set-Cookie: id=1; Path=/\r\n", at: answer.range(of: "\r\n")!.upperBound)
            return Data(answer.utf8)
        }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        for _ in 0..<3 { _ = try await provider.list(root, after: nil) }
        #expect(server.requests.count == 3 && server.requests.allSatisfy { $0.headers["cookie"] == nil })
    }

    // MARK: Silence and lost answers

    @Test func silenceHasAnEnd() async throws {
        for (isChange, effect) in [(false, FileSystemError.Effect.none), (true, .unknown)] {
            try await ScriptedServer.run([.receive(Request.framing), .silence]) { server in
                let (provider, root) = try connect(Int(server.port), patience: quick)
                let error = await failure {
                    if isChange { _ = try await provider.createFolder(root.child("a")) } else { _ = try await provider.stat(root) }
                }
                #expect(error?.code == .timedOut && error?.effect == effect)
                #expect(await eventually { server.openConnections == 0 })
            }
        }
    }

    @Test func cancellingEndsACallToASilentServer() async throws {
        try await ScriptedServer.run([.receive(Request.framing), .hold("never")]) { server in
            let (provider, root) = try connect(Int(server.port))
            let call = Task { try await provider.stat(root) }
            #expect(await eventually { server.events(on: 0).contains(.holding("never")) })
            let start = ContinuousClock.now
            call.cancel()
            await #expect(throws: CancellationError.self) { try await call.value }
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }

    @Test func aLostAnswerIsUnknownAndNothingIsSentAgain() async throws {
        let deletes = Locked(0)
        let server = try ScriptedServer { _ in
            // Every connection does the same, so a request that is sent again would be counted
            [.forever([.receive(Request.framing), .next { data in
                guard Request(data)?.method == "DELETE" else { return [.send(file("/dav/a", size: 1))] }
                deletes.withLock { $0 += 1 }
                return [.reset]
            }])]
        }
        defer { server.stop() }
        let (provider, root) = try connect(Int(server.port))
        let error = await failure { try await provider.delete(root.child("a"), recursively: false, expecting: nil) }
        #expect(error?.code == .interrupted && error?.effect == .unknown)
        #expect(deletes.withLock { $0 } == 1)
    }

    @Test func aServerThatIsNotThereIsOffline() async throws {
        let server = try ScriptedServer(connections: [])
        let port = Int(server.port)
        server.stop()
        let (provider, root) = try connect(port)
        let error = await failure { _ = try await provider.createFolder(root.child("a")) }
        #expect(error?.code == .offline && error?.effect == FileSystemError.Effect.none)
    }

    // MARK: Reading

    /// What the server answers to a GET for a file of 10 bytes, and what must come of it
    @Test(arguments: [
        ("short", "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 10\r\nConnection: close\r\n\r\n01234", FileSystemError.Code.interrupted),
        ("short without a length", "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n01234", .interrupted),
        ("another length", "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 5\r\n\r\n01234", .changed),
        ("another version", "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nETag: \"2\"\r\nContent-Length: 10\r\n\r\n0123456789", nil),
        ("too long", "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n0123456789and more", nil),
        ("a part nobody asked for", "HTTP/1.1 206 Partial\r\nContent-Type: application/octet-stream\r\nContent-Range: bytes 0-9/10\r\nContent-Length: 10\r\n\r\n0123456789", .serverFailure),
    ])
    func wrongLengthsAreNoticed(_ what: String, _ answer: String, _ code: FileSystemError.Code?) async throws {
        let server = try ScriptedServer { _ in
            [.forever([.receive(Request.framing), .reply { data in
                Request(data)?.method == "GET" ? Data(answer.utf8) : file("/dav/a", size: 10)
            }])]
        }
        defer { server.stop() }
        // A server that says "close" and does not is as good as a silent one
        let isSilent = code == .interrupted
        let (provider, root) = try connect(Int(server.port), patience: isSilent ? quick : WebDAVPatience())
        do {
            let data = try await readAll(try await provider.read(root.child("a"), range: .all, expecting: nil))
            #expect(code == nil && data == Data("0123456789".utf8), "\(what)")
        } catch let error as FileSystemError {
            #expect(error.code == code || isSilent && error.code == .timedOut, "\(what): \(error)")
        }
    }

    @Test func aFileThatEndsEarlyIsNotWhole() async throws {
        for head in ["Content-Length: 10\r\n", ""] {
            // A file comes over a connection of its own
            let look: [ScriptedServer.Step] = [.receive(Request.framing), .send(file("/dav/a", size: 10)), .silence]
            let body: [ScriptedServer.Step] = [.receive(Request.framing),
                                               .send("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n\(head)Connection: close\r\n\r\n01234"), .close]
            try await ScriptedServer.run(connections: [look, body]) { server in
                let (provider, root) = try connect(Int(server.port))
                let error = await failure { _ = try await readAll(try await provider.read(root.child("a"), range: .all, expecting: nil)) }
                #expect(error?.code == .interrupted)
            }
        }
    }

    @Test func aRangeIsCheckedAndAMissingOneAdmitted() async throws {
        let answer = Locked(respond(206, ["Content-Range": "bytes 4-6/10"], "456"))
        let server = try FakeServer { $0.method == "GET" ? answer.withLock { $0 } : $0.method == "OPTIONS" ? respond(200) : file("/dav/a", size: 10) }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        let range = ByteRange(offset: 4, length: 3)
        #expect(try await readAll(try await provider.read(root.child("a"), range: range, expecting: nil)) == Data("456".utf8))
        #expect(server.requests.last?.headers["range"] == "bytes=4-6" && server.requests.last?.headers["if-match"] == "\"1\"")
        answer.withLock { $0 = respond(206, ["Content-Range": "bytes 0-2/10"], "012") }
        #expect(await failure { _ = try await provider.read(root.child("a"), range: range, expecting: nil) }?.code == .serverFailure)
        answer.withLock { $0 = respond(200, [:], "0123456789") }
        #expect(try await provider.capabilities(at: root).supports(.rangedRead))
        #expect(await failure { _ = try await provider.read(root.child("a"), range: range, expecting: nil) }?.code == .unsupported)
        #expect(try await !provider.capabilities(at: root).supports(.rangedRead))
        let start = try await provider.read(root.child("a"), range: ByteRange(length: 3), expecting: nil)
        #expect(try await readAll(start) == Data("012".utf8))
    }

    /// URLSession unpacks it by itself. The bytes would not be those of the file.
    @Test func aCompressedAnswerIsRefused() async throws {
        let packed = Data(base64Encoded: "H4sIAAAAAAAC/zMwNDI2MTUzt7AEAMbHhKYKAAAA")!   // "0123456789"
        let server = try FakeServer {
            $0.method == "GET" ? respond(200, ["Content-Encoding": "gzip", "Content-Length": String(packed.count)]) + packed : file("/dav/a.gz", size: packed.count)
        }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        #expect(await failure { _ = try await provider.read(root.child("a.gz"), range: .all, expecting: nil) }?.code == .unsupported)
        #expect(server.requests("GET").first?.headers["accept-encoding"] == "identity")
    }

    @Test func aSlowReaderHoldsTheServerBack() async throws {
        let size = 1 << 30, part = Data(repeating: 7, count: 1 << 20)
        let sent = Locked(0)
        let look: [ScriptedServer.Step] = [.receive(Request.framing), .send(file("/dav/a", size: size)), .silence]
        let body: [ScriptedServer.Step] = [.receive(Request.framing), .send("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\n\r\n"),
                                           .forever([.send(part), .perform { _ in sent.withLock { $0 += part.count } }])]
        try await ScriptedServer.run(connections: [look, body]) { server in
            let (provider, root) = try connect(Int(server.port), patience: WebDAVPatience(silence: .seconds(3)))
            let reader = try await provider.read(root.child("a"), range: .all, expecting: nil)
            var taken = 0
            // In small steps first: this is where `suspend` and `resume` lost each other
            for _ in 0..<200 { taken += try await reader.read(upTo: 1 << 14)?.count ?? 0 }
            // Longer than the patience: a reader that pauses is not a server that is silent
            try await Task.sleep(for: .milliseconds(3500))
            while taken < 8 << 20 { taken += try await reader.read(upTo: 1 << 20)?.count ?? 0 }
            #expect(sent.withLock { $0 } < 64 << 20, "it sent \(sent.withLock { $0 >> 20 }) MB to a reader who took 8")
            await reader.close()
            #expect(await failure { _ = try await reader.read(upTo: 1) }?.code == .invalidRequest)
            #expect(await eventually { server.openConnections == 1 })
        }
    }

    // MARK: Writing

    /// A small WebDAV server in memory whose answers a test can bend
    private final class Store: Sendable {
        let files = Locked<[String: Data]>([:])
        let answers = Locked<[String: Data]>([:])

        func server() throws -> FakeServer {
            try FakeServer { [files, answers] request in
                if let bent = answers.withLock({ $0[request.method] }) { return bent }
                return files.withLock { files in
                    switch request.method {
                    case "OPTIONS": return respond(200, ["DAV": "1, 2"])
                    case "PROPFIND":
                        if let data = files[request.path] { return file(request.path, size: data.count, tag: "\"\(data.prefix(8).map { String($0, radix: 16) }.joined())\"") }
                        return respond(404)
                    case "PUT":
                        files[request.path] = request.headers["transfer-encoding"] == nil ? request.body : Data()
                        return respond(201)
                    case "MOVE":
                        let target = "/" + (request.headers["destination"] ?? "").split(separator: "/", maxSplits: 2).last!
                        if files[target] != nil, request.headers["overwrite"] == "F" { return respond(412) }
                        files[target] = files.removeValue(forKey: request.path)
                        return respond(201)
                    case "DELETE": return respond(files.removeValue(forKey: request.path) == nil ? 404 : 204)
                    default: return respond(405)
                    }
                }
            }
        }

        var names: [String] { files.withLock { $0.keys.sorted() } }
    }

    private func save(_ provider: WebDAV, _ file: FileLocation, _ data: Data, _ options: WriteOptions = WriteOptions()) async throws -> FileEntry {
        let writer = try await provider.write(file, options: options)
        do {
            try await writer.write(data)
            return try await writer.commit()
        } catch {
            #expect(await failure { try await writer.abort() } == nil)
            throw error
        }
    }

    @Test func anUploadThatDidNotArriveWholeIsNotPutInPlace() async throws {
        let store = Store()
        store.files.withLock { $0["/dav/a"] = Data("old".utf8) }
        let server = try store.server()
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        // Without a size it goes out in chunks, and this server stores such a body as an empty file. Some real ones do.
        let big = Data(repeating: 1, count: 600_000)
        let error = await failure { _ = try await save(provider, root.child("a"), big, WriteOptions(disposition: .replace(expecting: nil))) }
        #expect(error?.code == .serverFailure && error?.effect == FileSystemError.Effect.none)
        #expect(server.requests("MOVE").isEmpty)
        #expect(store.names == ["/dav/a"] && store.files.withLock { $0["/dav/a"] } == Data("old".utf8))
        // With a size it arrives
        _ = try await save(provider, root.child("b"), big, WriteOptions(size: 600_000))
        #expect(store.files.withLock { $0["/dav/b"] } == big)
    }

    @Test func theConditionGoesAlong() async throws {
        let store = Store()
        store.files.withLock { $0["/dav/a"] = Data("old".utf8) }
        let server = try store.server()
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        _ = try await save(provider, root.child("a"), Data("new".utf8), WriteOptions(disposition: .replace(expecting: nil)))
        let move = try #require(server.requests("MOVE").first)
        #expect(move.headers["overwrite"] == "T" && move.headers["if"] == "<http://127.0.0.1:\(server.port)/dav/a> ([\"6f6c64\"])")
        _ = try await save(provider, root.child("b"), Data("new".utf8))
        #expect(server.requests("MOVE").last?.headers["overwrite"] == "F")
    }

    /// Go's WebDAV library answers 412 to every condition on an ETag
    @Test func aServerThatMisreadsConditionsIsLookedAtInstead() async throws {
        let store = Store()
        store.files.withLock { $0["/dav/a"] = Data("old".utf8) }
        let server = try FakeServer { request in
            if request.headers["if"] != nil { return respond(412) }
            return store.files.withLock { files in
                switch request.method {
                case "OPTIONS": return respond(200, ["DAV": "1, 2"])
                case "PROPFIND": return files[request.path].map { file(request.path, size: $0.count, tag: "\"\(String(decoding: $0, as: UTF8.self))\"") } ?? respond(404)
                case "PUT": files[request.path] = request.body
                case "MOVE": files["/dav/a"] = files.removeValue(forKey: request.path)
                default: break
                }
                return respond(201)
            }
        }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        #expect(try await provider.capabilities(at: root).supports(.conditionalWrite))
        _ = try await save(provider, root.child("a"), Data("new".utf8), WriteOptions(disposition: .replace(expecting: nil)))
        #expect(store.files.withLock { $0 } == ["/dav/a": Data("new".utf8)])
        #expect(server.requests("MOVE").map { $0.headers["if"] != nil } == [true, false])
        #expect(try await !provider.capabilities(at: root).supports(.conditionalWrite))
    }

    @Test func aLostRenameIsNotSentAgain() async throws {
        let moves = Locked(0), store = Store()
        let server = try ScriptedServer { _ in [.forever([.receive(Request.framing), .reply { data in
            let request = Request(data)!
            switch request.method {
            case "OPTIONS": return respond(200, ["DAV": "1"])
            case "PUT": store.files.withLock { $0[request.path] = request.body }; return respond(201)
            case "PROPFIND": return store.files.withLock { $0[request.path] }.map { file(request.path, size: $0.count) } ?? respond(404)
            case "DELETE": return respond(store.files.withLock { $0.removeValue(forKey: request.path) } == nil ? 404 : 204)
            // Done, and then an answer that ends in the middle of its first line
            default:
                moves.withLock { $0 += 1 }
                store.files.withLock { $0["/dav/a"] = $0.removeValue(forKey: request.path) }
                return Data("HTTP/1.1 2".utf8)
            }
        }])] }
        defer { server.stop() }
        let (provider, root) = try connect(Int(server.port), patience: WebDAVPatience(work: .seconds(2)))
        let writer = try await provider.write(root.child("a"), options: WriteOptions())
        try await writer.write(Data("mine".utf8))
        let error = await failure { _ = try await writer.commit() }
        #expect(error?.effect == .unknown && error?.code == .timedOut)
        #expect(error?.location == root.child("a"))
        try await writer.abort()
        #expect(moves.withLock { $0 } == 1)
        #expect(store.names == ["/dav/a"], "the file is in place, and abort leaves it there")
    }

    @Test func theOnlyCopyIsKept() async throws {
        let store = Store()
        store.files.withLock { $0["/dav/a"] = Data("old".utf8) }
        let server = try FakeServer { request in
            store.files.withLock { files in
                switch request.method {
                case "OPTIONS": return respond(200, ["DAV": "1, 2"])
                case "PROPFIND": return files[request.path].map { file(request.path, size: $0.count) } ?? respond(404)
                case "PUT": files[request.path] = request.body; return respond(201)
                case "DELETE": return respond(files.removeValue(forKey: request.path) == nil ? 404 : 204)
                // Removes the old file, and then fails
                default: files["/dav/a"] = nil; return respond(500)
                }
            }
        }
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        let writer = try await provider.write(root.child("a"), options: WriteOptions(disposition: .replace(expecting: nil)))
        try await writer.write(Data("mine".utf8))
        let error = await failure { _ = try await writer.commit() }
        let kept = try #require(store.names.first)
        #expect(store.names.count == 1 && kept.hasPrefix("/dav/.nspace-partial-"))
        #expect(error?.effect == .unknown && error?.location?.remote?.displayPath == kept.replacingOccurrences(of: "/dav", with: ""))
        for _ in 0..<2 { #expect(await failure { try await writer.abort() }?.location == error?.location) }
        #expect(store.names == [kept] && server.requests("DELETE").isEmpty)
    }

    @Test func aFailedRenameOnAFreeNameLeavesNothing() async throws {
        let store = Store()
        store.answers.withLock { $0["MOVE"] = respond(403) }
        let server = try store.server()
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        let error = await failure { _ = try await save(provider, root.child("a"), Data("x".utf8), WriteOptions(disposition: .replace(expecting: nil))) }
        #expect(error?.code == .permissionDenied && store.names.isEmpty)
    }

    @Test func aServerThatCannotRenameTakesNoUpload() async throws {
        let store = Store()
        store.answers.withLock { $0["OPTIONS"] = respond(200, ["DAV": "1", "Allow": "GET, PUT, PROPFIND, DELETE"]) }
        let server = try store.server()
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        #expect(await failure { _ = try await provider.write(root.child("a"), options: WriteOptions()) }?.code == .unsupported)
        #expect(server.requests("PUT").isEmpty)
        #expect(try await provider.capabilities(at: root).features == [.rangedRead, .recursiveDelete, .realFolders])
    }

    @Test func aFullServerIsFoundBeforeALargeUpload() async throws {
        let store = Store()
        store.answers.withLock { $0["PUT"] = respond(507) }
        let server = try store.server()
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        let error = await failure { _ = try await save(provider, root.child("a"), Data(repeating: 1, count: 1 << 20)) }
        #expect(error?.code == .quotaExceeded && error?.effect == FileSystemError.Effect.none)
        #expect(server.requests("PUT").map(\.body.count) == [0], "only the empty file was tried")
    }

    @Test func theSizeGivenIsKept() async throws {
        let server = try Store().server()
        defer { server.stop() }
        let (provider, root) = try connect(server.port)
        for count in [1, 3] {
            let error = await failure { _ = try await save(provider, root.child("a"), Data(count: count), WriteOptions(size: 2)) }
            #expect(error?.code == .invalidRequest)
        }
        #expect(server.requests("MOVE").isEmpty)
    }

    @Test func aSlowServerHoldsTheWriterBack() async throws {
        let server = try ScriptedServer { _ in
            [.forever([.receive(.whole { data in
                guard let request = Request(data) else { return nil }
                return data.count - request.body.count + (request.method == "PUT" ? 0 : Int(request.headers["content-length"] ?? "0")!)
            }), .reply { data in
                let request = Request(data)!
                if request.method == "PUT", request.headers["content-length"] != "0" { return Data() }
                return request.method == "PROPFIND" ? respond(404) : respond(201)
            }, .perform { data in
                // An upload is never read, until the client leaves
                if Request(data)?.method == "PUT", Request(data)?.headers["content-length"] != "0" { Thread.sleep(forTimeInterval: 3) }
            }])]
        }
        defer { server.stop() }
        let (provider, root) = try connect(Int(server.port))
        let writer = try await provider.write(root.child("a"), options: WriteOptions(size: 1 << 30))
        let sent = Locked(0)
        let upload = Task {
            while true {
                try await writer.write(Data(repeating: 1, count: 1 << 20))
                sent.withLock { $0 += 1 << 20 }
            }
        }
        try await Task.sleep(for: .seconds(1))
        #expect(sent.withLock { $0 } < 32 << 20, "\(sent.withLock { $0 >> 20 }) MB were accepted by a server that reads nothing")
        upload.cancel()
        await #expect(throws: CancellationError.self) { try await upload.value }
        try await writer.abort()
    }
}
