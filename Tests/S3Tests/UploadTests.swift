import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
import NSpaceWeb
@testable import S3

/// Uploads, conditions, copies and deletions, against `TinyS3` with bent answers
@Suite(.timeLimit(.minutes(5))) struct UploadTests {
    private let long = Data((0..<100).map { UInt8($0) })

    private func connected(_ server: TinyS3, patience: S3Patience = S3Patience(retryDelay: .milliseconds(1)), change: (inout Sizes) -> Void = { $0.part = 10 }) throws -> (S3, FileLocation) {
        try connect(profile(port: server.port), patience: patience, change: change)
    }

    private func isPart(_ request: Request) -> Bool { request.method == "PUT" && request.query["partNumber"] != nil }

    @Test func nothingShowsBeforeTheCommit() async throws {
        let server = try TinyS3()
        defer { server.stop() }
        let (provider, root) = try connected(server)
        let writer = try await provider.write(root.child("a"), options: WriteOptions())
        try await writer.write(long)
        #expect(await eventually { server.state.withLock { $0.uploads.values.first?.parts.count ?? 0 } >= 8 })
        #expect(server.keys().isEmpty)
        #expect(try await provider.list(root, after: nil).entries.isEmpty)
        let entry = try await writer.commit()
        #expect(server.data("a") == long && server.uploads == 0 && entry.size == 100 && entry.version?.strength == .strong)
        #expect(try await provider.stat(root.child("a")).version == entry.version)
    }

    /// With the sizes that Amazon asks for
    @Test(arguments: [true, false]) func aLargeFileGoesBothWays(_ knowsSize: Bool) async throws {
        let server = try TinyS3()
        defer { server.stop() }
        let (provider, root) = try connected(server) { _ in }
        let block = Data((0..<1 << 20).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }), count = 41
        let writer = try await provider.write(root.child("a"), options: WriteOptions(size: knowsSize ? Int64(block.count * count) : nil))
        for _ in 0..<count { try await writer.write(block) }
        #expect(try await writer.commit().size == Int64(block.count * count))
        let bodies = server.server.requests("PUT").map(\.body.count)
        #expect(bodies.count == 6 && bodies.filter { $0 == 8 << 20 }.count == 5)
        #expect(try await readAll(try await provider.read(root.child("a"), range: .all, expecting: nil), by: 1 << 20) == (0..<count).reduce(into: Data()) { data, _ in data.append(block) })
    }

    @Test func aPartThatGetsLostIsSentAgain() async throws {
        let failures = Locked(0)
        let server = try TinyS3 {
            $0.bend = { request, _ in
                guard request.method == "PUT", request.query["partNumber"] == "3" else { return nil }
                let number = failures.withLock { $0 += 1; return $0 }
                return number == 1 ? refuse(503, "SlowDown") : number == 2 ? refuse(500, "InternalError") : nil
            }
        }
        defer { server.stop() }
        let (provider, root) = try connected(server)
        try await save(provider, root.child("a"), long)
        #expect(server.data("a") == long && failures.withLock { $0 } == 3)
    }

    @Test func aPartThatKeepsFailingEndsTheUploadAndLeavesNothing() async throws {
        let server = try TinyS3 { $0.bend = { request, _ in request.query["partNumber"] == "3" ? refuse(500, "InternalError") : nil } }
        defer { server.stop() }
        let (provider, root) = try connected(server)
        #expect(await failure { try await save(provider, root.child("a"), long) }?.code == .serverFailure)
        #expect(server.keys().isEmpty && server.uploads == 0)
        #expect(server.server.requests.filter { $0.query["partNumber"] == "3" }.count == 4)
    }

    @Test func aRefusedPartIsNotSentAgain() async throws {
        let server = try TinyS3 { $0.bend = { request, _ in request.query["partNumber"] == "2" ? refuse(403, "AccessDenied") : nil } }
        defer { server.stop() }
        let (provider, root) = try connected(server)
        #expect(await failure { try await save(provider, root.child("a"), long) }?.code == .permissionDenied)
        #expect(server.uploads == 0 && server.server.requests.filter { $0.query["partNumber"] == "2" }.count == 1)
    }

    @Test func anAbortLeavesNoParts() async throws {
        let server = try TinyS3()
        defer { server.stop() }
        let (provider, root) = try connected(server)
        let writer = try await provider.write(root.child("a"), options: WriteOptions())
        try await writer.write(long)
        // From a cancelled task as well
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await writer.abort()
        }
        try await task.value
        #expect(server.uploads == 0 && server.keys().isEmpty)
        #expect(await failure { _ = try await writer.commit() }?.code == .invalidRequest)
    }

    @Test func partsThatCannotBeClearedAreAdmitted() async throws {
        let server = try TinyS3 { $0.bend = { request, _ in request.method == "DELETE" ? refuse(403, "AccessDenied") : nil } }
        defer { server.stop() }
        let (provider, root) = try connected(server)
        let writer = try await provider.write(root.child("a"), options: WriteOptions())
        try await writer.write(long)
        let error = await failure { try await writer.abort() }
        #expect(error?.effect == .unknown && error?.detail == Message.unfinished)
    }

    @Test func aLostBeginningIsAdmitted() async throws {
        let server = try TinyS3 { $0.bend = { request, _ in request.query["uploads"] != nil ? respond(200, [:], "not XML") : nil } }
        defer { server.stop() }
        let (provider, root) = try connected(server)
        let writer = try await provider.write(root.child("a"), options: WriteOptions())
        #expect(await failure { try await writer.write(long) }?.code == .serverFailure)
        #expect(await failure { try await writer.abort() }?.detail == Message.unfinished)
    }

    /// Amazon answers 200 before the work is done, and the error comes in the body
    @Test func aSuccessWithAnErrorInsideIsNone() async throws {
        let server = try TinyS3 {
            $0.bend = { request, _ in
                let isLong = request.method == "POST" && request.query["uploadId"] != nil || request.headers["x-amz-copy-source"] != nil
                return isLong ? respond(200, [:], "  \n<?xml version=\"1.0\"?><Error><Code>InternalError</Code></Error>") : nil
            }
        }
        defer { server.stop() }
        server.set("source", "text")
        let (provider, root) = try connected(server)
        let upload = await failure { try await save(provider, root.child("a"), long) }
        #expect(upload?.code == .serverFailure && upload?.effect == .unknown)
        let copy = await failure { _ = try await provider.copy(root.child("source"), to: root.child("b"), disposition: .createNew) }
        #expect(copy?.code == .serverFailure && copy?.effect == .unknown)
        #expect(server.keys() == ["source"] && server.uploads == 0)
    }

    @Test func theSizeGivenIsKept() async throws {
        let server = try TinyS3()
        defer { server.stop() }
        let (provider, root) = try connected(server)
        #expect(await failure { try await save(provider, root.child("a"), long, WriteOptions(size: 200)) }?.code == .invalidRequest)
        #expect(await failure { try await save(provider, root.child("a"), long, WriteOptions(size: 50)) }?.code == .invalidRequest)
        #expect(server.keys().isEmpty && server.uploads == 0)
    }

    @Test func partsGrowSoThatALargeFileFits() {
        let sizes = Sizes()
        #expect(sizes.part(for: 100 << 20) == 8 << 20)
        #expect(sizes.part(for: sizes.largestFile) == 128 << 20)
        for size: Int64 in [80 << 30, 100_000_000_001, sizes.largestFile - 1] { #expect(Int64(sizes.part(for: size)) * 10_000 >= size) }
        #expect((1...10_000).reduce(Int64(0)) { $0 + Int64(sizes.part(number: $1)) } > 500 << 30)
    }

    @Test func aTypeIsGivenAlong() async throws {
        let server = try TinyS3()
        defer { server.stop() }
        let (provider, root) = try connected(server)
        try await save(provider, root.child("a.html"), Data("x".utf8))
        try await save(provider, root.child("b.png"), long)
        #expect(server.state.withLock { $0.buckets["bucket"]?["a.html"]?.headers["content-type"] } == "text/html")
        #expect(server.state.withLock { $0.buckets["bucket"]?["b.png"]?.headers["content-type"] } == "image/png")
    }

    // MARK: Conditions

    /// Somebody else is quicker, between our look and our request
    @Test(arguments: [false, true]) func aFileThatComesInBetweenIsNotReplaced(_ isLong: Bool) async throws {
        let isArmed = Locked(true)
        let server = try TinyS3 {
            $0.bend = { request, state in
                let isLast = request.method == "PUT" && request.query.isEmpty || request.method == "POST" && request.query["uploadId"] != nil
                if isLast, isArmed.withLock({ let was = $0; $0 = false; return was }) { state.buckets["bucket"]?["a"] = .init(data: Data("theirs".utf8), tag: "\"9\"") }
                return nil
            }
        }
        defer { server.stop() }
        let (provider, root) = try connected(server)
        #expect(await failure { try await save(provider, root.child("a"), isLong ? long : Data("x".utf8)) }?.code == .alreadyExists)
        #expect(server.data("a") == Data("theirs".utf8) && server.uploads == 0)
    }

    @Test func aFileThatChangesInBetweenIsNotReplaced() async throws {
        let isArmed = Locked(true)
        let server = try TinyS3 {
            $0.bend = { request, state in
                if request.method == "PUT", isArmed.withLock({ let was = $0; $0 = false; return was }) { state.buckets["bucket"]?["a"] = .init(data: Data("theirs".utf8), tag: "\"9\"") }
                return nil
            }
        }
        defer { server.stop() }
        server.set("a", "old")
        let (provider, root) = try connected(server)
        let version = try await provider.stat(root.child("a")).version
        #expect(await failure { try await save(provider, root.child("a"), Data("x".utf8), WriteOptions(disposition: .replace(expecting: version))) }?.code == .changed)
        #expect(server.data("a") == Data("theirs".utf8))
        #expect(await failure { try await provider.delete(root.child("a"), recursively: false, expecting: version) }?.code == .changed)
        #expect(server.keys() == ["a"])
    }

    @Test(arguments: [(TinyS3.Conditions.checked, true, true), (.checked, false, false), (.ignored, true, false), (.refused, true, false)])
    func conditionsAreClaimedOnlyWhenProven(_ conditions: TinyS3.Conditions, _ takesTwo: Bool, _ isClaimed: Bool) async throws {
        let server = try TinyS3 { ($0.conditions, $0.takesTwoConditions) = (conditions, takesTwo) }
        defer { server.stop() }
        let (provider, root) = try connected(server)
        #expect(try await !provider.capabilities(at: root).supports(.conditionalWrite))
        try await save(provider, root.child("a"), Data("1".utf8))
        #expect(try await provider.capabilities(at: root).supports(.conditionalWrite) == isClaimed)
        // Asking left nothing behind
        #expect(server.keys() == ["a"] && server.data("a") == Data("1".utf8))
        try await save(provider, root.child("a"), Data("2".utf8), WriteOptions(disposition: .replace(expecting: nil)))
        try await save(provider, root.child("b"), long)
        #expect(server.data("a") == Data("2".utf8) && server.data("b") == long)
        #expect(await failure { try await save(provider, root.child("a"), Data("3".utf8)) }?.code == .alreadyExists)
        await provider.disconnect()
        #expect(try await !provider.capabilities(at: root).supports(.conditionalWrite))
    }

    @Test func aServerThatAlwaysRefusesIsNotAskedForEver() async throws {
        let server = try TinyS3 { $0.bend = { request, _ in request.method == "PUT" ? refuse(412, "PreconditionFailed") : nil } }
        defer { server.stop() }
        let (provider, root) = try connected(server)
        #expect(await failure { try await save(provider, root.child("a"), Data("1".utf8)) }?.code == .changed)
        #expect(server.server.requests("PUT").count < 10 && server.keys().isEmpty)
    }

    // MARK: Copy

    @Test func aLargeCopyGoesInPartsAndKeepsWhatBelongsToTheFile() async throws {
        let server = try TinyS3()
        defer { server.stop() }
        server.set("source +é", String(repeating: "0123456789", count: 5), headers: ["Content-Type": "text/x-test", "x-amz-meta-note": "kept"])
        let (provider, root) = try connected(server) { ($0.largestCopy, $0.copyPart) = (20, 20) }
        let entry = try await provider.copy(root.child("source +é"), to: root.child("target"), disposition: .createNew)
        #expect(entry.size == 50 && server.data("target") == server.data("source +é") && server.uploads == 0)
        let headers = server.state.withLock { $0.buckets["bucket"]?["target"]?.headers }
        #expect(headers?["content-type"] == "text/x-test" && headers?["x-amz-meta-note"] == "kept")
    }

    @Test func aSourceThatChangesEndsTheCopy() async throws {
        let isArmed = Locked(true)
        let server = try TinyS3 {
            $0.bend = { request, state in
                if request.headers["x-amz-copy-source"] != nil, isArmed.withLock({ let was = $0; $0 = false; return was }) {
                    state.buckets["bucket"]?["source"] = .init(data: Data("new".utf8), tag: "\"9\"")
                }
                return nil
            }
        }
        defer { server.stop() }
        server.set("source", "old")
        let (provider, root) = try connected(server)
        #expect(await failure { _ = try await provider.copy(root.child("source"), to: root.child("target"), disposition: .createNew) }?.code == .changed)
        #expect(server.keys() == ["source"])
    }

    // MARK: Folders

    @Test func aFolderThatNobodyMadeGoesWithItsLastItem() async throws {
        let server = try TinyS3()
        defer { server.stop() }
        server.set("f/a")
        let (provider, root) = try connected(server)
        #expect(try await provider.stat(root.child("f")).kind == .folder)
        #expect(await failure { try await provider.delete(root.child("f"), recursively: false, expecting: nil) }?.code == .folderNotEmpty)
        try await provider.delete(root.child("f", "a"), recursively: false, expecting: nil)
        #expect(await failure { _ = try await provider.stat(root.child("f")) }?.code == .notFound)
        let made = try await provider.createFolder(root.child("g"))
        #expect(server.keys() == ["g/"])
        #expect(try await provider.list(made.location, after: nil).entries.isEmpty)
    }

    /// The user never saw them, so they do not go unseen either
    @Test(arguments: ["f/../x", "f//x", "f/sub//", "f/./x"]) func aFolderWithHiddenKeysIsNotDeleted(_ key: String) async throws {
        let server = try TinyS3 { $0.page = 2 }
        defer { server.stop() }
        for key in ["f/a", "f/b", "f/c", "f/z", key] { server.set(key) }
        let (provider, root) = try connected(server)
        #expect(await failure { try await provider.delete(root.child("f"), recursively: true, expecting: nil) }?.code == .folderNotEmpty)
        #expect(server.keys().count == 5)
    }

    @Test(arguments: [true, false]) func aFolderGoesWithAllItHolds(_ knowsBatches: Bool) async throws {
        let server = try TinyS3 { ($0.page, $0.knowsBatches) = (3, knowsBatches) }
        defer { server.stop() }
        for key in ["f/", "f/a", "f/b&<c>", "f/line\nbreak", "f/s/", "f/s/deep/x", "f/z", "f2", "fa/x", "e"] { server.set(key) }
        let (provider, root) = try connected(server)
        try await provider.delete(root.child("f"), recursively: true, expecting: nil)
        #expect(server.keys() == ["e", "f2", "fa/x"])
        #expect(server.server.requests("POST").count == (knowsBatches ? 3 : 1))
    }

    @Test func bothSpellingsOfANameAreDeleted() async throws {
        let isGone = Locked(false)
        let server = try FakeServer { request in
            switch request.method {
            case "HEAD": return TinyS3.headOnly(respond(404))
            case "POST":
                isGone.withLock { $0 = true }
                return respond(200, [:], "<DeleteResult/>")
            default: return listing(isGone.withLock { $0 } ? [] : ["f/\u{e9}", "f/e\u{301}"])
            }
        }
        defer { server.stop() }
        let (provider, root) = try connect(profile(port: server.port))
        #expect(try await provider.list(root.child("f"), after: nil).entries.count == 2)
        try await provider.delete(root.child("f"), recursively: true, expecting: nil)
        #expect(try XMLNode.read(try #require(server.requests("POST").first).body).all("Object").count == 2)
    }

    @Test func aDeletionThatStopsHalfwaySaysSo() async throws {
        let server = try TinyS3 {
            $0.bend = { request, _ in
                request.query["delete"] != nil ? respond(200, [:], "<DeleteResult><Error><Key>f/a</Key><Code>AccessDenied</Code></Error></DeleteResult>") : nil
            }
        }
        defer { server.stop() }
        server.set("f/a")
        let (provider, root) = try connected(server)
        let error = await failure { try await provider.delete(root.child("f"), recursively: true, expecting: nil) }
        #expect(error?.code == .permissionDenied && error?.effect == .unknown)
    }

    @Test func bucketsAreNeitherMadeNorRemoved() async throws {
        let server = try TinyS3 { $0.buckets["second"] = ["a": .init(data: Data(), tag: "\"1\"")] }
        defer { server.stop() }
        let (provider, root) = try connect(profile(port: server.port, bucket: ""))
        #expect(try await provider.list(root, after: nil).entries.count == 2)
        #expect(await failure { _ = try await provider.createFolder(root.child("third")) }?.code == .unsupported)
        #expect(await failure { try await provider.delete(root.child("second"), recursively: true, expecting: nil) }?.code == .unsupported)
        #expect(await failure { _ = try await provider.write(root.child("file"), options: WriteOptions()) }?.code == .unsupported)
        #expect(try await provider.capabilities(at: root).features.isEmpty)
        let copy = try await provider.copy(root.child("second", "a"), to: root.child("bucket", "b"), disposition: .createNew)
        #expect(copy.size == 0 && server.keys() == ["b"] && server.keys("second") == ["a"])
    }
}
