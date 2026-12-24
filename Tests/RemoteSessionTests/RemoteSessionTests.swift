import Foundation
import NSpaceContracts
import NSpaceTestSupport
import RemoteSession
import Testing

private func expect(_ code: FileSystemError.Code, sourceLocation: SourceLocation = #_sourceLocation,
                    _ body: () async throws -> Void) async {
    do {
        try await body()
        Issue.record("Expected \(code)", sourceLocation: sourceLocation)
    } catch let error as FileSystemError {
        #expect(error.code == code, sourceLocation: sourceLocation)
    } catch {
        Issue.record("Expected \(code), got \(error)", sourceLocation: sourceLocation)
    }
}

/// A server, a session on it, and a clock the test moves
private struct Bench {
    let system: InMemoryFileSystem
    let session: RemoteSession
    let time = ManualTime()

    init(_ profile: InMemoryFileSystem.Profile = .webDAV, _ change: (inout SessionPolicy) -> Void = { _ in }) {
        system = InMemoryFileSystem(profile)
        var policy = SessionPolicy()
        change(&policy)
        // At 1 the delays are the longest the policy allows, so tests can name them
        session = RemoteSession(system, root: system.root, policy: policy,
                                clock: SessionClock(now: { [time] in time.now }, sleep: { [time] in try await time.sleep($0) }, random: { 1 }))
    }

    var root: FileLocation { system.root }

    func count(_ operation: InMemoryFileSystem.Operation) async -> Int { await system.log.filter { $0 == operation }.count }

    /// Waits until someone sleeps that long, then lets that time pass
    func pass(_ duration: Duration, sourceLocation: SourceLocation = #_sourceLocation) async {
        #expect(await eventually { time.sleeping.contains(duration) }, "nobody waits \(duration), but \(time.sleeping)",
                sourceLocation: sourceLocation)
        time.advance(by: duration)
    }

    @discardableResult
    func save(_ text: String, to path: String) async throws -> FileEntry {
        let writer = try await session.write(system.location(path), options: WriteOptions(disposition: .replace(expecting: nil)))
        try await writer.write(Data(text.utf8))
        return try await writer.commit()
    }
}

/// The last status a pane was given, for tests that wait for one
private actor Pane {
    private(set) var status: FolderStatus?
    private(set) var count = 0
    private var task: Task<Void, Never>?

    init(_ session: RemoteSession, _ folder: FileLocation) async {
        let updates = await session.updates(of: folder)
        task = Task { for await status in updates { show(status) } }
    }

    private func show(_ status: FolderStatus) {
        self.status = status
        count += 1
    }

    var names: [String]? { status?.listing?.entries.compactMap(\.location.displayName).sorted() }
    func close() { task?.cancel() }
}

@Suite(.timeLimit(.minutes(5))) struct RemoteSessionConformanceTests {
    private static let servers: [(String, InMemoryFileSystem.Profile)] = [
        ("full", .full), ("sftp", .sftp), ("ftp", .ftp), ("webDAV", .webDAV), ("smb", .smb), ("s3", .s3), ("drive", .googleDrive),
    ]

    /// Whatever runs on a provider runs on a session just as well
    @Test(arguments: ProviderConformance.rules) func aSessionIsAProvider(_ rule: ConformanceRule) async throws {
        for (name, profile) in Self.servers {
            let system = InMemoryFileSystem(profile)
            await #expect(throws: Never.self, "\(name)") {
                try await rule.verify {
                    ConformanceSubject(provider: RemoteSession(system, root: system.root), folder: system.root, capabilities: profile.capabilities)
                }
            }
            #expect(await system.unfinishedUploads == 0)
        }
    }
}

@Suite(.timeLimit(.minutes(5))) struct RepeatTests {
    @Test func aTypedPathIsTheProvidersToRead() async throws {
        let bench = Bench()
        await bench.system.setHome("home/me")
        #expect(try await bench.session.locate("~/a", from: bench.root) == bench.system.location("home/me/a"))
    }

    @Test func aReadIsRepeatedWithGrowingDelays() async throws {
        let bench = Bench()
        try await bench.system.seed("a")
        await bench.system.inject(.init(.stat, .interrupted, times: 3))
        async let entry = bench.session.stat(bench.system.location("a"))
        for delay in [500, 1000, 2000] { await bench.pass(.milliseconds(delay)) }
        #expect(try await entry.size == 7)
        #expect(await bench.count(.stat) == 4)
        #expect(await bench.session.state == .online)
    }

    @Test func itGivesUpAndSaysOffline() async throws {
        let bench = Bench()
        await bench.system.setOnline(false)
        let listing = Task { try await bench.session.list(bench.root, after: nil) }
        for delay in [500, 1000, 2000] { await bench.pass(.milliseconds(delay)) }
        await expect(.offline) { _ = try await listing.value }
        #expect(await bench.session.state == .offline(.offline))
        // Known by now, so the next one does not wait
        await expect(.offline) { _ = try await bench.session.list(bench.root, after: nil) }
        #expect(await bench.count(.list) == 5)
    }

    @Test func theServerSaysHowLongToWait() async throws {
        let bench = Bench()
        await bench.system.inject(.init(.stat, .throttled, retryAfter: .seconds(7)))
        async let entry = bench.session.stat(bench.root)
        await bench.pass(.seconds(7))
        #expect(try await entry.kind == .folder)

        // Too long to keep someone waiting without a word
        await bench.system.inject(.init(.stat, .throttled, retryAfter: .seconds(3600)))
        await expect(.throttled) { _ = try await bench.session.stat(bench.root) }
        #expect(bench.time.sleeping.isEmpty)
    }

    @Test func whatCannotSucceedIsNotRepeated() async throws {
        let bench = Bench()
        for code in [FileSystemError.Code.permissionDenied, .authenticationFailed, .unsupported] {
            await bench.system.inject(.init(.stat, code))
            await expect(code) { _ = try await bench.session.stat(bench.root) }
        }
        #expect(await bench.count(.stat) == 3)
    }

    @Test(arguments: [InMemoryFileSystem.Fault.Moment.before, .after])
    func aChangeIsSentOnce(_ moment: InMemoryFileSystem.Fault.Moment) async throws {
        let bench = Bench()
        try await bench.system.seed("a")
        await bench.system.inject(.init(.delete, .interrupted, moment: moment))
        await expect(.interrupted) { try await bench.session.delete(bench.system.location("a"), recursively: false, expecting: nil) }
        await bench.system.inject(.init(.createFolder, .timedOut, moment: moment))
        await expect(.timedOut) { _ = try await bench.session.createFolder(bench.system.location("docs")) }
        await bench.system.inject(.init(.commit, .interrupted, moment: moment))
        await expect(.interrupted) { try await bench.save("x", to: "b") }
        for operation in [InMemoryFileSystem.Operation.delete, .createFolder, .commit] { #expect(await bench.count(operation) == 1) }
        #expect(bench.time.sleeping.isEmpty)
    }

    @Test func waitingForARepeatEndsWithTheTask() async throws {
        let bench = Bench()
        await bench.system.inject(.init(.stat, .interrupted))
        let task = Task { try await bench.session.stat(bench.root) }
        #expect(await eventually { !bench.time.sleeping.isEmpty })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await bench.count(.stat) == 1)
    }

    @Test func aBrokenReadGoesOnWhereItStopped() async throws {
        let bench = Bench()
        try await bench.system.seed("a", "0123456789")
        await bench.system.inject(.init(.read, .interrupted, skipping: 1))
        let reader = try await bench.session.read(bench.system.location("a"), range: ByteRange(offset: 1, length: 8), expecting: nil)
        #expect(try await reader.read(upTo: 3) == Data("123".utf8))
        async let rest = reader.read(upTo: 100)
        await bench.pass(.milliseconds(500))
        #expect(try await rest == Data("45678".utf8))
        #expect(try await reader.read(upTo: 100) == nil)
        await reader.close()
        #expect(await bench.count(.openRead) == 2)
    }

    @Test func aBrokenReadNeverContinuesInAnotherVersion() async throws {
        let bench = Bench()
        try await bench.system.seed("a", "0123456789")
        await bench.system.inject(.init(.read, .interrupted, skipping: 1))
        let reader = try await bench.session.read(bench.system.location("a"), range: .all, expecting: nil)
        _ = try await reader.read(upTo: 3)
        try await bench.system.seed("a", "abcdefghij")
        let rest = Task { try await reader.read(upTo: 100) }
        await bench.pass(.milliseconds(500))
        await expect(.changed) { _ = try await rest.value }

        // A weak version proves nothing, so the read is not continued at all
        let weak = Bench(.sftp)
        try await weak.system.seed("a", "0123456789")
        await weak.system.inject(.init(.read, .interrupted))
        let other = try await weak.session.read(weak.system.location("a"), range: .all, expecting: nil)
        await expect(.interrupted) { _ = try await other.read(upTo: 3) }
        #expect(await weak.count(.openRead) == 1)
    }
}

@Suite(.timeLimit(.minutes(5))) struct ListingCacheTests {
    @Test func aListingIsKeptForTheEyesOnly() async throws {
        let bench = Bench { $0.freshFor = .seconds(60) }
        try await bench.system.seed("a")
        try await bench.system.seedRawName("../evil")
        #expect(await bench.session.cachedListing(of: bench.root) == nil)
        let listing = try await bench.session.refresh(bench.root)
        #expect(await bench.session.cachedListing(of: bench.root) == listing)
        #expect(listing.unsafeNames == 1)
        #expect(listing.capabilities == bench.system.profile.capabilities)

        // Asking the provider still asks the server
        try await bench.system.seed("b")
        #expect(try await bench.session.listAll(bench.root).count == 2)
        #expect(await bench.count(.list) == 2)

        bench.time.advance(by: .seconds(61))
        #expect(listing.age(at: bench.time.now) == .seconds(61))
        #expect(!listing.isFresh(at: bench.time.now, in: .online))
        #expect(listing.isFresh(at: listing.readAt, in: .online))
        #expect(!listing.isFresh(at: listing.readAt, in: .offline(.offline)))
    }

    @Test func theRevisionFollowsTheContents() async throws {
        let bench = Bench()
        try await bench.system.seed("a")
        let first = try await bench.session.refresh(bench.root)
        #expect(try await bench.session.refresh(bench.root).revision == first.revision)
        try await bench.system.seed("a", "edited")
        #expect(try await bench.session.refresh(bench.root).revision != first.revision)
    }

    @Test func theLeastUsedListingGoesFirst() async throws {
        let bench = Bench { $0.maxCachedEntries = 5 }
        for path in ["one/1", "one/2", "two/1", "two/2", "three/1", "three/2", "big/1", "big/2", "big/3", "big/4", "big/5", "big/6"] {
            try await bench.system.seed(path)
        }
        for name in ["one", "two"] { try await bench.session.refresh(bench.system.location(name)) }
        #expect(await bench.session.cachedListing(of: bench.system.location("one")) != nil)
        try await bench.session.refresh(bench.system.location("three"))
        #expect(await bench.session.cachedListing(of: bench.system.location("two")) == nil)
        // Larger than the whole cache: shown, not kept, and nothing is thrown out for it
        #expect(try await bench.session.refresh(bench.system.location("big")).entries.count == 6)
        for (name, isKept) in [("one", true), ("three", true), ("big", false)] {
            #expect((await bench.session.cachedListing(of: bench.system.location(name)) != nil) == isKept, "\(name)")
        }
    }

    @Test func ourOwnChangeDropsWhatItTouched() async throws {
        let bench = Bench()
        for path in ["docs/a", "docs/inner/b", "other/c", "docsother/d"] { try await bench.system.seed(path) }
        let folders = ["docs", "docs/inner", "other", "docsother"]
        func fill() async throws {
            for folder in folders { try await bench.session.refresh(bench.system.location(folder)) }
        }
        func kept() async -> [String] {
            var kept: [String] = []
            for folder in folders where await bench.session.cachedListing(of: bench.system.location(folder)) != nil { kept.append(folder) }
            return kept
        }
        try await fill()
        try await bench.save("x", to: "docs/new")
        #expect(await kept() == ["docs/inner", "other", "docsother"])
        try await fill()
        _ = try await bench.session.move(bench.system.location("docs/a"), to: bench.system.location("other/a"), disposition: .createNew)
        #expect(await kept() == ["docs/inner", "docsother"])
        try await fill()
        try await bench.session.delete(bench.system.location("docs"), recursively: true, expecting: nil)
        #expect(await kept() == ["other", "docsother"])
    }

    @Test func withoutRealFoldersTheParentsAreDroppedToo() async throws {
        let bench = Bench(.s3)
        try await bench.system.seed("logs/2026/a")
        try await bench.session.refresh(bench.root)
        try await bench.session.delete(bench.system.location("logs/2026/a"), recursively: false, expecting: nil)
        #expect(await bench.session.cachedListing(of: bench.root) == nil)
    }

    @Test func aLostAnswerDropsTheListingAndACleanFailureDoesNot() async throws {
        let bench = Bench()
        try await bench.system.seed("a")
        try await bench.session.refresh(bench.root)
        await bench.system.inject(.init(.delete, .permissionDenied))
        await expect(.permissionDenied) { try await bench.session.delete(bench.system.location("a"), recursively: false, expecting: nil) }
        #expect(await bench.session.cachedListing(of: bench.root) != nil)
        await bench.system.inject(.init(.delete, .serverFailure, moment: .after))
        await expect(.serverFailure) { try await bench.session.delete(bench.system.location("a"), recursively: false, expecting: nil) }
        #expect(await bench.session.cachedListing(of: bench.root) == nil)
        // Someone else took the item away: the listing that still shows it is wrong
        try await bench.system.seed("b")
        try await bench.session.refresh(bench.root)
        try await bench.system.removeExternally("b")
        await expect(.notFound) { try await bench.session.delete(bench.system.location("b"), recursively: false, expecting: nil) }
        #expect(await bench.session.cachedListing(of: bench.root) == nil)
    }

    @Test func aListingOvertakenByAChangeIsNotKept() async throws {
        let bench = Bench()
        try await bench.system.seed("a")
        _ = try await bench.session.capabilities(at: bench.root)
        await bench.system.hold(.list)
        async let listing = bench.session.refresh(bench.root)
        await bench.system.waitUntilHeld(.list)
        try await bench.save("x", to: "b")
        await bench.system.release(.list)
        _ = try await listing
        #expect(await bench.session.cachedListing(of: bench.root) == nil)
    }

    @Test func anExpiredCursorStartsOverOnce() async throws {
        var profile = InMemoryFileSystem.Profile.webDAV
        profile.pageSize = 2
        let bench = Bench(profile)
        for index in 0..<5 { try await bench.system.seed("f\(index)") }
        await bench.system.inject(.init(.list, .cursorExpired, skipping: 1))
        #expect(try await bench.session.refresh(bench.root).entries.count == 5)
        await bench.system.inject(.init(.list, .cursorExpired, skipping: 1, times: 2))
        await bench.system.inject(.init(.list, .cursorExpired, times: 1))
        await expect(.cursorExpired) { _ = try await bench.session.refresh(bench.root) }
    }

    @Test func aListingWithoutEndIsRefused() async throws {
        var profile = InMemoryFileSystem.Profile.webDAV
        profile.pageSize = 2
        let bench = Bench(profile) { $0.maxListingEntries = 3 }
        for index in 0..<5 { try await bench.system.seed("f\(index)") }
        await expect(.serverFailure) { _ = try await bench.session.refresh(bench.root) }
        #expect(await bench.count(.list) == 2)
    }
}

@Suite(.timeLimit(.minutes(5))) struct VisibleFolderTests {
    @Test func aFolderOnScreenIsAskedForAtTheServersPace() async throws {
        let bench = Bench()   // WebDAV: every 30 seconds
        try await bench.system.seed("a")
        let pane = await Pane(bench.session, bench.root)
        #expect(await eventually { await pane.names == ["a"] })
        let first = await pane.status?.listing
        await bench.pass(.seconds(30))
        #expect(await eventually { await pane.count == 2 })
        #expect(await pane.status?.listing?.revision == first?.revision)
        try await bench.system.seed("b")
        await bench.pass(.seconds(30))
        #expect(await eventually { await pane.names == ["a", "b"] })
        #expect(await bench.count(.list) == 3)
    }

    @Test func aHiddenFolderCostsNothing() async throws {
        let bench = Bench()
        let first = await Pane(bench.session, bench.root), second = await Pane(bench.session, bench.root)
        #expect(await eventually { await first.names == [] })
        #expect(await eventually { await second.names == [] })
        await first.close()
        await bench.pass(.seconds(30))
        #expect(await eventually { await second.count == 2 })
        // One question for both
        #expect(await bench.count(.list) == 2)
        #expect(await eventually { bench.time.sleeping == [.seconds(30)] })
        await second.close()
        #expect(await eventually { bench.time.sleeping.isEmpty })
        #expect(await bench.count(.list) == 2)
    }

    @Test func theLastListingShowsAtOnce() async throws {
        let bench = Bench()
        try await bench.system.seed("a")
        try await bench.session.refresh(bench.root)
        await bench.system.hold(.list)
        let pane = await Pane(bench.session, bench.root)
        #expect(await eventually { await pane.names == ["a"] })
        await bench.system.release(.list)
    }

    @Test func aServerThatReportsChangesIsNotAsked() async throws {
        let bench = Bench(.full)
        let pane = await Pane(bench.session, bench.root)
        #expect(await eventually { await pane.names == [] })
        #expect(await pane.status?.listing?.freshFor == nil)
        #expect(bench.time.sleeping.isEmpty)
        try await bench.system.seed("a")
        await bench.pass(.seconds(1))   // the pause between two listings
        #expect(await eventually { await pane.names == ["a"] })
        await pane.close()
        #expect(await eventually { await bench.system.activeWatches == 0 })
    }

    @Test func manyChangesMakeOneListing() async throws {
        let bench = Bench()
        let pane = await Pane(bench.session, bench.root)
        #expect(await eventually { await pane.names == [] })
        for index in 0..<20 { try await bench.save("x", to: "f\(index)") }
        await bench.pass(.seconds(1))
        #expect(await eventually { await pane.names?.count == 20 })
        #expect(await bench.count(.list) == 2)
    }

    @Test func aManualProviderIsAskedOnlyByTheUser() async throws {
        let bench = Bench(.ftp)
        let pane = await Pane(bench.session, bench.root)
        #expect(await eventually { await pane.names == [] })
        #expect(bench.time.sleeping.isEmpty)
        try await bench.system.seed("a")
        try await bench.session.refresh(bench.root)
        #expect(await eventually { await pane.names == ["a"] })
    }

    @Test func aFolderThatIsGoneSaysSo() async throws {
        let bench = Bench()
        let folder = try await bench.system.seedFolder("docs")
        let pane = await Pane(bench.session, folder)
        #expect(await eventually { await pane.names == [] })
        try await bench.system.removeExternally("docs")
        await bench.pass(.seconds(30))
        #expect(await eventually { await pane.status?.failure == .notFound })
        #expect(await pane.names == [])
        try await bench.system.seed("docs/back")
        await bench.pass(.seconds(30))
        #expect(await eventually { await pane.names == ["back"] })
        #expect(await pane.status?.failure == nil)
    }
}

@Suite(.timeLimit(.minutes(5))) struct ReconnectTests {
    /// A pane on a server that was there and is gone
    private func offlineBench(_ code: FileSystemError.Code = .offline) async throws -> (Bench, Pane) {
        let bench = Bench { $0.maxRepeats = 0 }
        try await bench.system.seed("a")
        let pane = await Pane(bench.session, bench.root)
        #expect(await eventually { await pane.names == ["a"] })
        if code == .offline { await bench.system.setOnline(false) } else { await bench.system.inject(.init(.list, code)) }
        await bench.pass(.seconds(30))
        #expect(await eventually { await pane.status?.failure == code })
        #expect(await bench.session.state == .offline(code))
        return (bench, pane)
    }

    @Test func theLastListingStaysAndTheServerIsTriedLessAndLess() async throws {
        let (bench, pane) = try await offlineBench()
        #expect(await pane.names == ["a"])
        for delay in [2, 4, 8] { await bench.pass(.seconds(delay)) }
        #expect(await eventually { bench.time.sleeping == [.seconds(16)] })
        #expect(await bench.count(.stat) == 3)

        try await bench.system.seed("b")
        await bench.system.setOnline(true)
        await bench.pass(.seconds(16))
        #expect(await eventually { await bench.session.state == .online })
        #expect(await eventually { await pane.names == ["a", "b"] })
        #expect(await pane.status?.failure == nil)
    }

    @Test func nothingFromBeforeTheBreakIsTrusted() async throws {
        let (bench, pane) = try await offlineBench()
        await pane.close()
        try await bench.system.seed("docs/x")
        await bench.system.setOnline(true)
        #expect(await bench.session.cachedListing(of: bench.root) != nil)
        #expect(await bench.session.reconnect() == .online)
        #expect(await bench.session.cachedListing(of: bench.root) == nil)
    }

    @Test func nobodyWatchingMeansNoAttempts() async throws {
        let (bench, pane) = try await offlineBench()
        #expect(await eventually { bench.time.sleeping == [.seconds(2)] })
        await pane.close()
        #expect(await eventually { bench.time.sleeping.isEmpty })
        // Someone looks again: the attempts start over
        let second = await Pane(bench.session, bench.root)
        #expect(await eventually { bench.time.sleeping == [.seconds(2)] })
        #expect(await second.names == ["a"])
    }

    @Test func aRefusedPasswordIsNotSentAgain() async throws {
        let (bench, pane) = try await offlineBench(.authenticationFailed)
        #expect(bench.time.sleeping.isEmpty)
        #expect(await bench.count(.stat) == 0)
        // The user signed in
        #expect(await bench.session.reconnect() == .online)
        await bench.pass(.seconds(1))
        #expect(await eventually { await pane.status?.failure == nil })
    }

    @Test func aPasswordRefusedWhileReconnectingEndsTheAttempts() async throws {
        let (bench, _) = try await offlineBench()
        await bench.system.setOnline(true)
        await bench.system.inject(.init(.stat, .authenticationRequired))
        await bench.pass(.seconds(2))
        #expect(await eventually { await bench.session.state == .offline(.authenticationRequired) })
        #expect(await eventually { bench.time.sleeping.isEmpty })
        #expect(await bench.count(.stat) == 1)
    }

    @Test func anyAnswerProvesTheServerIsBack() async throws {
        let (bench, pane) = try await offlineBench()
        await bench.system.setOnline(true)
        try await bench.save("x", to: "b")
        #expect(await bench.session.state == .online)
        await bench.pass(.seconds(1))
        #expect(await eventually { await pane.names == ["a", "b"] })
    }

    @Test func theStateIsPublished() async throws {
        let bench = Bench { $0.maxRepeats = 0 }
        var states = await bench.session.states().makeAsyncIterator()
        #expect(await states.next() == .idle)
        _ = try await bench.session.stat(bench.root)
        #expect(await states.next() == .online)
        await bench.system.setOnline(false)
        await expect(.offline) { _ = try await bench.session.stat(bench.root) }
        #expect(await states.next() == .offline(.offline))
        await bench.system.hold(.stat)
        async let state = bench.session.reconnect()
        #expect(await states.next() == .reconnecting)
        await bench.system.setOnline(true)
        await bench.system.release(.stat)
        #expect(await state == .online)
        #expect(await states.next() == .online)
        await bench.session.disconnect()
        #expect(await states.next() == .idle)
    }

    @Test func aDisconnectedFolderRestsUntilTheUserComesBack() async throws {
        let bench = Bench()
        let pane = await Pane(bench.session, bench.root)
        #expect(await eventually { await pane.names == [] })
        await bench.session.disconnect()
        await bench.pass(.seconds(30))
        #expect(bench.time.sleeping.isEmpty)
        #expect(await bench.count(.list) == 1)
        try await bench.system.seed("a")
        #expect(await bench.session.reconnect() == .online)
        #expect(await eventually { await pane.names == ["a"] })
    }

    /// The very first contact fails, and nothing was ever cached
    @Test func aFolderThatNeverLoadedLoadsOnceTheServerIsThere() async throws {
        let bench = Bench { $0.maxRepeats = 0 }
        try await bench.system.seed("a")
        await bench.system.setOnline(false)
        let pane = await Pane(bench.session, bench.root)
        #expect(await eventually { await pane.status?.failure == .offline })
        await bench.system.setOnline(true)
        await bench.pass(.seconds(2))
        #expect(await eventually { await pane.names == ["a"] })
    }

    @Test func aServerThatNeverAnsweredIsNotWaitedForAgainAndAgain() async throws {
        let bench = Bench()
        await bench.system.inject(.init(.stat, .timedOut, times: 5))
        await expect(.timedOut) { _ = try await bench.session.stat(bench.root) }
        #expect(await bench.count(.stat) == 1)
    }

    @Test func theDetailOfAFailureReachesThePane() async throws {
        let bench = Bench { $0.maxRepeats = 0 }
        let pane = await Pane(RemoteSession(Refusing(), root: bench.root), bench.root)
        #expect(await eventually { await pane.status?.detail == "said the server" })
    }

    @Test func panesThatReconnectTogetherShareOneAttempt() async throws {
        let (bench, _) = try await offlineBench()
        let before = await bench.count(.stat)
        await bench.system.setOnline(true)
        await bench.system.hold(.stat)
        async let one = bench.session.reconnect()
        await bench.system.waitUntilHeld(.stat)
        async let two = bench.session.reconnect()
        async let three = bench.session.reconnect()
        await bench.system.release(.stat)
        #expect(await [one, two, three] == [.online, .online, .online])
        #expect(await bench.count(.stat) - before <= 3)
    }

    @Test func aClosedSessionNeverAsksTheServerAgain() async throws {
        let bench = Bench()
        try await bench.system.seed("a")
        let pane = await Pane(bench.session, bench.root)
        #expect(await eventually { await pane.names == ["a"] })
        await bench.system.hold(.stat)
        let pending = Task { try await bench.session.stat(bench.root) }
        await bench.system.waitUntilHeld(.stat)
        await bench.session.close()
        #expect(bench.time.sleeping.isEmpty)
        #expect(await pane.names == ["a"], "what is on screen stays")
        await bench.system.setOnline(false)
        await bench.system.release(.stat)
        _ = try? await pending.value
        let asked = await bench.system.log.count
        #expect(await bench.session.reconnect() == .idle)
        await expect(.offline) { _ = try await bench.session.list(bench.root, after: nil) }
        await expect(.offline) { _ = try await bench.session.createFolder(bench.system.location("x")) }
        for await _ in await bench.session.updates(of: bench.root) { Issue.record("closed") }
        var states: [SessionState] = []
        for await state in await bench.session.states() { states.append(state) }
        #expect(states == [.idle])
        #expect(await bench.system.log.count == asked)
        #expect(await eventually { bench.time.sleeping.isEmpty })
    }

    /// Nobody polls such a server, so a pane that opens the folder again must not be left with an old list
    @Test func anotherPaneOnAManualFolderGetsANewList() async throws {
        let bench = Bench(.ftp)
        let first = await Pane(bench.session, bench.root)
        #expect(await eventually { await first.names == [] })
        try await bench.system.seed("a")
        bench.time.advance(by: .seconds(60))
        let second = await Pane(bench.session, bench.root)
        #expect(await eventually { await second.names == ["a"] })
        #expect(await eventually { await first.names == ["a"] })
    }
}

/// Refuses everything in its own words
private struct Refusing: FileSystemProvider {
    private let error = FileSystemError(.untrustedServer, detail: "said the server")
    func capabilities(at location: FileLocation) async throws -> ProviderCapabilities { throw error }
    func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage { throw error }
    func stat(_ location: FileLocation) async throws -> FileEntry { throw error }
    func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader { throw error }
    func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter { throw error }
    func createFolder(_ folder: FileLocation) async throws -> FileEntry { throw error }
    func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws { throw error }
}
