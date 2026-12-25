import Foundation
import NSpaceContracts
import NSpaceSSH
import NSpaceTestSupport
import Testing
@testable import SFTP

// Servers that lie, stall or leave. A scripted server on the loopback address speaks; `nc` stands where ssh would.

fileprivate struct Packet {
    /// With the length in front
    static func frame(_ body: Data) -> Data {
        var length = PacketBuilder()
        length.add(UInt32(body.count))
        return length.bytes + body
    }

    static func make(_ type: PacketType, _ fill: (inout PacketBuilder) -> Void) -> Data {
        var body = PacketBuilder()
        body.add(type.rawValue)
        fill(&body)
        return frame(body.bytes)
    }

    static let version = make(.version) { $0.add(UInt32(3)) }

    /// The request number of a framed request
    static func id(_ request: Data) -> UInt32 {
        var parser = PacketParser(Data(request.dropFirst(5)))
        return parser.uint32() ?? 0
    }

    static func answer(_ type: PacketType, _ fill: @escaping @Sendable (inout PacketBuilder) -> Void) -> ScriptedServer.Step {
        .reply { request in
            make(type) {
                $0.add(id(request))
                fill(&$0)
            }
        }
    }

    static func status(_ code: UInt32) -> ScriptedServer.Step {
        answer(.status) {
            $0.add(code)
            $0.add("said the server")
            $0.add("en")
        }
    }

    static func attributes(_ permissions: UInt32, size: UInt64, modified: UInt32 = 1_000) -> Data {
        var builder = PacketBuilder()
        builder.add(UInt32(0xD))
        builder.add(size)
        builder.add(permissions)
        builder.add(modified)
        builder.add(modified)
        return builder.bytes
    }

    static func names(_ names: [Data], count: UInt32? = nil, _ permissions: UInt32 = 0o100644) -> ScriptedServer.Step {
        answer(.name) { packet in
            packet.add(count ?? UInt32(names.count))
            for name in names {
                packet.add(name)
                packet.add("-rw-r--r--")
                raw(&packet, attributes(permissions, size: 1))
            }
        }
    }

    static func raw(_ packet: inout PacketBuilder, _ bytes: Data) { for byte in bytes { packet.add(byte) } }

    static let receive = ScriptedServer.Step.receive(.whole { data in
        guard data.count >= 4 else { return nil }
        let length = 4 + data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        return data.count >= length ? length : nil
    })
    static let hello: [ScriptedServer.Step] = [receive, .send(version)]
    static let handle = answer(.handle) { $0.add("h") }
    static func lstat(_ permissions: UInt32 = 0o100644, size: UInt64 = 10) -> ScriptedServer.Step {
        answer(.attributes) { raw(&$0, attributes(permissions, size: size)) }
    }
}

fileprivate typealias Step = ScriptedServer.Step

/// Runs the script, and checks that nothing of the connection stays behind
private func scripted(_ steps: [Step], silenceLimit: Duration = .seconds(60), connectLimit: Duration = .seconds(60),
                      _ body: (SFTPFileSystem, ScriptedServer) async throws -> Void) async throws {
    try await ScriptedServer.run(steps) { server in
        let files = fileSystem("/usr/bin/nc", ["127.0.0.1", String(server.port)], silenceLimit: silenceLimit, connectLimit: connectLimit)
        try await body(files, server)
        await files.disconnect()
        #expect(await eventually { server.openConnections == 0 })
    }
}

@Suite(.timeLimit(.minutes(5))) struct HostileServerTests {
    // MARK: Packets

    @Test func textInsteadOfSFTPIsExplained() async throws {
        try await scripted([.send("Welcome to the server!\r\n"), .silence]) { files, _ in
            let error = await failure { _ = try await files.stat(files.root) }
            #expect(error?.code == .serverFailure)
            #expect(error?.detail?.contains(".bashrc") == true)
        }
    }

    @Test(arguments: [UInt32(0), 1 << 20, .max]) func aFalseLengthEndsTheConnection(_ length: UInt32) async throws {
        var packet = PacketBuilder()
        packet.add(length)
        try await scripted(Packet.hello + [Packet.receive, .send(packet.bytes), .silence]) { files, _ in
            #expect(await failure { _ = try await files.stat(files.root) }?.code == .serverFailure)
        }
    }

    @Test func anAnswerNobodyAskedForEndsTheConnection() async throws {
        let stray = Packet.make(.attributes) {
            $0.add(UInt32(4_000_000))
            Packet.raw(&$0, Packet.attributes(0o040755, size: 0))
        }
        try await scripted(Packet.hello + [Packet.receive, .send(stray), .silence]) { files, _ in
            #expect(await failure { _ = try await files.stat(files.root) }?.code == .serverFailure)
        }
    }

    @Test func aSecondAnswerEndsTheConnection() async throws {
        try await scripted(Packet.hello + [Packet.receive, Packet.lstat(0o040755), Packet.lstat(0o040755), .silence]) { files, server in
            _ = await failure { _ = try await files.stat(files.root) }
            #expect(await eventually { server.openConnections == 0 })
        }
    }

    @Test(arguments: [PacketType.data, .handle, .name, .attributes]) func aCutAnswerIsRefused(_ type: PacketType) async throws {
        let cut = Packet.answer(type) {
            $0.add(UInt32.max)
            $0.add(UInt8(1))
        }
        try await scripted(Packet.hello + [Packet.receive, cut, .silence]) { files, _ in
            #expect(await failure { _ = try await files.stat(files.root) }?.code == .serverFailure)
        }
    }

    @Test func anAnswerOfTheWrongKindIsRefused() async throws {
        try await scripted(Packet.hello + [Packet.receive, Packet.handle, .silence]) { files, _ in
            #expect(await failure { _ = try await files.stat(files.root) }?.code == .serverFailure)
        }
    }

    @Test func anotherVersionIsRefused() async throws {
        try await scripted([Packet.receive, .send(Packet.make(.version) { $0.add(UInt32(2)) }), .silence]) { files, _ in
            #expect(await failure { _ = try await files.stat(files.root) }?.code == .unsupported)
        }
    }

    // MARK: Names

    @Test func unsafeNamesAreLeftOutAndCounted() async throws {
        let bad = ["../../etc/passwd", "a/b", "/", "", "nul\0"].map { Data($0.utf8) }
        let good = ["..hidden", "line\nbreak", "\u{202E}gpj.exe"].map { Data($0.utf8) }
        let binary = Data([0x66, 0xFF, 0xFE])
        let names = Packet.names([Data(".".utf8), Data("..".utf8)] + bad + good + [binary, good[0]])
        // The listing asks twice at once, then closes
        try await scripted(Packet.hello + [Packet.receive, Packet.handle, Packet.receive, names, .forever([Packet.receive, Packet.status(1)])]) { files, _ in
            let listing = try await files.listing(of: files.root)
            #expect(listing.unsafeNames == bad.count + 1, "the unsafe ones, and the one sent twice")
            #expect(listing.entries.count == good.count + 1)
            #expect(listing.entries.allSatisfy { $0.location.parent == files.root })
            let names = listing.entries.compactMap(\.location.displayName)
            #expect(names.contains("line\u{FFFD}break"))
            #expect(names.contains("\u{FFFD}gpj.exe"))
            let odd = try #require(listing.entries.first { $0.location.remote?.components.last?.id != nil })
            #expect(try files.path(odd.location) == Data("/".utf8) + binary)
        }
    }

    @Test func aFalseCountOfNamesIsRefused() async throws {
        let names = Packet.names([Data("a".utf8)], count: .max)
        try await scripted(Packet.hello + [Packet.receive, Packet.handle, Packet.receive, names, .silence]) { files, _ in
            #expect(await failure { _ = try await files.listAll(files.root) }?.code == .serverFailure)
        }
    }

    @Test func aListingWithoutEndOrNamesStops() async throws {
        try await scripted(Packet.hello + [Packet.receive, Packet.handle, .forever([Packet.receive, Packet.names([])])]) { files, _ in
            #expect(await failure { _ = try await files.listAll(files.root) }?.code == .serverFailure)
        }
    }

    @Test func aListingOfUselessNamesStops() async throws {
        let useless = Packet.names([Data](repeating: Data("a/b".utf8), count: 5000))
        try await scripted(Packet.hello + [Packet.receive, Packet.handle, .forever([Packet.receive, useless])]) { files, _ in
            #expect(await failure { _ = try await files.listAll(files.root) }?.code == .serverFailure)
        }
    }

    @Test func anIDFromASavedSessionCannotLeaveTheFolder() throws {
        let files = fileSystem("/usr/bin/false")
        for bytes in ["..", "a/b", "plain", ""] {
            let id = ItemID(rawValue: "bytes:" + Data(bytes.utf8).base64EncodedString())
            let location = FileLocation.remote(RemoteLocation(connection: files.connection).appending(try #require(RemoteName("x")), id: id))
            #expect(throws: FileSystemError.self) { try files.path(location) }
        }
        let other = ItemID(rawValue: "bytes:" + Data([0xFF]).base64EncodedString())
        let mismatch = FileLocation.remote(RemoteLocation(connection: files.connection).appending(try #require(RemoteName("innocent")), id: other))
        #expect(throws: FileSystemError.self) { try files.path(mismatch) }
    }

    // MARK: Content

    @Test func moreDataThanAskedForIsRefused() async throws {
        try await scripted(Packet.hello + [
            Packet.receive, Packet.lstat(), Packet.receive, Packet.handle, Packet.receive, Packet.lstat(),
            Packet.receive, Packet.answer(.data) { $0.add(Data(count: 11)) }, .silence,
        ]) { files, _ in
            let reader = try await files.read(files.root.child("a"), range: .all, expecting: nil)
            #expect(await failure { _ = try await reader.read(upTo: 100) }?.code == .serverFailure)
            await reader.close()
        }
    }

    @Test func aFileThatEndsEarlyIsNotWhole() async throws {
        try await scripted(Packet.hello + [
            Packet.receive, Packet.lstat(), Packet.receive, Packet.handle, Packet.receive, Packet.lstat(),
            Packet.receive, Packet.answer(.data) { $0.add("1234") }, .forever([Packet.receive, Packet.status(1)]),
        ]) { files, _ in
            let reader = try await files.read(files.root.child("a"), range: .all, expecting: nil)
            #expect(await failure { _ = try await readAll(reader) }?.code == .changed)
            await reader.close()
        }
    }

    /// The server answers only after it has twenty requests, so a client that waits for each one would never go on
    @Test func requestsDoNotWaitForEachOther() async throws {
        let twenty = 20, content = pattern(twenty * 32 * 1024)
        let accept = Step.reply { last in
            (0..<UInt32(twenty)).reduce(Data()) { answers, back in
                answers + Packet.make(.status) {
                    $0.add(Packet.id(last) - back)
                    $0.add(UInt32(0))
                }
            }
        }
        try await scripted(Packet.hello + [Packet.receive, Packet.status(2), Packet.receive, Packet.handle]
            + [Step](repeating: Packet.receive, count: twenty) + [accept, Packet.receive, Packet.status(0), Packet.receive, Packet.status(0), .silence]) { files, _ in
            let writer = try await files.write(files.root.child("a"), options: WriteOptions())
            try await writer.write(content)
            try await writer.abort()
        }
    }

    // MARK: Silence, loss, cancelling

    @Test func aSilentServerTimesOut() async throws {
        try await scripted([.silence], connectLimit: .milliseconds(200)) { files, _ in
            #expect(await failure { _ = try await files.stat(files.root) }?.code == .timedOut)
        }
        try await scripted(Packet.hello + [.silence], silenceLimit: .milliseconds(200)) { files, _ in
            let error = await failure { _ = try await files.stat(files.root) }
            #expect(error?.code == .timedOut)
            #expect(error?.effect == FileSystemError.Effect.none)
        }
    }

    @Test(arguments: [[], Packet.hello]) fileprivate func aCancelDoesNotWaitForTheServer(_ start: [Step]) async throws {
        try await scripted(start + [.silence]) { files, server in
            let call = Task { try await files.stat(files.root) }
            #expect(await eventually { server.events.contains { if case .received = $0.kind { true } else { false } } })
            let began = ContinuousClock.now
            call.cancel()
            await #expect(throws: CancellationError.self) { try await call.value }
            #expect(ContinuousClock.now - began < .seconds(30), "the limit for silence is a minute")
        }
    }

    @Test func aLostAnswerToAChangeIsUnknown() async throws {
        try await scripted(Packet.hello + [Packet.receive, .reset]) { files, _ in
            let place = try files.root.child("a")
            let error = await failure { _ = try await files.createFolder(place) }
            #expect(error?.code == .interrupted)
            #expect(error?.effect == .unknown)
            #expect(error?.location == place)
        }
    }

    @Test func aLostCommitIsUnknownAndTheAbortSaysWhatMayBeLeft() async throws {
        let free = [Packet.receive, Packet.status(2)]
        try await scripted(Packet.hello + free + [Packet.receive, Packet.handle] + [Packet.receive, Packet.status(0)] // Write
            + [Packet.receive, Packet.lstat(size: 1), Packet.receive, Packet.status(0)] // Look, close
            + free + [Packet.receive, .reset]) { files, _ in
            let writer = try await files.write(files.root.child("a"), options: WriteOptions())
            try await writer.write(Data("x".utf8))
            let error = await failure { _ = try await writer.commit() }
            #expect(error?.effect == .unknown)
            let left = await failure { try await writer.abort() }
            #expect(left?.effect == .unknown)
            #expect(left?.location?.displayName?.hasPrefix(".nspace-partial-") == true)
        }
    }

    /// The old file is removed, and then the new one cannot get its name
    @Test func theOnlyCopyIsNeverRemoved() async throws {
        try await scripted(Packet.hello + [
            Packet.receive, Packet.lstat(), Packet.receive, Packet.handle, Packet.receive, Packet.status(0),
            // Permissions of the old file, look, close
            Packet.receive, Packet.status(0), Packet.receive, Packet.lstat(size: 1), Packet.receive, Packet.status(0),
            Packet.receive, Packet.lstat(), Packet.receive, Packet.status(0), Packet.receive, Packet.status(3), .silence,
        ]) { files, server in
            let writer = try await files.write(files.root.child("a"), options: WriteOptions(disposition: .replace(expecting: nil)))
            try await writer.write(Data("x".utf8))
            for error in [await failure { _ = try await writer.commit() }, await failure { try await writer.abort() },
                          await failure { try await writer.abort() }] {
                #expect(error?.effect == .unknown)
                #expect(error?.location?.displayName?.hasPrefix(".nspace-partial-") == true)
            }
            let sent = server.received()
            #expect(sent.range(of: Data([PacketType.remove.rawValue]) + Data([0, 0, 0])) != nil)
            await files.disconnect()
        }
    }

    /// Cancelled while the file is being opened: the handle that comes too late is closed and the file removed
    @Test func aLateHandleIsCleanedUp() async throws {
        try await scripted(Packet.hello + [
            Packet.receive, Packet.status(2), Packet.receive, .hold("open"), Packet.handle, Packet.receive, Packet.status(0), Packet.receive,
            Packet.status(0), .perform { #expect($0[4] == PacketType.remove.rawValue) }, .silence,
        ]) { files, server in
            let call = Task { try await files.write(files.root.child("a"), options: WriteOptions()) }
            #expect(await eventually { server.events.contains { $0.kind == .holding("open") } })
            call.cancel()
            await #expect(throws: CancellationError.self) { _ = try await call.value }
            let before = server.received().count
            server.release("open")
            #expect(await eventually { server.received().count > before + 20 })
            #expect(server.problems.isEmpty)
        }
    }

    // MARK: The process

    @Test func aDeadProcessIsReportedAndTheNextCallConnectsAgain() async throws {
        try await RealServer.run { server in
            try await server.save(Data("x".utf8), to: "a")
            let session = try await server.files.connector.session()
            let pid = try #require(session.processID)
            let writer = try await server.files.write(server.at("b"), options: WriteOptions())
            kill(pid, SIGKILL)
            #expect(await eventually { !session.isAlive })
            #expect(await failure { try await writer.write(Data("x".utf8)); _ = try await writer.commit() }?.code == .interrupted)
            #expect(await failure { try await writer.abort() }?.effect == .unknown)
            #expect(try await server.files.stat(server.at("a")).size == 1)
            #expect(!isRunning(pid))
        }
    }

    /// One that ignores the end of its input and SIGTERM, with a child of its own
    @Test func aStubbornProcessIsEnded() async throws {
        let files = fileSystem("/bin/sh", ["-c", "trap '' TERM; while :; do /bin/sleep 1; done"], connectLimit: .seconds(60))
        let call = Task { try await files.stat(files.root) }
        let session = Session(files.settings)
        let own = Task { try await session.start(Launch(path: "/bin/sh", arguments: ["-c", "trap '' TERM; while :; do /bin/sleep 1; done"], environment: [:])) }
        #expect(await eventually { session.processID != nil })
        let pid = try #require(session.processID)
        call.cancel()
        own.cancel()
        await #expect(throws: CancellationError.self) { _ = try await call.value }
        await #expect(throws: CancellationError.self) { try await own.value }
        #expect(await eventually { killpg(pid, 0) != 0 })
    }

    @Test func aProgramThatIsMissingIsAnError() async {
        let files = fileSystem("/nonexistent/ssh")
        #expect(await failure { _ = try await files.stat(files.root) }?.code == .serverFailure)
    }

    @Test func connectionsLeaveNoDescriptorsBehind() async throws {
        let before = openSockets()
        for _ in 0..<20 {
            try await RealServer.run { server in _ = try await server.files.listAll(server.place) }
        }
        // Other tests open some at the same time, but never as many as twenty connections would leave
        #expect(await eventually { openSockets() < before + 40 })
    }

    private func openSockets() -> Int {
        (0..<Int32(getdtablesize())).count {
            var info = stat()
            return fstat($0, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
        }
    }
}
