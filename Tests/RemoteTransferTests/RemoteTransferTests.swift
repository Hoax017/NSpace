import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
import RemoteTransfer

// V3a: planning, one file at a time, and moves. "Lost" means an answer that never came.

@Suite struct EveryPairTests {
    @Test(arguments: profiles.map(\.name), profiles.map(\.name))
    func aFolderArrivesWholeAndAMoveLeavesNothingBehind(_ from: String, _ to: String) async throws {
        for mode in [RemoteTransferRequest.Mode.copy, .move] {
            let rig = Rig(profiles.first { $0.name == from }!.profile, profiles.first { $0.name == to }!.profile)
            try await rig.from.seed("trip/notes.txt", "a longer text than one chunk")
            try await rig.from.seed("trip/photos/1.jpg", "one")
            try await rig.from.seed("trip/photos/empty", "")
            try await rig.from.seedFolder("trip/later")
            try await rig.from.seed("other", "stays")
            try await rig.to.seedFolder("in")
            let before = await rig.from.tree()

            let receipt = try await rig.run(mode, "trip", into: "in")

            #expect(receipt.failures.isEmpty)
            #expect(await rig.to.tree() == ["in/", "in/trip/", "in/trip/later/", "in/trip/notes.txt", "in/trip/photos/",
                                            "in/trip/photos/1.jpg", "in/trip/photos/empty"])
            #expect(await rig.to.text("in/trip/notes.txt") == "a longer text than one chunk")
            #expect(await rig.to.text("in/trip/photos/1.jpg") == "one")
            #expect(await rig.from.tree() == (mode == .copy ? before : ["other"]))
            #expect(await rig.to.unfinishedUploads == 0)
            #expect(receipt.items.map(\.outcome) == [.complete])
            #expect(receipt.items.map(\.original) == [mode == .copy ? .kept : .removed])
            #expect(receipt.filesDone == 3)
            #expect(receipt.bytesDone == 31)
        }
    }

    @Test func aFileGoesToThisMacAndBack() async throws {
        let rig = MacRig(.sftp)
        try await rig.server.seed("a.txt", "from far away")
        try await rig.disk.seedFolder("Downloads")
        let down = try await rig.run(.move, [rig.server.location("a.txt")], into: FakeMac.location("/Downloads"))
        #expect(down.failures.isEmpty)
        #expect(await rig.disk.text("Downloads/a.txt") == "from far away")
        #expect(await rig.server.tree() == [])
        let up = try await rig.run(.copy, [FakeMac.location("/Downloads")], into: rig.server.root)
        #expect(up.failures.isEmpty)
        #expect(await rig.server.text("Downloads/a.txt") == "from far away")
    }
}

@Suite struct ReportTests {
    @Test func totalsComeFirstAndProgressEndsAtThem() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "12345")
        try await rig.from.seed("f/b", "678")
        _ = try await rig.run(.copy, "f")
        guard case .scanTotals(2, 8) = rig.observer.events.first else { Issue.record("no totals"); return }
        guard case .progress(2, 8, _) = rig.observer.events.last else { Issue.record("no end"); return }
    }

    @Test func datesAreKeptOrTheLossIsTold() async throws {
        let kept = Rig(.sftp, .full), lost = Rig(.sftp, .webDAV)
        for rig in [kept, lost] { try await rig.from.seed("a") }
        let date = try await kept.from.stat(kept.from.location("a")).modified
        #expect(try await kept.run(.copy, "a").datesNotKept == false)
        #expect(try await kept.to.stat(kept.to.location("a")).modified == date)
        #expect(try await lost.run(.copy, "a").datesNotKept)
    }

    /// Undo removes only what still has the version the copy left
    @Test func theReceiptNamesWhatWasMadeWithItsVersion() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "x")
        let receipt = try await rig.run(.copy, "f")
        #expect(receipt.created.map(\.location) == [rig.to.location("f"), rig.to.location("f/a")])
        #expect(receipt.created.last?.version == (try await rig.to.stat(rig.to.location("f/a"))).version)
        #expect(receipt.moved.isEmpty)
    }

    /// The source of a move is gone, so undo must know that these are the only copies
    @Test func theReceiptOfAMoveNamesTheOnlyCopies() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "x")
        let receipt = try await rig.run(.move, "f")
        #expect(receipt.moved.map(\.from) == [rig.from.location("f/a")])
        #expect(receipt.moved.map(\.to.location) == [rig.to.location("f/a")])
    }

    @Test func atMostTwoChunksAreInMemory() async throws {
        let rig = Rig()
        try await rig.from.seed("big", String(repeating: "x", count: 100))
        await rig.to.hold(.write)
        async let receipt = rig.run(.copy, "big")
        await rig.to.waitUntilHeld(.write)
        await rig.from.setLatency(.zero)
        // The first chunk waits in `write`, and one more may be read ahead
        for _ in 0..<50 { await Task.yield() }
        #expect(await rig.from.log.count { $0 == .read } <= 2)
        await rig.to.release(.write)
        #expect(try await receipt.failures.isEmpty)
        #expect(await rig.to.contents("big")?.count == 100)
    }
}

@Suite struct PlanTests {
    @Test func senselessRequestsAreRefusedBeforeAnyChange() async throws {
        let rig = Rig()
        try await rig.from.seed("a/b/c", "x")
        await #expect(throws: RemoteTransferError.self) { try await rig.run(.copy) }
        await #expect(throws: RemoteTransferError.self) { try await rig.run(.copy, "/") }
        await #expect(throws: RemoteTransferError.self) {
            try await rig.run(.move, [rig.from.location("a")], into: rig.from.location("a/b"))
        }
        try await rig.to.seed("file", "x")
        await #expect(throws: RemoteTransferError.self) { try await rig.run(.copy, "a", into: "file") }
        let mac = MacRig()
        await #expect(throws: RemoteTransferError.self) {
            try await mac.run(.copy, [FakeMac.location("/a")], into: FakeMac.location("/b"))
        }
        #expect(await rig.from.tree() == ["a/", "a/b/", "a/b/c"])
        #expect(await rig.to.tree() == ["file"])
    }

    @Test func anItemInsideAnotherChosenItemGoesOnce() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "x")
        let receipt = try await rig.run(.move, "f", "f/a", "f")
        #expect(receipt.items.count == 1)
        #expect(await rig.to.tree() == ["f/", "f/a"])
        #expect(await rig.from.tree() == [])
    }

    @Test func aMissingItemDoesNotStopTheOthers() async throws {
        let rig = Rig()
        try await rig.from.seed("b", "x")
        let receipt = try await rig.run(.copy, "a", "b")
        #expect(receipt.codes == [.notFound])
        #expect(receipt.items.map(\.outcome) == [.notTransferred, .complete])
    }

    @Test func aServerThatCannotBeReadStopsEverythingBeforeItStarts() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "x")
        await rig.from.inject(.init(.list, .interrupted))
        await #expect(throws: FileSystemError.self) { try await rig.run(.move, "f") }
        #expect(await rig.to.tree() == [])
        #expect(await rig.from.tree() == ["f/", "f/a"])
    }

    @Test func aFolderThatCannotBeListedIsToldAndKeepsTheOriginal() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "x")
        try await rig.from.seed("f/secret/b", "y")
        await rig.from.inject(.init(.list, .permissionDenied, skipping: 1))
        let receipt = try await rig.run(.move, "f")
        #expect(receipt.codes == [.permissionDenied])
        #expect(receipt.failures.first?.folder == rig.to.location("f"))
        #expect(receipt.items.map(\.outcome) == [.incomplete])
        #expect(await rig.from.tree() == ["f/", "f/a", "f/secret/", "f/secret/b"])
        #expect(await rig.to.tree() == ["f/", "f/a"])
    }

    @Test func nestingAndItemsHaveLimits() async throws {
        let deep = Rig(limits: .init(chunkSize: 4, maxDepth: 2))
        try await deep.from.seed("1/2/3/4", "x")
        let receipt = try await deep.run(.move, "1")
        #expect(receipt.has { if case .nestedTooDeep = $0 { true } else { false } })
        #expect(await deep.from.text("1/2/3/4") == "x")
        let many = Rig(limits: .init(chunkSize: 4, maxItems: 5))
        for name in 0..<6 { try await many.from.seed("f/\(name)", "x") }
        await #expect(throws: RemoteTransferError.self) { try await many.run(.copy, "f") }
        #expect(await many.to.tree() == [])
    }

    /// S3 has no folders: the one that is shown can be gone with its last file
    @Test func aFolderThatVanishedOnAServerWithoutFoldersIsMadeAnew() async throws {
        let rig = Rig(.sftp, .s3)
        try await rig.from.seed("a", "x")
        #expect(try await rig.run(.copy, "a", into: "gone").failures.isEmpty)
        #expect(await rig.to.text("gone/a") == "x")
        let real = Rig(.sftp, .webDAV)
        try await real.from.seed("a", "x")
        await #expect(throws: FileSystemError.self) { try await real.run(.copy, "a", into: "gone") }
    }

    @Test func aFileAboveTheLimitIsRefusedBeforeSending() async throws {
        var small = InMemoryFileSystem.Profile.full
        small.capabilities.maxFileSize = 3
        let rig = Rig(.full, small)
        try await rig.from.seed("f/big", "1234")
        try await rig.from.seed("f/ok", "123")
        let receipt = try await rig.run(.move, "f")
        #expect(receipt.codes == [.fileTooLarge])
        #expect(await rig.to.tree() == ["f/", "f/ok"])
        #expect(await rig.from.tree() == ["f/", "f/big", "f/ok"])
        #expect(await rig.to.log.count { $0 == .openWrite } == 1)
    }
}

@Suite struct ConflictTests {
    private func rig(_ to: InMemoryFileSystem.Profile = .full) async throws -> Rig {
        let rig = Rig(.full, to)
        try await rig.from.seed("a.txt", "new text")
        try await rig.to.seed("a.txt", "old")
        return rig
    }

    @Test func withoutAnAnswerNothingIsTouched() async throws {
        let rig = try await rig()
        let receipt = try await rig.run(.move, "a.txt") { _ in [:] }
        #expect(receipt.items.map(\.outcome) == [.skipped])
        #expect(await rig.to.text("a.txt") == "old")
        #expect(await rig.from.text("a.txt") == "new text")
        let question = try #require(rig.observer.questions.first?.first)
        guard case .nameTaken(let existing) = question.reason else { Issue.record("wrong reason"); return }
        #expect(existing.size == 3)
        #expect(question.source.size == 8)
        #expect(question.canReplace && !question.canMerge)
    }

    @Test func cancellingTheQuestionChangesNothing() async throws {
        let rig = try await rig()
        await #expect(throws: CancellationError.self) { try await rig.run(.move, "a.txt") { _ in nil } }
        #expect(await rig.to.tree() == ["a.txt"])
        #expect(await rig.from.tree() == ["a.txt"])
    }

    @Test(arguments: profiles.map(\.name)) func replaceKeepBothAndRename(_ to: String) async throws {
        let profile = profiles.first { $0.name == to }!.profile
        let replace = try await rig(profile)
        #expect(try await replace.run(.move, "a.txt", decide: always(.replace)).replaced.count == 1)
        #expect(await replace.to.tree() == ["a.txt"])
        #expect(await replace.to.text("a.txt") == "new text")
        #expect(await replace.from.tree() == [])

        let both = try await rig(profile)
        try await both.to.seed("a 2.txt", "taken")
        #expect(try await both.run(.copy, "a.txt", decide: always(.keepBoth)).failures.isEmpty)
        #expect(await both.to.text("a 3.txt") == "new text")
        #expect(await both.to.text("a.txt") == "old")

        let rename = try await rig(profile)
        #expect(try await rename.run(.copy, "a.txt", decide: always(.rename("b.txt"))).failures.isEmpty)
        #expect(await rename.to.tree() == ["a.txt", "b.txt"])
        for name in ["../b", "", "..", "a/b"] {
            let receipt = try await rename.run(.copy, "a.txt", decide: always(.rename(name)))
            #expect(receipt.has { if case .nameRefused = $0 { true } else { false } }, "\(name)")
        }
        #expect(await rename.to.tree() == ["a.txt", "b.txt"])
    }

    /// The user agreed to lose the file that was shown, not a later one
    @Test func aTargetThatChangedSinceTheQuestionIsNotReplaced() async throws {
        for profile in [InMemoryFileSystem.Profile.full, .ftp] {
            let rig = try await rig(profile)
            let to = rig.to
            let receipt = try await rig.run(.move, "a.txt") { questions in
                _ = try? await to.seed("a.txt", "someone else's work")
                return await always(.replace)(questions)
            }
            #expect(receipt.codes == [.changed])
            #expect(await rig.to.text("a.txt") == "someone else's work")
            #expect(await rig.from.text("a.txt") == "new text")
        }
    }

    /// The provider has nothing to compare, so the whole entry is
    @Test func aTargetWithoutAVersionIsLookedAtAgain() async throws {
        for changes in [false, true] {
            let rig = MacRig(quirks: .init(hidesVersions: true))
            try await rig.server.seed("a", "new text")
            try await rig.disk.seed("a", "old")
            let disk = rig.disk
            let receipt = try await rig.run(.move, [rig.server.location("a")], into: FakeMac.location("/")) { questions in
                if changes { _ = try? await disk.seed("a", "someone else's work") }
                return await always(.replace)(questions)
            }
            #expect(receipt.codes == (changes ? [.changed] : []))
            #expect(await rig.disk.text("a") == (changes ? "someone else's work" : "new text"))
        }
    }

    @Test func aTargetThatChangedDuringTheUploadIsNotReplaced() async throws {
        let rig = try await rig()
        await rig.to.hold(.commit)
        async let receipt = rig.run(.move, "a.txt", decide: always(.replace))
        await rig.to.waitUntilHeld(.commit)
        try await rig.to.seed("a.txt", "someone else's work")
        await rig.to.release(.commit)
        #expect(try await receipt.codes == [.changed])
        #expect(await rig.to.text("a.txt") == "someone else's work")
        #expect(await rig.from.text("a.txt") == "new text")
        #expect(await rig.to.unfinishedUploads == 0)
    }

    @Test func aNameTakenDuringTheUploadIsNeverOverwritten() async throws {
        let rig = Rig()
        try await rig.from.seed("a", "mine")
        await rig.to.hold(.commit)
        async let receipt = rig.run(.move, "a")
        await rig.to.waitUntilHeld(.commit)
        try await rig.to.seed("a", "theirs")
        await rig.to.release(.commit)
        #expect(try await receipt.codes == [.alreadyExists])
        #expect(await rig.to.text("a") == "theirs")
        #expect(await rig.from.text("a") == "mine")
    }

    /// Keep Both promised a free name, so it takes the next one
    @Test func keepBothGoesOnWhenItsNameIsTakenMeanwhile() async throws {
        let rig = try await rig()
        await rig.to.hold(.commit)
        async let receipt = rig.run(.copy, "a.txt", decide: always(.keepBoth))
        await rig.to.waitUntilHeld(.commit)
        try await rig.to.seed("a 2.txt", "theirs")
        await rig.to.release(.commit)
        #expect(try await receipt.failures.isEmpty)
        #expect(await rig.to.text("a 2.txt") == "theirs")
        #expect(await rig.to.text("a 3.txt") == "new text")
    }

    @Test func aFolderIsNeverReplaced() async throws {
        let rig = Rig()
        try await rig.from.seed("x/new", "n")
        try await rig.to.seed("x/old", "o")
        try await rig.from.seed("y", "file")
        try await rig.to.seed("y/kept", "k")
        let receipt = try await rig.run(.move, "x", "y", decide: always(.replace))
        #expect(receipt.failures.count == 2)
        #expect(await rig.to.tree() == ["x/", "x/old", "y/", "y/kept"])
        #expect(await rig.from.tree() == ["x/", "x/new", "y"])
        let merge = try await rig.run(.copy, "y", decide: always(.mergeFolders))
        #expect(merge.has { if case .cannotReplace = $0 { true } else { false } })
    }

    @Test func mergeAddsReplacesFilesAndKeepsTheRest() async throws {
        let rig = Rig()
        try await rig.from.seed("f/both", "from the source")
        try await rig.from.seed("f/new/deep", "n")
        try await rig.from.seed("f/mixed", "a file")
        try await rig.to.seed("f/both", "old")
        try await rig.to.seed("f/only here", "o")
        try await rig.to.seed("f/mixed/inside", "i")
        let receipt = try await rig.run(.move, "f", decide: always(.mergeFolders))
        #expect(receipt.failures.isEmpty)
        #expect(await rig.to.tree() == ["f/", "f/both", "f/mixed 2", "f/mixed/", "f/mixed/inside", "f/new/", "f/new/deep", "f/only here"])
        #expect(await rig.to.text("f/both") == "from the source")
        #expect(await rig.from.tree() == [])
        #expect(!receipt.created.contains { $0.location == rig.to.location("f") }, "undo must not remove a folder that was there")
    }

    /// Nobody was asked about "report", and here it may be another file
    @Test func mergeDoesNotReplaceANameThatOnlyLooksAlike() async throws {
        for (profile, expected) in [(InMemoryFileSystem.Profile.sftp, ["f/", "f/Report 2", "f/report"]),
                                    (.smb, ["f/", "f/report"]), (.s3, ["f/", "f/Report", "f/report"])] {
            let rig = Rig(.full, profile)
            try await rig.from.seed("f/Report", "from the source")
            try await rig.to.seed("f/report", "old")
            #expect(try await rig.run(.move, "f", decide: always(.mergeFolders)).failures.isEmpty)
            #expect(await rig.to.tree() == expected)
        }
    }

    @Test func namesThatRepeatOnDriveAllArrive() async throws {
        let rig = Rig(.googleDrive, .sftp)
        try await rig.from.seed("f/a.txt", "first")
        try await rig.from.seedDuplicate("f/a.txt", "second")
        let receipt = try await rig.run(.move, "f")
        #expect(receipt.failures.isEmpty)
        #expect(await rig.to.text("f/a.txt") == "first")
        #expect(await rig.to.text("f/a 2.txt") == "second")
        #expect(await rig.from.tree() == [])
    }

    @Test func oneOfSeveralEqualNamesIsNotReplacedAtRandom() async throws {
        let rig = Rig(.full, .googleDrive)
        try await rig.from.seed("a", "new text")
        try await rig.to.seed("a", "1")
        try await rig.to.seedDuplicate("a", "2")
        let receipt = try await rig.run(.move, "a", decide: always(.replace))
        #expect(receipt.codes == [.ambiguousName])
        #expect(await rig.from.text("a") == "new text")
        #expect(await rig.to.tree() == ["a", "a"])
    }

    @Test func twoChosenItemsOfOneNameBothArrive() async throws {
        let rig = Rig()
        try await rig.from.seed("1/a", "one")
        try await rig.from.seed("2/a", "two")
        try await rig.to.seed("b", "x")
        #expect(try await rig.run(.move, "1/a", "2/a").failures.isEmpty)
        #expect(await rig.to.text("a") == "one")
        #expect(await rig.to.text("a 2") == "two")
        try await rig.from.seed("1/b", "first b")
        try await rig.from.seed("2/b", "second b")
        #expect(try await rig.run(.move, "1/b", "2/b", decide: always(.replace)).failures.isEmpty)
        #expect(await rig.to.text("b") == "first b")
        #expect(await rig.to.text("b 2") == "second b")
    }

    /// The same file through two connections: replacing it and then deleting "the source" would lose the only copy
    @Test func movingAFileOntoItselfThroughAnotherRouteKeepsIt() async throws {
        for profile in [InMemoryFileSystem.Profile.sftp, .full] {
            let server = InMemoryFileSystem(profile)
            try await server.seed("a.txt", "the only copy")
            try await server.seed("f/b", "also the only copy")
            let rig = MacRig(server: server, disk: server)
            for (name, answer) in [("a.txt", ConflictDecision.replace), ("f", .mergeFolders)] {
                _ = try await rig.run(.move, [server.location(name)], into: FakeMac.location("/"), decide: always(answer))
            }
            var texts: [String] = []
            for path in await server.tree() { if let text = await server.text(path) { texts.append(text) } }
            #expect(texts.sorted() == ["also the only copy", "the only copy"])
        }
    }
}

@Suite struct MoveSafetyTests {
    /// Every kind of source: the original changes while its copy is being finished
    @Test(arguments: profiles.map(\.name)) func aSourceThatChangedMeanwhileIsKept(_ from: String) async throws {
        let rig = Rig(profiles.first { $0.name == from }!.profile, .full)
        try await rig.from.seed("a", "first version")
        await rig.to.hold(.commit)
        async let running = rig.run(.move, "a")
        await rig.to.waitUntilHeld(.commit)
        try await rig.from.seed("a", "second version, longer")
        await rig.to.release(.commit)
        let receipt = try await running
        #expect(receipt.keptOriginal)
        #expect(receipt.items.map(\.original) == [.kept])
        #expect(receipt.moved.isEmpty)
        #expect(await rig.from.text("a") == "second version, longer")
        #expect(await rig.to.text("a") == "first version")
    }

    @Test func aFileThatArrivedMeanwhileKeepsItsFolder() async throws {
        let rig = Rig(.webDAV, .full)   // A server that empties folders by itself
        try await rig.from.seed("f/a", "x")
        await rig.to.hold(.commit)
        async let running = rig.run(.move, "f")
        await rig.to.waitUntilHeld(.commit)
        try await rig.from.seed("f/late", "not copied")
        await rig.to.release(.commit)
        let receipt = try await running
        #expect(receipt.codes == [.folderNotEmpty])
        #expect(receipt.items.map(\.original) == [.partlyRemoved])
        #expect(await rig.from.tree() == ["f/", "f/late"])
        #expect(await rig.to.tree() == ["f/", "f/a"])
    }

    @Test func oneFileThatFailsKeepsTheWholeOriginal() async throws {
        let rig = Rig()
        for name in ["a", "b", "c"] { try await rig.from.seed("f/\(name)", "text \(name)") }
        await rig.to.inject(.init(.commit, .serverFailure, skipping: 1))
        let receipt = try await rig.run(.move, "f")
        #expect(receipt.codes == [.serverFailure])
        #expect(receipt.items.map(\.outcome) == [.incomplete])
        #expect(await rig.from.tree() == ["f/", "f/a", "f/b", "f/c"])
        #expect(await rig.from.log.contains(.delete) == false)
        #expect(await rig.to.unfinishedUploads == 0)
    }

    /// No version and no date: nothing can show that the original is unchanged
    @Test func anOriginalThatCannotBeCheckedIsKept() async throws {
        for (quirks, isKept) in [(FakeMac.Quirks(hidesVersions: true, hidesDates: true), true), (.init(hidesVersions: true), false)] {
            let rig = MacRig(quirks: quirks)
            try await rig.disk.seed("a", "x")
            let receipt = try await rig.run(.move, [FakeMac.location("/a")], into: rig.server.root)
            #expect(receipt.keptOriginal == isKept)
            #expect(await rig.disk.tree() == (isKept ? ["a"] : []))
            #expect(await rig.server.text("a") == "x")
        }
    }

    @Test func aLostAnswerToTheDeleteIsLookedAtNotRepeated() async throws {
        let rig = Rig()
        try await rig.from.seed("a", "x")
        await rig.from.inject(.init(.delete, .timedOut, moment: .after))
        let receipt = try await rig.run(.move, "a")
        #expect(receipt.failures.isEmpty)
        #expect(receipt.items.map(\.original) == [.removed])
        #expect(await rig.from.log.count { $0 == .delete } == 1)
    }
}

@Suite struct LostAnswerTests {
    @Test(arguments: profiles.map(\.name)) func aCommitThatWasMadeIsRecognized(_ to: String) async throws {
        let rig = Rig(.full, profiles.first { $0.name == to }!.profile)
        try await rig.from.seed("a", "the content")
        await rig.to.inject(.init(.commit, .timedOut, moment: .after))
        let receipt = try await rig.run(.move, "a")
        #expect(receipt.failures.isEmpty)
        #expect(await rig.to.tree() == ["a"])
        #expect(await rig.from.tree() == [])
        #expect(await rig.to.log.count { $0 == .commit } == 1)
    }

    @Test func aCommitThatWasNotMadeKeepsTheOriginal() async throws {
        let rig = MacRig(quirks: .init(losesCommits: true))
        try await rig.server.seed("a", "the content")
        let receipt = try await rig.run(.move, [rig.server.location("a")], into: FakeMac.location("/"))
        #expect(receipt.codes == [.timedOut])
        #expect(await rig.disk.tree() == [])
        #expect(await rig.disk.unfinishedUploads == 0)
        #expect(await rig.server.text("a") == "the content")
    }

    /// Same name and same size, but not what was sent: the original must not go
    @Test func aFileOfSomeoneElseIsNotTakenForTheCopy() async throws {
        let rig = MacRig(quirks: .init(losesCommits: true))
        try await rig.server.seed("a", "mine")
        await rig.disk.hold(.abort)
        async let running = rig.run(.move, [rig.server.location("a")], into: FakeMac.location("/"))
        await rig.disk.waitUntilHeld(.abort)
        try await rig.disk.seed("a", "your")
        await rig.disk.release(.abort)
        #expect(try await running.isUnconfirmed)
        #expect(await rig.server.text("a") == "mine")
        #expect(await rig.disk.text("a") == "your")
    }

    @Test func aReplaceThatWasNotMadeLeavesTheOldFile() async throws {
        let rig = MacRig(quirks: .init(losesCommits: true))
        try await rig.server.seed("x", "x")
        try await rig.server.seed("a", "new text")
        try await rig.disk.seed("a", "old")
        let receipt = try await rig.run(.move, [rig.server.location("a")], into: FakeMac.location("/"), decide: always(.replace))
        #expect(receipt.codes == [.timedOut])
        #expect(receipt.replaced.isEmpty)
        #expect(await rig.disk.text("a") == "old")
        #expect(await rig.server.text("a") == "new text")
    }

    @Test func aCommitThatCannotBeCheckedKeepsTheOriginal() async throws {
        let rig = Rig()
        try await rig.from.seed("a", "the content")
        await rig.to.inject(.init(.commit, .interrupted, moment: .after))
        await rig.to.inject(.init(.stat, .offline, skipping: 1, times: 100))   // The first one is of the folder
        let receipt = try await rig.run(.move, "a")
        #expect(receipt.isUnconfirmed)
        #expect(receipt.items.map(\.outcome) == [.notTransferred])
        #expect(await rig.from.text("a") == "the content")
    }

    @Test func aFolderThatWasMadeIsRecognized() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "x")
        await rig.to.inject(.init(.createFolder, .timedOut, moment: .after))
        #expect(try await rig.run(.move, "f").failures.isEmpty)
        #expect(await rig.to.tree() == ["f/", "f/a"])
    }
}

@Suite struct InterruptionTests {
    enum Side: CaseIterable { case source, target }

    @Test(arguments: [InMemoryFileSystem.Operation.openWrite, .write, .commit])
    func cancellingLeavesNoPartialFileAndNoUpload(_ moment: InMemoryFileSystem.Operation) async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "a text of several chunks")
        await rig.to.hold(moment)
        let running = Task { try await rig.run(.move, "f") }
        await rig.to.waitUntilHeld(moment)
        running.cancel()
        let receipt = try await running.value
        #expect(receipt.wasCancelled)
        #expect(receipt.items.map(\.original) == [.kept])
        #expect(receipt.created.map(\.location) == [rig.to.location("f")], "what was made is still told")
        #expect(await rig.to.tree() == ["f/"])
        #expect(await rig.to.unfinishedUploads == 0)
        #expect(await rig.from.text("f/a") == "a text of several chunks")
    }

    @Test func cancellingARead() async throws {
        let rig = Rig()
        try await rig.from.seed("a", "a text of several chunks")
        await rig.from.hold(.read)
        let running = Task { try await rig.run(.move, "a") }
        await rig.from.waitUntilHeld(.read)
        running.cancel()
        let receipt = try await running.value
        #expect(receipt.wasCancelled && receipt.failures.isEmpty)
        #expect(await rig.to.tree() == [])
        #expect(await rig.to.unfinishedUploads == 0)
        #expect(await rig.from.tree() == ["a"])
    }

    @Test func cancellingWhilePlanningChangesNothing() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "x")
        await rig.from.hold(.list)
        let running = Task { try await rig.run(.move, "f") }
        await rig.from.waitUntilHeld(.list)
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(await rig.to.tree() == [])
    }

    @Test func cancellingWhileOriginalsGoLosesNothing() async throws {
        let rig = Rig(.ftp, .full)
        for name in ["a", "b", "c"] { try await rig.from.seed("f/\(name)", "text \(name)") }
        await rig.from.hold(.delete)
        let running = Task { try await rig.run(.move, "f") }
        await rig.from.waitUntilHeld(.delete)
        running.cancel()
        let receipt = try await running.value
        #expect(receipt.wasCancelled)
        for name in ["a", "b", "c"] { #expect(await rig.to.text("f/\(name)") == "text \(name)") }
        #expect(await rig.from.tree().contains("f/a"))
    }

    /// Someone who pauses and then cancels must get out
    @Test func cancellingWhilePaused() async throws {
        let from = InMemoryFileSystem(), to = InMemoryFileSystem()
        try await from.seed("a", "x")
        let (paused, signal) = AsyncStream.makeStream(of: Void.self)
        let node = RemoteTransferNode(files: Resolver(systems: [from, to], connections: [from.connection, to.connection])) { _ in
            signal.yield()
            try await Task.sleep(for: .seconds(3600))
        }
        let request = RemoteTransferRequest(mode: .move, sources: [from.location("a")], destination: to.root)
        let running = Task { try await node.execute(request, context: RemoteTransferContext(report: { _ in }, decide: { _ in [:] })) }
        for await _ in paused { break }
        running.cancel()
        #expect(try await running.value.wasCancelled)
        #expect(await from.tree() == ["a"])
        #expect(await to.tree() == [])
    }

    @Test(arguments: Side.allCases) func aDisconnectKeepsTheOriginalAndShowsNoPartialFile(_ side: Side) async throws {
        let rig = Rig()
        for name in ["a", "b", "c", "d"] { try await rig.from.seed("f/\(name)", "a text of several chunks") }
        await rig.to.hold(.write)
        async let running = rig.run(.move, "f")
        await rig.to.waitUntilHeld(.write)
        await (side == .source ? rig.from : rig.to).setOnline(false)
        await rig.to.release(.write)
        let receipt = try await running
        #expect(receipt.stoppedBy?.code == .offline)
        #expect(receipt.items.map(\.outcome) == [.incomplete])
        #expect(await rig.to.tree() == ["f/"])
        #expect(await rig.from.tree() == ["f/", "f/a", "f/b", "f/c", "f/d"])
        // On a dead connection the upload cannot be removed, only told
        #expect(await rig.to.unfinishedUploads == receipt.leftovers.count)
    }

    @Test func aServerThatKeepsFailingIsNotAskedForEveryFile() async throws {
        let rig = Rig(.ftp, .ftp)
        for name in 0..<30 { try await rig.from.seed("f/\(name)", "x") }
        await rig.to.inject(.init(.openWrite, .timedOut, times: 1000))
        let receipt = try await rig.run(.move, "f")
        #expect(receipt.stoppedBy?.code == .timedOut)
        #expect(await rig.to.log.count { $0 == .openWrite } < 6)
        #expect(await rig.from.tree().count == 31)
    }

    @Test func aFullServerStopsAndKeepsEveryOriginal() async throws {
        var full = InMemoryFileSystem.Profile.full
        full.capacity = 10
        let rig = Rig(.full, full)
        try await rig.from.seed("a", "12345678")
        try await rig.from.seed("b", "12345678")
        let receipt = try await rig.run(.move, "a", "b")
        #expect(receipt.stoppedBy?.code == .quotaExceeded)
        #expect(receipt.items.map(\.outcome) == [.complete, .notTransferred])
        #expect(await rig.to.tree() == ["a"])
        #expect(await rig.from.tree() == ["b"])
        #expect(await rig.to.unfinishedUploads == 0)
    }

    @Test func spaceThatRunsOutDuringAnUploadLeavesNoFile() async throws {
        let rig = Rig()
        try await rig.from.seed("a", "a text of several chunks")
        await rig.to.inject(.init(.write, .quotaExceeded, skipping: 2))
        let receipt = try await rig.run(.move, "a")
        #expect(receipt.codes == [.quotaExceeded])
        #expect(await rig.to.tree() == [])
        #expect(await rig.to.unfinishedUploads == 0)
        #expect(await rig.from.tree() == ["a"])
    }

    @Test func aReplaceThatFailsKeepsTheOldFile() async throws {
        let rig = Rig()
        try await rig.from.seed("a", "a text of several chunks")
        try await rig.to.seed("a", "old")
        await rig.to.inject(.init(.write, .interrupted, skipping: 1))
        let receipt = try await rig.run(.move, "a", decide: always(.replace))
        #expect(receipt.codes == [.interrupted])
        #expect(await rig.to.text("a") == "old")
        #expect(await rig.from.text("a") == "a text of several chunks")
    }

    @Test func anUploadThatCannotBeRemovedIsTold() async throws {
        let rig = Rig()
        try await rig.from.seed("a", "a text of several chunks")
        await rig.to.inject(.init(.write, .interrupted))
        await rig.to.inject(.init(.abort, .interrupted))
        let receipt = try await rig.run(.copy, "a")
        #expect(receipt.leftovers == [rig.to.location("a")])
        #expect(await rig.to.tree() == [])
    }

    /// A source that ends early without an error must not pass for the whole file
    @Test func aFileThatEndsTooSoonIsNotCommitted() async throws {
        let rig = MacRig(quirks: .init(readsEndAfter: 6))
        try await rig.disk.seed("a", "a text of several chunks")
        let receipt = try await rig.run(.move, [FakeMac.location("/a")], into: rig.server.root)
        #expect(receipt.codes == [.interrupted])
        #expect(await rig.server.tree() == [])
        #expect(await rig.server.log.contains(.commit) == false)
        #expect(await rig.disk.tree() == ["a"])
    }

    @Test func aServerThatStoredAnotherSizeIsNotBelieved() async throws {
        let rig = MacRig(quirks: .init(reportedSize: 3))
        try await rig.server.seed("a", "a text of several chunks")
        let receipt = try await rig.run(.move, [rig.server.location("a")], into: FakeMac.location("/"))
        #expect(receipt.has { if case .incompleteCopy = $0 { true } else { false } })
        #expect(await rig.disk.tree() == [])
        #expect(await rig.server.tree() == ["a"])
    }

    @Test func aSourceThatChangesWhileItIsReadIsNotMixed() async throws {
        let rig = Rig()
        try await rig.from.seed("a", "a text of several chunks")
        await rig.to.hold(.write)
        async let running = rig.run(.move, "a")
        await rig.to.waitUntilHeld(.write)
        try await rig.from.seed("a", "b text of several chunks")
        await rig.to.release(.write)
        #expect(try await running.codes == [.changed])
        #expect(await rig.to.tree() == [])
        #expect(await rig.from.text("a") == "b text of several chunks")
    }
}

@Suite struct HostileServerTests {
    @Test func itemsWithUnsafeNamesAreCountedAndKeepTheOriginal() async throws {
        let rig = Rig(.sftp, .full)
        try await rig.from.seed("f/a", "x")
        try await rig.from.seedRawName("../../etc/passwd", in: "f")
        try await rig.from.seedRawName("..", in: "f")
        let receipt = try await rig.run(.move, "f")
        #expect(receipt.has { if case .unsafeNames(2) = $0 { true } else { false } })
        #expect(receipt.items.map(\.outcome) == [.incomplete])
        #expect(await rig.to.tree() == ["f/", "f/a"])
        #expect(await rig.from.tree() == ["f/", "f/a"])
    }

    @Test func namesThatPretendToBePathsStayInsideTheFolder() async throws {
        let drive = InMemoryFileSystem(.googleDrive)
        let disk = InMemoryFileSystem(.full)
        try await drive.seedFolder("f")
        try await disk.seedFolder("Downloads")
        for name in ["../../evil", "..", "/etc/passwd", "a\0b"] { try await drive.seedRawName(name, in: "f") }
        let rig = MacRig(server: drive, disk: disk)
        let receipt = try await rig.run(.copy, [drive.location("f")], into: FakeMac.location("/Downloads"))
        #expect(receipt.failures.isEmpty)
        #expect(await disk.tree() == ["Downloads/", "Downloads/f/", "Downloads/f/.._.._evil", "Downloads/f/__",
                                      "Downloads/f/_etc_passwd", "Downloads/f/a_b"])
    }

    /// Two names that this Mac shows alike become one local name, and both files must survive
    @Test func deceptiveNamesAreCleanedOnThisMacAndNeverCollide() async throws {
        let rig = MacRig()
        try await rig.server.seed("f/fdp\u{202E}.exe", "1")
        try await rig.server.seed("f/fdp\u{202D}.exe", "2")
        try await rig.server.seed("f/" + String(repeating: "漢", count: 85) + "1.txt", "3")
        try await rig.server.seed("f/" + String(repeating: "漢", count: 85) + "2.txt", "4")
        let receipt = try await rig.run(.move, [rig.server.location("f")], into: FakeMac.location("/"))
        #expect(receipt.failures.isEmpty)
        let names = await rig.disk.tree()
        #expect(names.contains("f/fdp_.exe") && names.contains("f/fdp_ 2.exe"))
        #expect(names.count == 5)
        #expect(names.allSatisfy { $0.utf8.count <= 257 })
        #expect(await rig.server.tree() == [])
    }

    /// Servers mostly spell "é" as one character, and a file URL as two
    @Test func accentsAreOneNameOnThisMac() async throws {
        let rig = MacRig()
        try await rig.server.seed("caf\u{E9}", "from the server")
        try await rig.disk.seed("cafe\u{301}", "old")
        let down = try await rig.run(.copy, [rig.server.location("caf\u{E9}")], into: FakeMac.location("/"), decide: always(.replace))
        #expect(down.failures.isEmpty && down.replaced.count == 1)
        #expect(await rig.disk.tree().count == 1)
        try await rig.server.removeExternally("caf\u{E9}")
        _ = try await rig.run(.copy, [FakeMac.location("/cafe\u{301}")], into: rig.server.root)
        #expect(await rig.server.contents("caf\u{E9}") != nil)
    }

    @Test func sizesThatWouldOverflowDoNotCrash() async throws {
        let rig = MacRig(quirks: .init(listedSize: .max))
        try await rig.disk.seed("f/a", "x")
        try await rig.disk.seed("f/b", "y")
        #expect(try await rig.run(.copy, [FakeMac.location("/f")], into: rig.server.root).failures.isEmpty)
        #expect(await rig.server.tree() == ["f/", "f/a", "f/b"])
    }

    @Test func refusedNamesAreAskedBeforeAnythingIsSent() async throws {
        let rig = Rig(.sftp, .smb)
        try await rig.from.seed("f/con.txt", "1")
        try await rig.from.seed("f/a:b", "2")
        try await rig.from.seed("f/dir?/inside", "3")
        try await rig.from.seed("f/fine", "4")
        let from = rig.from, to = rig.to
        let receipt = try await rig.run(.move, "f") { questions in
            #expect(questions.count == 3)
            #expect(await to.tree() == [])
            return [from.location("f/con.txt"): .rename("fine"), from.location("f/dir?"): .rename("dir"),
                    from.location("f/a:b"): .rename("still:bad")]
        }
        #expect(receipt.has { if case .nameRefused = $0 { true } else { false } })
        #expect(receipt.failures.count == 1)
        #expect(await rig.to.tree() == ["f/", "f/dir/", "f/dir/inside", "f/fine", "f/fine 2"])
        #expect(await rig.from.tree().count == 6, "one item is missing at the target, so the originals stay")
    }

    @Test func aSkippedNameTakesItsFolderAlongAndKeepsTheOriginals() async throws {
        let rig = Rig(.sftp, .smb)
        try await rig.from.seed("f/dir?/inside", "3")
        try await rig.from.seed("f/fine", "4")
        let receipt = try await rig.run(.move, "f")
        #expect(receipt.failures.isEmpty)
        #expect(receipt.items.map(\.outcome) == [.incomplete])
        #expect(await rig.to.tree() == ["f/", "f/fine"])
        #expect(await rig.from.tree().count == 4)
    }

    @Test func aRefusedChosenNameCanBeChanged() async throws {
        let rig = Rig(.sftp, .smb)
        try await rig.from.seed("a:b", "x")
        #expect(try await rig.run(.move, "a:b", decide: always(.replace)).failures.count == 1)
        #expect(await rig.from.tree() == ["a:b"])
        #expect(try await rig.run(.move, "a:b", decide: always(.rename("a-b"))).failures.isEmpty)
        #expect(await rig.to.tree() == ["a-b"])
    }

    @Test(arguments: [("a", true), ("./a", true), ("../a", true), ("sub/a", true), ("", false), ("/etc/hosts", false),
                      ("../../x", false), ("sub/../../../x", false), ("a/../b", false)])
    func onlyLinksInsideTheFolderAreCopied(_ target: String, _ isKept: Bool) async throws {
        let rig = Rig(.sftp, .full)
        try await rig.from.seed("f/a", "x")
        try await rig.from.seedLink("f/sub/link", target: target)
        let receipt = try await rig.run(.move, "f")
        #expect(receipt.failures.isEmpty == isKept)
        #expect(await rig.to.tree() == ["f/", "f/a", "f/sub/"] + (isKept ? ["f/sub/link"] : []))
        #expect(await rig.from.tree() == (isKept ? [] : ["f/", "f/a", "f/sub/", "f/sub/link"]))
    }

    @Test func linksAndDocumentsThatCannotBeKeptAreTold() async throws {
        let rig = Rig(.sftp, .webDAV)
        try await rig.from.seedLink("f/link", target: "a")
        try await rig.from.seedOther("f/document")
        try await rig.from.seedLink("alone", target: "a")
        let receipt = try await rig.run(.move, "f", "alone")
        #expect(receipt.failures.count == 3)
        #expect(receipt.items.map(\.outcome) == [.incomplete, .notTransferred])
        #expect(await rig.to.tree() == ["f/"])
        #expect(await rig.from.tree() == ["alone", "f/", "f/document", "f/link"])
    }

    /// Nothing is written through a link that came in the same download
    @Test func linksAreMadeAfterEveryFile() async throws {
        let rig = Rig(.sftp, .full)
        try await rig.from.seedLink("f/1", target: "z")
        try await rig.from.seed("f/z/file", "x")
        #expect(try await rig.run(.copy, "f").failures.isEmpty)
        let log = await rig.to.log
        #expect(try #require(log.firstIndex(of: .createSymlink)) > #require(log.lastIndex(of: .commit)))
    }
}

@Suite struct MessageTests {
    @Test func everyFailureNamesItsItem() async throws {
        let rig = Rig(.sftp, .webDAV)
        try await rig.from.seedLink("link\u{202E}", target: "/x")
        let failure = try #require(try await rig.run(.copy, "link\u{202E}").failures.first)
        #expect(failure.message == "link\u{FFFD} is a link that cannot be kept at the destination.")
        #expect(failure.errorClass == .external)
    }
}
