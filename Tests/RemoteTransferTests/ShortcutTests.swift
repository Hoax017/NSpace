import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
import RemoteTransfer

// V3b: what one server can do by itself, and small files side by side

private let movers = ["full", "sftp", "ftp", "webDAV", "smb", "drive"]
private func profile(_ name: String) -> InMemoryFileSystem.Profile { profiles.first { $0.name == name }!.profile }

extension Rig {
    /// Inside the first server
    func within(_ mode: RemoteTransferRequest.Mode, _ paths: String..., into folder: String = "/", newName: String? = nil,
                decide: @escaping Decide = always(.skip)) async throws -> RemoteTransferReceipt {
        try await run(mode, paths.map(from.location), into: from.location(folder), newName: newName, decide: decide)
    }
}

@Suite struct ShortcutTests {
    @Test(arguments: movers) func aMoveInsideAServerSendsNothing(_ name: String) async throws {
        let rig = Rig(profile(name))
        try await rig.from.seed("f/deep/a", "x")
        try await rig.from.seedFolder("in")
        let receipt = try await rig.within(.move, "f", into: "in")
        #expect(receipt.failures.isEmpty)
        #expect(receipt.items.map(\.original) == [.removed])
        #expect(receipt.moved.count == 1)
        #expect(receipt.created.isEmpty, "undo must not remove what was only moved")
        #expect(await rig.from.tree() == ["in/", "in/f/", "in/f/deep/", "in/f/deep/a"])
        let log = await rig.from.log
        #expect(!log.contains(.openRead) && !log.contains(.openWrite) && !log.contains(.delete))
    }

    @Test func aServerWithoutMoveCopiesThenDeletes() async throws {
        let rig = Rig(.s3)
        try await rig.from.seed("f/deep/a", "x")
        try await rig.from.seedFolder("in")
        let receipt = try await rig.within(.move, "f", into: "in")
        #expect(receipt.failures.isEmpty)
        #expect(await rig.from.tree() == ["in/", "in/f/", "in/f/deep/", "in/f/deep/a"])
        let log = await rig.from.log
        #expect(log.contains(.copy) && !log.contains(.openRead))
        #expect(try #require(log.firstIndex(of: .delete)) > #require(log.lastIndex(of: .copy)))
    }

    @Test func aSourceThatChangedAfterTheServerCopyIsKept() async throws {
        let rig = Rig(.s3)
        try await rig.from.seed("a", "first")
        try await rig.from.seedFolder("in")
        await rig.from.hold(.delete)
        async let running = rig.within(.move, "a", into: "in")
        await rig.from.waitUntilHeld(.delete)
        try await rig.from.seed("a", "second")
        await rig.from.release(.delete)
        #expect(try await running.keptOriginal)
        #expect(await rig.from.text("a") == "second")
        #expect(await rig.from.text("in/a") == "first")
    }

    @Test(arguments: profiles.map(\.name)) func aCopyNextToTheOriginalIsADuplicate(_ name: String) async throws {
        let rig = Rig(profile(name))
        try await rig.from.seed("a.txt", "x")
        let receipt = try await rig.within(.copy, "a.txt")
        #expect(receipt.failures.isEmpty)
        #expect(rig.observer.questions.isEmpty)
        #expect(await rig.from.tree() == ["a 2.txt", "a.txt"])
        #expect(await rig.from.text("a 2.txt") == "x")
        #expect(await rig.from.log.contains(.openRead) == !profile(name).capabilities.supports(.serverCopy))
    }

    @Test func aMoveToWhereItIsDoesNothing() async throws {
        for name in ["full", "s3"] {
            let rig = Rig(profile(name))
            try await rig.from.seed("f/a", "x")
            #expect(try await rig.within(.move, "f/a", into: "f").items.map(\.outcome) == [.skipped])
            #expect(await rig.from.tree() == ["f/", "f/a"])
        }
    }

    @Test func aRenameCanChangeOnlyTheCase() async throws {
        for name in ["smb", "sftp", "full"] {
            let rig = Rig(profile(name))
            try await rig.from.seed("report", "x")
            let receipt = try await rig.within(.move, "report", newName: "Report")
            #expect(receipt.failures.isEmpty)
            #expect(await rig.from.tree() == ["Report"], "\(name)")
        }
    }

    @Test func aRenameWithoutMoveNeverLandsOnItself() async throws {
        var limited = InMemoryFileSystem.Profile.smb
        limited.capabilities.features.remove(.serverMove)
        let rig = Rig(limited)
        try await rig.from.seed("report", "x")
        let receipt = try await rig.within(.move, "report", newName: "Report", decide: always(.replace))
        #expect(receipt.codes == [.unsupported])
        #expect(await rig.from.text("report") == "x")
    }

    @Test(arguments: movers) func aMoveCanReplaceAFileAndMergeAFolder(_ name: String) async throws {
        let rig = Rig(profile(name))
        try await rig.from.seed("a", "new text")
        try await rig.from.seed("f/both", "new text")
        try await rig.from.seed("f/new", "n")
        try await rig.from.seed("in/a", "old")
        try await rig.from.seed("in/f/both", "old")
        try await rig.from.seed("in/f/kept", "k")
        let receipt = try await rig.within(.move, "a", "f", into: "in") { questions in
            Dictionary(uniqueKeysWithValues: questions.map { ($0.source.location, $0.canMerge ? .mergeFolders : .replace) })
        }
        #expect(receipt.failures.isEmpty)
        #expect(receipt.replaced.count == 2)
        #expect(await rig.from.tree() == ["in/", "in/a", "in/f/", "in/f/both", "in/f/kept", "in/f/new"])
        #expect(await rig.from.text("in/a") == "new text")
        #expect(await rig.from.text("in/f/both") == "new text")
        #expect(await rig.from.log.contains(.openRead) == false)
    }

    @Test func aMergeIntoAFolderAroundTheSourceIsRefused() async throws {
        let rig = Rig()
        try await rig.from.seed("x/x/a", "deep")
        let receipt = try await rig.within(.move, "x/x", decide: always(.mergeFolders))
        #expect(receipt.failures.count == 1)
        #expect(await rig.from.tree() == ["x/", "x/x/", "x/x/a"])
    }

    @Test func aLostAnswerToAMoveIsLookedAt() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "x")
        try await rig.from.seedFolder("in")
        await rig.from.inject(.init(.move, .timedOut, moment: .after))
        let receipt = try await rig.within(.move, "f", into: "in")
        #expect(receipt.failures.isEmpty)
        #expect(await rig.from.tree() == ["in/", "in/f/", "in/f/a"])
        #expect(await rig.from.log.count { $0 == .move } == 1)
    }

    @Test func aLostAnswerToACopyIsCheckedByContent() async throws {
        let rig = Rig(.s3)
        try await rig.from.seed("a", "x")
        try await rig.from.seedFolder("in")
        await rig.from.inject(.init(.copy, .timedOut, moment: .after))
        #expect(try await rig.within(.move, "a", into: "in").failures.isEmpty)
        #expect(await rig.from.tree() == ["in/", "in/a"])
    }

    @Test func aLostAnswerThatCannotBeCheckedKeepsTheOriginal() async throws {
        let rig = Rig(.s3)
        try await rig.from.seed("a", "x")
        try await rig.from.seedFolder("in")
        await rig.from.inject(.init(.copy, .timedOut, moment: .after))
        await rig.from.inject(.init(.openRead, .interrupted))
        #expect(try await rig.within(.move, "a", into: "in").isUnconfirmed)
        #expect(await rig.from.text("a") == "x")
    }

    /// Between two shares, or above a size, a server refuses what it can do elsewhere
    @Test func whatTheServerRefusesIsSentThroughThisMac() async throws {
        let rig = Rig()
        try await rig.from.seed("f/a", "x")
        try await rig.from.seedFolder("in")
        await rig.from.inject(.init(.move, .unsupported, times: 10))
        await rig.from.inject(.init(.copy, .unsupported, times: 10))
        let receipt = try await rig.within(.move, "f", into: "in")
        #expect(receipt.failures.isEmpty)
        #expect(receipt.items.map(\.outcome) == [.complete])
        #expect(await rig.from.tree() == ["in/", "in/f/", "in/f/a"])
        #expect(await rig.from.log.contains(.openRead))
    }

    @Test func aFullServerKeepsTheOriginalOfACopy() async throws {
        var full = InMemoryFileSystem.Profile.s3
        full.capacity = 10
        let rig = Rig(full)
        try await rig.from.seed("a", "12345678")
        try await rig.from.seedFolder("in")
        #expect(try await rig.within(.move, "a", into: "in").stoppedBy?.code == .quotaExceeded)
        #expect(await rig.from.tree() == ["a", "in/"])
    }
}

@Suite struct ParallelTests {
    /// Counts the uploads open at one time. `hold` keeps them open until the test has seen them.
    @Test(arguments: [("sftp", 4), ("ftp", 2), ("full", 8)]) func smallFilesShareTheAllowedRequests(_ to: String, _ width: Int) async throws {
        let rig = Rig(.full, profile(to))
        for number in 0..<12 { try await rig.from.seed("f/\(number)", "x") }
        await rig.to.hold(.commit)
        async let running = rig.run(.copy, "f")
        await rig.to.waitUntilHeld(.commit)
        var rounds = 0
        while await rig.to.log.count(where: { $0 == .commit }) < width, rounds < 100_000 {
            rounds += 1
            await Task.yield()
        }
        for _ in 0..<100 { await Task.yield() }
        #expect(await rig.to.log.count { $0 == .commit } == width)
        await rig.to.release(.commit)
        let receipt = try await running
        #expect(receipt.failures.isEmpty)
        #expect(receipt.filesDone == 12)
        #expect(await rig.to.tree().count == 13)
    }

    @Test func largeFilesGoOneAtATime() async throws {
        let rig = Rig()
        for number in 0..<4 { try await rig.from.seed("f/\(number)", "more than one chunk") }
        await rig.to.hold(.commit)
        async let running = rig.run(.copy, "f")
        await rig.to.waitUntilHeld(.commit)
        for _ in 0..<200 { await Task.yield() }
        #expect(await rig.to.log.count { $0 == .openWrite } == 1)
        await rig.to.release(.commit)
        #expect(try await running.filesDone == 4)
    }

    @Test func cancellingParallelUploadsRemovesThemAll() async throws {
        let rig = Rig()
        for number in 0..<20 { try await rig.from.seed("\(number)", "x") }
        await rig.to.hold(.commit)
        let sources = (0..<20).map { rig.from.location("\($0)") }
        let running = Task { try await rig.run(.move, sources, into: rig.to.root) }
        await rig.to.waitUntilHeld(.commit)
        running.cancel()
        let receipt = try await running.value
        #expect(receipt.wasCancelled)
        #expect(await rig.to.tree() == [])
        #expect(await rig.to.unfinishedUploads == 0)
        #expect(await rig.from.tree().count == 20)
    }

    @Test func aFailureAmongParallelMovesKeepsOnlyItsOriginal() async throws {
        let rig = Rig()
        for number in 0..<20 { try await rig.from.seed("\(number)", "text \(number)") }
        await rig.to.inject(.init(.commit, .permissionDenied, skipping: 5))
        let receipt = try await rig.run(.move, (0..<20).map { rig.from.location("\($0)") }, into: rig.to.root)
        #expect(receipt.codes == [.permissionDenied])
        let left = await rig.from.tree(), arrived = await rig.to.tree()
        #expect(left.count == 1 && arrived.count == 19)
        #expect(Set(left).isDisjoint(with: arrived))
        #expect(left == receipt.failures.compactMap { $0.item.displayName })
    }
}
