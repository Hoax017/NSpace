import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
import NSpaceWeb
@testable import S3

/// Long enough for a busy Mac to answer the look before the change
private let quick = S3Patience(silence: .seconds(3), work: .seconds(3), cleaning: .seconds(5), retryDelay: .milliseconds(1))

private func anonymous(_ port: Int, patience: S3Patience = S3Patience(retryDelay: .milliseconds(1)), change: (inout Sizes) -> Void = { _ in }) throws -> (S3, FileLocation) {
    try connect(profile(port: port, user: nil), TestCredentials(nil), patience: patience, change: change)
}

private func names(_ page: ListPage) -> [String] { page.entries.compactMap { $0.location.remote?.name?.value } }

@Suite(.timeLimit(.minutes(5))) struct HostileServerTests {
    // MARK: Listings

    @Test func keysThatAreNoNamesAreCountedAndLeftOut() async throws {
        let server = try FakeServer { _ in
            listing(["f/", "f/good", "f/..", "f/.", "f/good", "other", "f/a/b", "f/line&#10;break"], prefixes: ["f/sub/", "f//", "f/../", "f/", "evil/", "f/noslash"])
        }
        defer { server.stop() }
        let (provider, root) = try anonymous(server.port)
        let page = try await provider.list(root.child("f"), after: nil)
        #expect(names(page) == ["good", "line\nbreak", "sub"])
        // "..", ".", the second "good", "other", "a/b", and "/", "../", the folder itself, "evil/" and the one without a slash
        #expect(page.unsafeNames == 10)
    }

    /// 127.1 leads to this Mac, but is not written like an address, so nobody can be sure of it
    @Test func plainHTTPElsewhereSendsNothingWithoutTheUser() async throws {
        let server = try TinyS3()
        defer { server.stop() }
        let place = profile(port: server.port, host: "127.1")
        let (provider, root) = try connect(place)
        #expect(await failure { _ = try await provider.list(root, after: nil) }?.code == .untrustedServer)
        #expect(await failure { _ = try await provider.createFolder(root.child("a")) }?.effect == FileSystemError.Effect.none)
        #expect(server.connectionCount == 0)
    }

    @Test func aFileAndAFolderOfOneNameStayApart() async throws {
        let server = try TinyS3()
        defer { server.stop() }
        server.set("a", "file")
        server.set("a/b", "inside")
        let (provider, root) = try connect(profile(port: server.port))
        let entries = try await provider.list(root, after: nil).entries
        let file = try #require(entries.first { $0.kind == .file }), folder = try #require(entries.first { $0.kind == .folder })
        #expect(entries.count == 2 && file.location != folder.location)
        #expect(try await provider.stat(folder.location).kind == .folder)
        #expect(try await provider.stat(root.child("a")).kind == .file)
        try await provider.delete(file.location, recursively: false, expecting: nil)
        #expect(server.keys() == ["a/b"])
        server.set("a", "file")
        try await provider.delete(folder.location, recursively: true, expecting: nil)
        #expect(server.keys() == ["a"])
    }

    @Test func aListingThatGoesNowhereEnds() async throws {
        let more = Locked("<NextContinuationToken>same</NextContinuationToken>")
        let server = try FakeServer { _ in listing(["a"], more: more.withLock { $0 }) }
        defer { server.stop() }
        let (provider, root) = try anonymous(server.port) { $0.pages = 5 }
        let first = try await provider.list(root, after: nil)
        #expect(await failure { _ = try await provider.list(root, after: first.next) }?.code == .serverFailure)
        // Cut off, and no way to go on
        more.withLock { $0 = "<Other/>" }
        #expect(await failure { _ = try await provider.list(root, after: nil) }?.code == .serverFailure)
    }

    @Test func anEndlessListingEnds() async throws {
        let count = Locked(0)
        let server = try FakeServer { _ in
            let number = count.withLock { $0 += 1; return $0 }
            return listing(["a\(number)"], more: "<NextContinuationToken>t\(number)</NextContinuationToken>")
        }
        defer { server.stop() }
        let (provider, root) = try anonymous(server.port) { $0.pages = 5 }
        let error = await failure {
            var cursor: ListCursor?
            repeat { cursor = try await provider.list(root, after: cursor).next } while cursor != nil
        }
        #expect(error?.code == .serverFailure && server.requests.count == 5)
    }

    @Test func aCursorIsForItsFolderOnly() async throws {
        let server = try TinyS3 { $0.page = 1 }
        defer { server.stop() }
        for key in ["f/a", "f/b", "g/a", "g/b"] { server.set(key) }
        let (provider, root) = try connect(profile(port: server.port))
        let cursor = try #require(try await provider.list(root.child("f"), after: nil).next)
        #expect(await failure { _ = try await provider.list(root.child("g"), after: cursor) }?.code == .cursorExpired)
        #expect(await failure { _ = try await provider.list(root.child("f"), after: ListCursor(token: "made up")) }?.code == .cursorExpired)
        #expect(names(try await provider.list(root.child("f"), after: cursor)) == ["b"])
    }

    @Test(arguments: [
        ("<html><body>Sign in</body></html>", FileSystemError.Code.unsupported), ("<Other/>", .unsupported), ("", .unsupported),
        ("<!DOCTYPE x [<!ENTITY e SYSTEM \"file:///etc/passwd\">]><ListBucketResult>&e;</ListBucketResult>", .unsupported), ("<ListBucketResult>", .serverFailure),
    ])
    func whatIsNoListingIsNoFolder(_ body: String, _ code: FileSystemError.Code) async throws {
        let server = try FakeServer { _ in respond(200, [:], body) }
        defer { server.stop() }
        let (provider, root) = try anonymous(server.port)
        #expect(await failure { _ = try await provider.list(root, after: nil) }?.code == code)
    }

    @Test func aBodyWithoutAnEndIsCutOff() async throws {
        let part = Data(repeating: UInt8(ascii: " "), count: 1 << 20), sent = Locked(0)
        try await ScriptedServer.run([.receive(Request.framing), .send("HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\n\r\n"),
                                      .forever([.send(part), .perform { _ in sent.withLock { $0 += 1 } }])]) { server in
            let (provider, root) = try anonymous(Int(server.port))
            #expect(await failure { _ = try await provider.list(root, after: nil) }?.code == .serverFailure)
            #expect(await eventually { server.openConnections == 0 })
            #expect(sent.withLock { $0 } < 64)
        }
    }

    @Test(arguments: [
        (403, "AccessDenied", FileSystemError.Code.permissionDenied), (404, "NoSuchBucket", .notFound), (503, "SlowDown", .throttled), (500, "InternalError", .serverFailure),
        (400, "KeyTooLongError", .invalidName), (501, "NotImplemented", .unsupported), (403, "<script>", .permissionDenied), (409, "OperationAborted", .changed),
    ])
    func anErrorSaysWhatItIs(_ status: Int, _ name: String, _ code: FileSystemError.Code) async throws {
        let server = try FakeServer { _ in refuse(status, XMLNode.escaped(name)) }
        defer { server.stop() }
        let (provider, root) = try anonymous(server.port)
        let error = await failure { _ = try await provider.list(root, after: nil) }
        #expect(error?.code == code)
        // Only a plain word comes through, and never the message
        #expect(error?.detail?.contains("script") != true && error?.detail?.contains("text") != true)
    }

    // MARK: Where the signature goes

    @Test(arguments: [301, 302, 303, 307, 308]) func nothingFollowsARedirect(_ status: Int) async throws {
        let other = try FakeServer { _ in listing([]) }
        defer { other.stop() }
        let port = other.port
        let server = try FakeServer { request in
            respond(status, ["Location": "http://127.0.0.1:\(port)\(request.target)"], "<Error><Code>TemporaryRedirect</Code><Endpoint>127.0.0.1:\(port)</Endpoint></Error>")
        }
        defer { server.stop() }
        let (provider, root) = try connect(profile(port: server.port))
        #expect(await failure { _ = try await provider.list(root, after: nil) }?.code == .serverFailure)
        #expect(await failure { _ = try await provider.createFolder(root.child("a")) } != nil)
        #expect(await failure { _ = try await provider.read(root.child("a"), range: .all, expecting: nil) } != nil)
        #expect(server.requests.count >= 3 && other.connectionCount == 0)
    }

    @Test func theRegionIsFound() async throws {
        let server = try TinyS3 { $0.region = "eu-elsewhere-7" }
        defer { server.stop() }
        server.set("a", "text")
        // By an error with a body, and by a HEAD that has none
        for startsWithHead in [false, true] {
            let (provider, root) = try connect(profile(port: server.port))
            if startsWithHead { #expect(try await provider.stat(root.child("a")).size == 4) } else { #expect(try await provider.list(root, after: nil).entries.count == 1) }
            let before = server.server.requests.count
            _ = try await provider.list(root, after: nil)
            #expect(server.server.requests.count == before + 1, "it is remembered")
        }
    }

    @Test func aRegionThatIsNoWordIsIgnored() async throws {
        let server = try FakeServer { _ in refuse(400, "AuthorizationHeaderMalformed", "<Region>evil.example/x</Region>") }
        defer { server.stop() }
        let (provider, root) = try connect(profile(port: server.port))
        #expect(await failure { _ = try await provider.list(root, after: nil) } != nil)
        #expect(server.requests.count == 1)
    }

    @Test func aServerThatKeepsNamingRegionsIsLeft() async throws {
        let count = Locked(0)
        let server = try FakeServer { _ in refuse(400, "AuthorizationHeaderMalformed", "<Region>r-\(count.withLock { $0 += 1; return $0 })</Region>") }
        defer { server.stop() }
        let (provider, root) = try connect(profile(port: server.port))
        #expect(await failure { _ = try await provider.list(root, after: nil) } != nil)
        #expect(server.requests.count <= 5)
    }

    // MARK: Keys

    @Test func aWrongClockIsPutRight() async throws {
        let server = try TinyS3 { $0.clock = 7200 }
        defer { server.stop() }
        let (provider, root) = try connect(profile(port: server.port))
        try await save(provider, root.child("a"), Data("text".utf8))
        #expect(server.data("a") == Data("text".utf8))
        let far = try TinyS3 { $0.clock = 7 * 24 * 3600 }
        defer { far.stop() }
        let (second, top) = try connect(profile(port: far.port))
        let error = await failure { _ = try await second.list(top, after: nil) }
        #expect(error?.code == .authenticationFailed && error?.detail == Message.clock)
    }

    @Test func aRefusedKeyIsAskedForAgain() async throws {
        let server = try TinyS3()
        defer { server.stop() }
        let credentials = TestCredentials("wrong", testSecret)
        let (provider, root) = try connect(profile(port: server.port), credentials)
        // Together, and still one question for all of them
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 { group.addTask { _ = try await provider.list(root, after: nil) } }
            try await group.waitForAll()
        }
        #expect(await credentials.questions == ["password", "password again"])

        let (second, top) = try connect(profile(port: server.port), TestCredentials("wrong"))
        #expect(await failure { _ = try await second.list(top, after: nil) }?.code == .authenticationFailed)
        let (third, last) = try connect(profile(port: server.port), TestCredentials("wrong", nil))
        #expect(await failure { _ = try await third.stat(last.child("a")) }?.code == .authenticationRequired)
    }

    @Test func aTokenIsAskedForWhenItIsNeeded() async throws {
        let server = try TinyS3 { ($0.token, $0.keyID) = ("token/1", "ASIATEST") }
        defer { server.stop() }
        let credentials = TestCredentials(testSecret, token: "token/1")
        let (provider, root) = try connect(profile(port: server.port, user: "ASIATEST"), credentials)
        _ = try await provider.list(root, after: nil)
        #expect(await credentials.questions == ["password", "accessToken"])
    }

    @Test func withoutAKeyNothingIsSignedOrAsked() async throws {
        let server = try FakeServer { _ in listing(["a"]) }
        defer { server.stop() }
        let credentials = TestCredentials(testSecret)
        let (provider, root) = try connect(profile(port: server.port, user: nil), credentials)
        _ = try await provider.list(root, after: nil)
        #expect(server.requests.allSatisfy { $0.headers["authorization"] == nil })
        #expect(await credentials.questions.isEmpty)
    }

    @Test func noSecretShowsAndNoCookieComesBack() async throws {
        let server = try FakeServer { request in
            refuse(403, "SignatureDoesNotMatch", "<StringToSign>\(testSecret)</StringToSign><SignatureProvided>\(request.headers["authorization"] ?? "")</SignatureProvided>",
                   ["Set-Cookie": "id=1; Path=/"])
        }
        defer { server.stop() }
        let (provider, root) = try connect(profile(port: server.port))
        let error = await failure { _ = try await provider.list(root, after: nil) }
        #expect(error?.code == .authenticationFailed)
        let text = "\(String(reflecting: error)) \(error?.localizedDescription ?? "")"
        #expect(!text.contains(testSecret) && !text.contains("Signature") && !text.contains("AKID"))
        #expect(server.requests.count > 1)
        for request in server.requests {
            #expect(request.headers["cookie"] == nil)
            #expect(!request.target.contains("Signature") && !request.target.contains("AKID"))
            #expect(!request.headers.values.contains { $0.contains(testSecret) })
        }
    }

    // MARK: Silence and lost answers

    @Test func silenceHasAnEnd() async throws {
        for (isChange, effect) in [(false, FileSystemError.Effect.none), (true, .unknown)] {
            let server = try ScriptedServer { _ in
                [.forever([.receive(Request.framing), .reply { data in Request(data)?.method == "HEAD" ? TinyS3.headOnly(respond(200, ["ETag": "\"1\""], "x")) : Data() }])]
            }
            defer { server.stop() }
            let (provider, root) = try anonymous(Int(server.port), patience: quick)
            let error = await failure {
                if isChange { try await provider.delete(root.child("a"), recursively: false, expecting: nil) } else { _ = try await provider.list(root, after: nil) }
            }
            #expect(error?.code == .timedOut && error?.effect == effect)
        }
    }

    @Test func cancellingEndsACallToASilentServer() async throws {
        try await ScriptedServer.run([.receive(Request.framing), .hold("never")]) { server in
            let (provider, root) = try anonymous(Int(server.port))
            let call = Task { try await provider.stat(root) }
            #expect(await eventually { server.events(on: 0).contains(.holding("never")) })
            let start = ContinuousClock.now
            call.cancel()
            await #expect(throws: CancellationError.self) { try await call.value }
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }

    /// Everything that changes something: the connection breaks after the server has it
    @Test(arguments: ["PUT", "POST", "DELETE", "COPY"]) func aLostAnswerIsUnknownAndNothingIsSentAgain(_ what: String) async throws {
        let changes = Locked<[String]>([]), running = Locked<ScriptedServer?>(nil)
        let server = try ScriptedServer { _ in
            [.forever([.receive(Request.framing), .reply { data in
                let request = Request(data)!
                switch request.method {
                case "HEAD":
                    let exists = what == "DELETE" || request.path.hasSuffix("/source")
                    return TinyS3.headOnly(exists ? respond(200, ["ETag": "\"1\""], "x") : respond(404))
                case "GET": return listing([])
                case "POST" where request.query["uploads"] != nil: return respond(200, [:], "<InitiateMultipartUploadResult><UploadId>1</UploadId></InitiateMultipartUploadResult>")
                case "PUT" where request.query["uploadId"] != nil: return respond(200, ["ETag": "\"1\""])
                default:
                    if request.query["uploadId"] == nil || request.method == "POST" { changes.withLock { $0.append(request.method) } }
                    // Half an answer, and then the server dies
                    return Data("HTTP/1.1 2".utf8)
                }
            }, .perform { _ in if !changes.withLock({ $0.isEmpty }) { running.withLock { $0 }?.stop() } }])]
        }
        running.withLock { $0 = server }
        defer { server.stop() }
        let (provider, root) = try anonymous(Int(server.port)) { ($0.part, $0.trial) = (4, 0) }
        let error: FileSystemError? = await failure {
            switch what {
            case "PUT", "POST":
                let writer = try await provider.write(root.child("a"), options: WriteOptions())
                try await writer.write(Data((what == "PUT" ? "x" : "longer than a part").utf8))
                _ = try await writer.commit()
            case "DELETE": try await provider.delete(root.child("a"), recursively: false, expecting: nil)
            default: _ = try await provider.copy(root.child("source"), to: root.child("a"), disposition: .createNew)
            }
        }
        #expect([.interrupted, .serverFailure].contains(error?.code) && error?.effect == .unknown, "\(String(describing: error))")
        #expect(changes.withLock { $0 } == [what == "COPY" ? "PUT" : what])
    }

    @Test func aBrokenConnectionIsNotUsedForASecondDelete() async throws {
        let deletes = Locked(0)
        let server = try ScriptedServer { _ in
            [.forever([.receive(Request.framing), .next { data in
                guard Request(data)?.method == "DELETE" else { return [.send(TinyS3.headOnly(respond(200, ["ETag": "\"1\""], "x")))] }
                deletes.withLock { $0 += 1 }
                return [.reset]
            }])]
        }
        defer { server.stop() }
        let (provider, root) = try anonymous(Int(server.port))
        let error = await failure { try await provider.delete(root.child("a"), recursively: false, expecting: nil) }
        #expect(error?.code == .interrupted && error?.effect == .unknown)
        #expect(deletes.withLock { $0 } == 1)
    }

    @Test func aServerThatIsNotThereIsOffline() async throws {
        let server = try ScriptedServer(connections: [])
        let port = Int(server.port)
        server.stop()
        let (provider, root) = try anonymous(port)
        let error = await failure { _ = try await provider.createFolder(root.child("a")) }
        #expect(error?.code == .offline && error?.effect == FileSystemError.Effect.none)
    }

    // MARK: Reading

    @Test func aFileThatEndsEarlyIsNotWhole() async throws {
        try await ScriptedServer.run([.receive(Request.framing),
                                      .send("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 10\r\nConnection: close\r\n\r\n01234"), .close]) { server in
            let (provider, root) = try anonymous(Int(server.port))
            #expect(await failure { _ = try await readAll(try await provider.read(root.child("a"), range: .all, expecting: nil)) }?.code == .interrupted)
        }
    }

    @Test func aRangeIsCheckedAndAMissingOneAdmitted() async throws {
        let answer = Locked(respond(206, ["Content-Range": "bytes 4-6/10"], "456"))
        let server = try FakeServer { _ in answer.withLock { $0 } }
        defer { server.stop() }
        let (provider, root) = try anonymous(server.port)
        let range = ByteRange(offset: 4, length: 3)
        #expect(try await readAll(try await provider.read(root.child("a"), range: range, expecting: nil)) == Data("456".utf8))
        #expect(server.requests.last?.headers["range"] == "bytes=4-6")
        answer.withLock { $0 = respond(206, ["Content-Range": "bytes 0-2/10"], "012") }
        #expect(await failure { _ = try await provider.read(root.child("a"), range: range, expecting: nil) }?.code == .serverFailure)
        answer.withLock { $0 = respond(200, [:], "0123456789") }
        #expect(await failure { _ = try await provider.read(root.child("a"), range: range, expecting: nil) }?.code == .unsupported)
        #expect(try await !provider.capabilities(at: root).supports(.rangedRead))
        #expect(try await readAll(try await provider.read(root.child("a"), range: ByteRange(length: 3), expecting: nil)) == Data("012".utf8))
    }

    /// A version that the server ignored in the request is still compared
    @Test func anotherVersionIsNoticed() async throws {
        let server = try FakeServer { _ in respond(200, ["ETag": "\"2\""], "text") }
        defer { server.stop() }
        let (provider, root) = try anonymous(server.port)
        let error = await failure { _ = try await provider.read(root.child("a"), range: .all, expecting: ContentVersion(token: "\"1\"", strength: .strong)) }
        #expect(error?.code == .changed && server.requests.last?.headers["if-match"] == "\"1\"")
    }

    /// URLSession unpacks what is marked as packed. The bytes would not be those of the file.
    @Test func aPackedFileArrivesPacked() async throws {
        let packed = Data(base64Encoded: "H4sIAAAAAAAC/zMwNDI2MTUzt7AEAMbHhKYKAAAA")!
        let server = try TinyS3 { $0.buckets["bucket"]?["a.gz"] = .init(data: packed, headers: ["Content-Encoding": "gzip"], tag: TinyS3.tag(packed)) }
        defer { server.stop() }
        let (provider, root) = try connect(profile(port: server.port))
        #expect(try await readAll(try await provider.read(root.child("a.gz"), range: .all, expecting: nil)) == packed)

        let stubborn = try FakeServer { _ in respond(200, ["Content-Encoding": "gzip"], packed) }
        defer { stubborn.stop() }
        let (second, top) = try anonymous(stubborn.port)
        #expect(await failure { _ = try await second.read(top.child("a.gz"), range: .all, expecting: nil) }?.code == .unsupported)
    }

    @Test func aSlowReaderHoldsTheServerBack() async throws {
        let size = 1 << 30, part = Data(repeating: 7, count: 1 << 20), sent = Locked(0)
        try await ScriptedServer.run([.receive(Request.framing), .send("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\n\r\n"),
                                      .forever([.send(part), .perform { _ in sent.withLock { $0 += part.count } }])]) { server in
            let (provider, root) = try anonymous(Int(server.port))
            let reader = try await provider.read(root.child("a"), range: .all, expecting: nil)
            var taken = 0
            while taken < 8 << 20 { taken += try await reader.read(upTo: 1 << 16)?.count ?? 0 }
            #expect(sent.withLock { $0 } < 64 << 20)
            await reader.close()
            #expect(await eventually { server.openConnections == 0 })
        }
    }

    @Test func disconnectingEndsAnOpenRead() async throws {
        try await ScriptedServer.run([.receive(Request.framing), .send("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 10\r\n\r\n01234"), .silence]) { server in
            let (provider, root) = try anonymous(Int(server.port))
            let reader = try await provider.read(root.child("a"), range: .all, expecting: nil)
            _ = try await reader.read(upTo: 5)
            await provider.disconnect()
            #expect(await failure { _ = try await reader.read(upTo: 5) } != nil)
        }
    }
}
