import Foundation
import NSpaceContracts
import NSpaceTestSupport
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

private func readAll(_ system: any FileSystemProvider, _ file: FileLocation, range: ByteRange = .all,
                     chunk: Int = 3) async throws -> String {
    let reader = try await system.read(file, range: range, expecting: nil)
    var data = Data()
    while let part = try await reader.read(upTo: chunk) {
        #expect(!part.isEmpty && part.count <= chunk)
        data += part
    }
    await reader.close()
    return String(decoding: data, as: UTF8.self)
}

@discardableResult
private func save(_ system: any FileSystemProvider, _ text: String, to file: FileLocation,
                  _ disposition: WriteDisposition = .createNew) async throws -> FileEntry {
    let writer = try await system.write(file, options: WriteOptions(disposition: disposition, size: Int64(text.utf8.count)))
    try await writer.write(Data(text.utf8))
    return try await writer.commit()
}

// The rules every provider follows are checked by ProviderConformanceTests. Here: what is special to one kind of server.

@Suite(.timeLimit(.minutes(5))) struct InMemoryProviderShapeTests {
    @Test func moveRenamesAndRefusesAFolderInsideItself() async throws {
        let system = InMemoryFileSystem(.smb)
        let folder = try await system.seedFolder("docs")
        try await system.seed("docs/a", "text")
        let renamed = try await system.move(folder, to: system.location("Docs"), disposition: .createNew)
        #expect(renamed.location == system.location("Docs"))
        #expect(await system.tree() == ["Docs/", "Docs/a"])
        await expect(.invalidRequest) {
            _ = try await system.move(renamed.location, to: system.location("Docs/inner"), disposition: .createNew)
        }
        try await system.seed("b", "other")
        await expect(.alreadyExists) {
            _ = try await system.move(system.location("b"), to: system.location("docs/A"), disposition: .createNew)
        }
        _ = try await system.move(system.location("b"), to: system.location("docs/A"), disposition: .replace(expecting: nil))
        #expect(await system.text("Docs/a") == "other")
    }

    @Test func nameRulesOfTheServerApply() async throws {
        let system = InMemoryFileSystem(.smb)
        for name in ["a:b", "con.txt", "dot."] {
            await expect(.invalidName) { try await save(system, "x", to: system.location(name)) }
        }
        #expect(await system.tree().isEmpty)
    }

    @Test func withoutRealFoldersAnEmptiedFolderDisappears() async throws {
        let system = InMemoryFileSystem(.s3)
        try await save(system, "x", to: system.location("logs/2026/a"))
        #expect(await system.tree() == ["logs/", "logs/2026/", "logs/2026/a"])
        try await system.delete(system.location("logs/2026/a"), recursively: false, expecting: nil)
        #expect(await system.tree().isEmpty)
        _ = try await system.createFolder(system.location("kept"))
        try await save(system, "x", to: system.location("kept/a"))
        try await system.delete(system.location("kept/a"), recursively: false, expecting: nil)
        #expect(await system.tree() == ["kept/"])
    }

    @Test func itemsOfOneNameAreToldApartByID() async throws {
        let system = InMemoryFileSystem(.googleDrive)
        try await system.seed("report", "one")
        try await system.seedDuplicate("report", "two")
        let entries = try await system.listAll(system.root)
        #expect(entries.map(\.location.displayName) == ["report", "report"])
        #expect(Set(entries.map(\.location)).count == 2)
        await expect(.ambiguousName) { _ = try await system.stat(system.location("report")) }
        await expect(.alreadyExists) { try await save(system, "x", to: system.location("report")) }
        try await save(system, "changed", to: entries[1].location, .replace(expecting: entries[1].version))
        #expect(try await readAll(system, entries[0].location) == "one")
        #expect(try await readAll(system, entries[1].location) == "changed")
    }

    @Test func hostileNamesNeverReachTheListing() async throws {
        let paths = InMemoryFileSystem(.sftp), ids = InMemoryFileSystem(.googleDrive)
        for name in ["../evil", "/", "..", "a\0b", ""] {
            try await paths.seedRawName(name)
            try await ids.seedRawName(name)
        }
        let page = try await paths.list(paths.root, after: nil)
        #expect(page.entries.isEmpty)
        #expect(page.unsafeNames == 5)
        let entries = try await ids.listAll(ids.root)
        #expect(entries.compactMap(\.location.displayName) == [".._evil", "_", "__", "a_b", "_"])
        // Two of them now look the same, and are still two items
        #expect(Set(entries.map(\.location)).count == 5)
    }

    @Test func aFolderWithHiddenAwayItemsIsNotEmpty() async throws {
        let system = InMemoryFileSystem(.sftp)
        let folder = try await system.seedFolder("docs")
        try await system.seedRawName("../evil", in: "docs")
        await expect(.folderNotEmpty) { try await system.delete(folder, recursively: false, expecting: nil) }
    }

    @Test func linksAreReportedAndNotFollowed() async throws {
        let system = InMemoryFileSystem(.sftp)
        let link = try await system.createSymlink(system.location("link"), target: "/etc/passwd")
        #expect(link.kind == .symlink(target: "/etc/passwd"))
        await expect(.wrongKind) { _ = try await system.read(link.location, range: .all, expecting: nil) }
        await expect(.notFound) { _ = try await system.list(link.location, after: nil) }
        let document = try await system.seedOther("document")
        #expect(try await system.stat(document).kind == .other)
        await expect(.wrongKind) { _ = try await system.read(document, range: .all, expecting: nil) }
    }

    @Test func trashAndRestore() async throws {
        let system = InMemoryFileSystem(.googleDrive)
        try await system.seed("docs/a", "text")
        let file = try await system.stat(system.location("docs/a"))
        let trashed = try await system.trash(file.location)
        #expect(await system.tree() == ["docs/"])
        try await system.seed("docs/a", "newer")
        await expect(.alreadyExists) { _ = try await system.restore(trashed) }
        try await system.removeExternally("docs/a")
        #expect(try await system.restore(trashed) == file)
        await expect(.notFound) { _ = try await system.restore(trashed) }
    }

    @Test func aWeakVersionMissesAnEditThatKeepsSizeAndDate() async throws {
        let system = InMemoryFileSystem(.sftp)
        let date = Date(timeIntervalSinceReferenceDate: 5000)
        func put(_ text: String) async throws -> FileEntry {
            let writer = try await system.write(system.location("a"), options: WriteOptions(disposition: .replace(expecting: nil), modified: date))
            try await writer.write(Data(text.utf8))
            return try await writer.commit()
        }
        let first = try await put("one"), second = try await put("two")
        #expect(first.version == second.version)
        #expect(first.version?.strength == .weak)
    }

    @Test func aFullServerRefusesTheUploadAndKeepsTheOldFile() async throws {
        var small = InMemoryFileSystem.Profile.full
        small.capacity = 10
        small.capabilities.maxFileSize = 100
        let system = InMemoryFileSystem(small)
        try await system.seed("a", "12345")
        #expect(try await system.space(at: system.root) == StorageSpace(available: 5, total: 10))
        await expect(.quotaExceeded) { try await save(system, "123456", to: system.location("b")) }
        await expect(.fileTooLarge) {
            _ = try await system.write(system.location("b"), options: WriteOptions(size: 101))
        }
        // Size unknown at first, so the disk fills up on the way
        let writer = try await system.write(system.location("b"), options: WriteOptions())
        try await writer.write(Data("1234".utf8))
        await expect(.quotaExceeded) { try await writer.write(Data("5678".utf8)) }
        try await writer.abort()
        #expect(await system.tree() == ["a"])
        #expect(await system.unfinishedUploads == 0)
    }

    @Test func aReadStopsWhenTheFileChanges() async throws {
        let system = InMemoryFileSystem(.full)
        let file = try await system.seed("a", "first version")
        let reader = try await system.read(file, range: .all, expecting: nil)
        #expect(try await reader.read(upTo: 5) == Data("first".utf8))
        try await system.seed("a", "other")
        await expect(.changed) { _ = try await reader.read(upTo: 5) }
        await reader.close()
        await expect(.invalidRequest) { _ = try await reader.read(upTo: 5) }
        #expect(try await readAll(system, file, range: ByteRange(offset: 2, length: 2)) == "he")
        #expect(try await readAll(system, file, range: ByteRange(offset: 99)) == "")
    }
}

@Suite(.timeLimit(.minutes(5))) struct InMemoryFaultTests {
    @Test func aFaultHitsTheCallItWasSetFor() async throws {
        let system = InMemoryFileSystem()
        try await system.seed("a", "12345678")
        await system.inject(.init(.read, .interrupted, skipping: 1))
        let reader = try await system.read(system.location("a"), range: .all, expecting: nil)
        #expect(try await reader.read(upTo: 4) != nil)
        await expect(.interrupted) { _ = try await reader.read(upTo: 4) }
        #expect(try await reader.read(upTo: 4) == Data("5678".utf8))
        #expect(await system.log == [.openRead, .read, .read, .read])
    }

    @Test func aLostAnswerSaysTheOutcomeIsUnknown() async throws {
        let system = InMemoryFileSystem()
        await system.inject(.init(.commit, .timedOut, moment: .after))
        let writer = try await system.write(system.location("a"), options: WriteOptions())
        try await writer.write(Data("sent".utf8))
        do {
            _ = try await writer.commit()
            Issue.record("The answer was meant to be lost")
        } catch let error as FileSystemError {
            #expect(error.effect == .unknown)
            #expect(error.retryAdvice == .checkFirst)
        }
        try await writer.abort()
        #expect(await system.text("a") == "sent")

        await system.inject(.init(.delete, .interrupted, times: 2))
        for _ in 0..<2 {
            await expect(.interrupted) { try await system.delete(system.location("a"), recursively: false, expecting: nil) }
        }
        #expect(await system.text("a") == "sent")
    }

    @Test func offlineFailsEveryCallAndTellsWatchersAfterwards() async throws {
        let system = InMemoryFileSystem()
        var changes = try await system.watch(system.root).makeAsyncIterator()
        try await system.seed("a")
        #expect(try await changes.next() == .contents)
        await system.setOnline(false)
        await expect(.offline) { _ = try await system.list(system.root, after: nil) }
        try await system.seed("b")
        await system.setOnline(true)
        #expect(try await changes.next() == .mayHaveMissed)
        #expect(try await system.listAll(system.root).count == 2)
    }

    @Test func aHeldCallCanBeCancelledAndChangesNothing() async throws {
        let system = InMemoryFileSystem()
        let file = try await system.seed("a")
        await system.hold(.delete)
        let task = Task { try await system.delete(file, recursively: false, expecting: nil) }
        await system.waitUntilHeld(.delete)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await system.tree() == ["a"])

        let second = Task { try await system.delete(file, recursively: false, expecting: nil) }
        await system.waitUntilHeld(.delete)
        await system.release(.delete)
        try await second.value
        #expect(await system.tree().isEmpty)
    }

    @Test func latencyEndsWithTheTask() async throws {
        let system = InMemoryFileSystem()
        await system.setLatency(.seconds(3600), for: [.list])
        let task = Task { try await system.listAll(system.root) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await system.stat(system.root).kind == .folder)
    }

    @Test func abortCleansUpFromACancelledTask() async throws {
        let system = InMemoryFileSystem()
        await system.hold(.write)
        let task = Task {
            let writer = try await system.write(system.location("a"), options: WriteOptions())
            do {
                try await writer.write(Data("x".utf8))
            } catch {
                try await writer.abort()
                throw error
            }
        }
        await system.waitUntilHeld(.write)
        #expect(await system.unfinishedUploads == 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await system.unfinishedUploads == 0)
        #expect(await system.tree().isEmpty)
    }

    @Test func aFailedAbortIsReportedAndCanBeRepeated() async throws {
        let system = InMemoryFileSystem()
        let writer = try await system.write(system.location("a"), options: WriteOptions())
        await system.setOnline(false)
        await expect(.offline) { try await writer.abort() }
        #expect(await system.unfinishedUploads == 1)
        await system.setOnline(true)
        try await writer.abort()
        #expect(await system.unfinishedUploads == 0)
    }

    @Test func aFolderIsDatedAfterItIsFilled() async throws {
        let system = InMemoryFileSystem(), date = Date(timeIntervalSince1970: 5)
        try await system.seed("sub/a")
        #expect(try await system.setModificationDate(date, of: system.location("sub")).modified == date)
        let plain = InMemoryFileSystem(.webDAV)
        try await plain.seedFolder("sub")
        await expect(.unsupported) { _ = try await plain.setModificationDate(date, of: plain.location("sub")) }
    }

    @Test func aWholeListingCountsWhatWasLeftOut() async throws {
        var profile = InMemoryFileSystem.Profile.webDAV
        profile.pageSize = 1
        let system = InMemoryFileSystem(profile)
        for name in ["a", "b"] { try await system.seed(name) }
        for name in ["../evil", ".."] { try await system.seedRawName(name) }
        let listing = try await system.listing(of: system.root)
        #expect(listing.entries.count == 2 && listing.unsafeNames == 2)
    }

    /// The old file is gone and the new one has no name yet: cleaning up would leave nothing
    @Test func abortKeepsTheOnlyCopyAfterAHalfDoneReplace() async throws {
        let system = InMemoryFileSystem(.ftp)
        try await system.seed("sub/a", "old")
        await system.inject(.init(.finishReplace, .interrupted))
        let writer = try await system.write(system.location("sub/a"), options: WriteOptions(disposition: .replace(expecting: nil)))
        try await writer.write(Data("new".utf8))
        let failed = await #expect(throws: FileSystemError.self) { _ = try await writer.commit() }
        #expect(failed?.effect == .unknown && failed?.code == .interrupted)
        let leftover = try #require(failed?.location)
        for _ in 0..<2 {
            let error = await #expect(throws: FileSystemError.self) { try await writer.abort() }
            #expect(error?.location == leftover)
        }
        await expect(.notFound) { _ = try await system.stat(system.location("sub/a")) }
        // The user, or the app, can still finish it
        _ = try await system.move(leftover, to: system.location("sub/a"), disposition: .createNew)
        #expect(await system.text("sub/a") == "new")
        #expect(await system.tree() == ["sub/", "sub/a"])
    }
}
