import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
import RemoteOps

private struct One: FileSystemResolving {
    let server: InMemoryFileSystem
    func provider(for location: FileLocation) async throws -> any FileSystemProvider { server }
}

private let profiles: [(name: String, profile: InMemoryFileSystem.Profile)] = [
    ("full", .full), ("sftp", .sftp), ("ftp", .ftp), ("webDAV", .webDAV), ("smb", .smb), ("s3", .s3), ("googleDrive", .googleDrive),
]

private func ops(_ server: InMemoryFileSystem) -> RemoteOps { RemoteOps(files: One(server: server)) }

private func at(_ path: String, _ server: InMemoryFileSystem) async throws -> FileLocation {
    var place = server.root
    for name in path.split(separator: "/") {
        place = try #require(try await server.listing(of: place).entries.first { $0.location.remote?.name?.value == String(name) }).location
    }
    return place
}

@Suite struct NewItemTests {
    @Test(arguments: profiles.map(\.name))
    func aNewItemTakesTheNextFreeNameAndNeverAnExistingOne(_ name: String) async throws {
        let server = InMemoryFileSystem(profiles.first { $0.name == name }!.profile)
        _ = try await server.seed("note.txt", "mine")
        _ = try await server.seed("folder/kept", "mine")
        let file = try await ops(server).run(.createFile(in: server.root, name: "note.txt", contents: Data("new".utf8)))
        #expect(file.created.first?.location.remote?.name?.value == "note 2.txt")
        let folder = try await ops(server).run(.createFolder(in: server.root, name: "folder"))
        #expect(folder.created.first?.location.remote?.name?.value == "folder 2")
        #expect(await server.tree() == ["folder 2/", "folder/", "folder/kept", "note 2.txt", "note.txt"])
        #expect(await server.text("note.txt") == "mine")
        #expect(await server.text("note 2.txt") == "new")
        #expect(await server.unfinishedUploads == 0)
    }

    @Test func aRefusedNameSendsNothing() async throws {
        let server = InMemoryFileSystem(.smb)
        for name in ["a:b", "", "..", "a/b"] {
            await #expect(throws: FileSystemError.self) { try await ops(server).run(.createFolder(in: server.root, name: name)) }
        }
        #expect(await server.tree().isEmpty)
    }

    @Test func aLostAnswerIsReportedAndNotRepeated() async throws {
        let server = InMemoryFileSystem()
        await server.inject(.init(.createFolder, .interrupted, moment: .after))
        let receipt = try await ops(server).run(.createFolder(in: server.root, name: "f"))
        #expect(receipt.created.isEmpty)
        #expect(receipt.failures.map(\.error.effect) == [.unknown])
        #expect(await server.tree() == ["f/"])
        await server.inject(.init(.commit, .interrupted, moment: .after))
        let file = try await ops(server).run(.createFile(in: server.root, name: "n", contents: Data()))
        #expect(file.failures.first?.error.effect == .unknown)
        #expect(await server.log.filter { $0 == .commit }.count == 1)
    }
}

@Suite struct DeleteTests {
    @Test(arguments: profiles.map(\.name))
    func aFolderGoesWithAllItHoldsAndNothingElse(_ name: String) async throws {
        let server = InMemoryFileSystem(profiles.first { $0.name == name }!.profile)
        for i in 0..<20 { _ = try await server.seed("old/deep/\(i)") }
        _ = try await server.seed("old/a")
        _ = try await server.seed("older/a")
        let receipt = try await ops(server).run(.delete([try await at("old", server)]))
        #expect(receipt.failures.isEmpty && receipt.deleted.count == 1)
        #expect(await server.tree() == ["older/", "older/a"])
    }

    @Test func whatArrivesMeanwhileKeepsItsFolder() async throws {
        let server = InMemoryFileSystem(.sftp)
        _ = try await server.seed("old/a")
        await server.hold(.delete)
        let task = Task { try await ops(server).run(.delete([server.location("old")])) }
        await server.waitUntilHeld(.delete)
        _ = try await server.seed("old/new")
        await server.release(.delete)
        let receipt = try await task.value
        #expect(receipt.failures.map(\.error.code) == [.folderNotEmpty] && receipt.deleted.isEmpty)
        #expect(await server.tree() == ["old/", "old/new"])
    }

    @Test func theRootAndALinksTargetStay() async throws {
        let server = InMemoryFileSystem(.sftp)
        _ = try await server.seed("real/a")
        _ = try await server.seedLink("link", target: "real")
        let root = try await ops(server).run(.delete([server.root]))
        #expect(root.failures.count == 1)
        let link = try await ops(server).run(.delete([server.location("link")]))
        #expect(link.failures.isEmpty)
        #expect(await server.tree() == ["real/", "real/a"])
    }

    @Test func aLostAnswerIsLookedInto() async throws {
        let server = InMemoryFileSystem()
        _ = try await server.seed("a")
        _ = try await server.seed("b")
        await server.inject(.init(.delete, .timedOut, moment: .after))
        let gone = try await ops(server).run(.delete([server.location("a")]))
        #expect(gone.deleted.count == 1 && gone.failures.isEmpty)
        await server.inject(.init(.delete, .timedOut, moment: .after))
        await server.inject(.init(.stat, .timedOut, skipping: 1))
        let unknown = try await ops(server).run(.delete([server.location("b")]))
        #expect(unknown.deleted.isEmpty && unknown.failures.first?.error.effect == .unknown)
        #expect(await server.log.filter { $0 == .delete }.count == 2)
    }

    @Test func aServerThatGoesAwayLeavesTheRestNamed() async throws {
        let server = InMemoryFileSystem()
        for name in ["a", "b", "c"] { _ = try await server.seed(name) }
        await server.inject(.init(.delete, .offline, skipping: 1))
        let receipt = try await ops(server).run(.delete(["a", "b", "c"].map(server.location)))
        #expect(receipt.deleted == [server.location("a")])
        #expect(receipt.failures.map(\.item) == [server.location("b"), server.location("c")])
        #expect(await server.tree() == ["b", "c"])
    }

    @Test func cancellingStopsBeforeTheNextItem() async throws {
        let server = InMemoryFileSystem(.sftp)
        for name in ["a", "b"] { _ = try await server.seed(name) }
        await server.hold(.delete)
        let task = Task { try await ops(server).run(.delete(["a", "b"].map(server.location))) }
        await server.waitUntilHeld(.delete)
        task.cancel()
        await server.release(.delete)
        let receipt = try await task.value
        #expect(receipt.wasCancelled)
        #expect(await server.tree().contains("b"))
    }

    @Test func undoDeletesOnlyWhatIsAsItWasLeft() async throws {
        let server = InMemoryFileSystem(.sftp)
        _ = try await server.seed("f/same", "1")
        _ = try await server.seed("f/changed", "1")
        let items = ["f/same", "f/changed", "f"].map(server.location)
        var versions: [FileLocation: ContentVersion] = [:]
        for item in items.prefix(2) { versions[item] = try await server.stat(item).version }
        _ = try await server.seed("f/changed", "other text")
        let receipt = try await ops(server).run(.deleteUnchanged(items, versions: versions))
        #expect(receipt.deleted == [items[0]])
        #expect(receipt.failures.map(\.error.code) == [.changed, .folderNotEmpty])
        #expect(await server.text("f/changed") == "other text")
    }
}

@Suite struct TrashTests {
    @Test func anItemGoesToTheTrashAndComesBack() async throws {
        for profile in [InMemoryFileSystem.Profile.full, .googleDrive] {
            let server = InMemoryFileSystem(profile)
            _ = try await server.seed("docs/a", "text")
            let trashed = try await ops(server).run(.trash([try await at("docs", server)]))
            #expect(trashed.trashed.count == 1 && trashed.failures.isEmpty)
            #expect(await server.tree().isEmpty)
            let back = try await ops(server).run(.restore(trashed.trashed))
            #expect(back.restored.count == 1 && back.failures.isEmpty)
            #expect(await server.text("docs/a") == "text")
        }
    }

    @Test func aServerWithoutTrashDeletesNothing() async throws {
        let server = InMemoryFileSystem(.sftp)
        _ = try await server.seed("a")
        let receipt = try await ops(server).run(.trash([server.location("a")]))
        #expect(receipt.failures.map(\.error.code) == [.unsupported])
        #expect(await server.tree() == ["a"])
    }

    @Test func aLostAnswerIsUnknownAndNothingIsSentTwice() async throws {
        let server = InMemoryFileSystem()
        _ = try await server.seed("a")
        await server.inject(.init(.trash, .interrupted, moment: .after))
        let receipt = try await ops(server).run(.trash([server.location("a")]))
        #expect(receipt.trashed.isEmpty && receipt.failures.first?.error.effect == .unknown)
        #expect(await server.log.filter { $0 == .trash }.count == 1)
    }

    @Test func aTakenPlaceIsNotOverwrittenByARestore() async throws {
        let server = InMemoryFileSystem()
        _ = try await server.seed("a", "old")
        let trashed = try await ops(server).run(.trash([server.location("a")]))
        _ = try await server.seed("a", "new")
        let receipt = try await ops(server).run(.restore(trashed.trashed))
        #expect(receipt.failures.count == 1 && receipt.restored.isEmpty)
        #expect(await server.text("a") == "new")
    }
}
