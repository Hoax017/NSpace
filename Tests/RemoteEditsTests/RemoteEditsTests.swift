import Foundation
import NSpaceContracts
import NSpaceTestSupport
import RemoteEdits
import Testing

private struct Resolver: FileSystemResolving {
    let system: InMemoryFileSystem
    func provider(for location: FileLocation) async throws -> any FileSystemProvider {
        guard location.remote?.connection == system.connection else { throw FileSystemError(.notFound, at: location) }
        return system
    }
}

/// A server, and a folder on this Mac that outlives the app
private final class Bench: Sendable {
    let system: InMemoryFileSystem
    let base: URL
    let directory: URL

    init(_ profile: InMemoryFileSystem.Profile = .webDAV) throws {
        system = InMemoryFileSystem(profile)
        base = try FaultFixture.tempDir("nspace-edits")
        directory = base.appendingPathComponent("Edits")
    }

    deinit { FaultFixture.remove(base) }

    /// A fresh instance, as after the app was started again
    func launch(comparisonLimit: Int64 = 1 << 20) -> RemoteEdits {
        RemoteEdits(directory: directory, resolver: Resolver(system: system), comparisonLimit: comparisonLimit)
    }

    /// The same disk as it is now, seen by a new process: what a crash at this moment leaves
    func crash() throws -> RemoteEdits {
        let image = base.appendingPathComponent("crash-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: directory, to: image)
        return RemoteEdits(directory: image, resolver: Resolver(system: system))
    }

    /// Names of everything in the folder of the edits
    func files() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: directory.path).map { ($0 as NSString).lastPathComponent }
    }

    func count(_ operation: InMemoryFileSystem.Operation) async -> Int { await system.log.filter { $0 == operation }.count }
}

/// Saves as most apps do: a new file put in place of the old one
private func type(_ text: String, into edit: RemoteEdit) throws { try Data(text.utf8).write(to: edit.fileURL, options: .atomic) }
private func text(_ edit: RemoteEdit) throws -> String { String(decoding: try Data(contentsOf: edit.fileURL), as: UTF8.self) }

private func mark(_ edit: RemoteEdit) -> String? {
    var bytes = [UInt8](repeating: 0, count: 256)
    let count = getxattr(edit.fileURL.path, "com.apple.quarantine", &bytes, bytes.count, 0, XATTR_NOFOLLOW)
    return count < 0 ? nil : String(decoding: bytes[..<count], as: UTF8.self)
}

private func conflict(_ edit: RemoteEdit?) -> RemoteEditConflict? {
    if case .conflict(let conflict)? = edit?.state { conflict } else { nil }
}

private func failure(_ edit: RemoteEdit?) -> RemoteEditFailure? {
    if case .failed(let failure)? = edit?.state { failure } else { nil }
}

private func expect(_ kind: RemoteEditsError.Kind, sourceLocation: SourceLocation = #_sourceLocation,
                    _ body: () async throws -> Void) async {
    do {
        try await body()
        Issue.record("Expected \(kind)", sourceLocation: sourceLocation)
    } catch let error as RemoteEditsError {
        #expect(error.kind == kind, "\(error.technicalDescription)", sourceLocation: sourceLocation)
    } catch {
        Issue.record("Expected \(kind), got \(error)", sourceLocation: sourceLocation)
    }
}

private func expect(_ code: FileSystemError.Code, sourceLocation: SourceLocation = #_sourceLocation,
                    _ body: () async throws -> Void) async {
    do {
        try await body()
        Issue.record("Expected \(code)", sourceLocation: sourceLocation)
    } catch {
        #expect((error as? FileSystemError)?.code == code, "\(error)", sourceLocation: sourceLocation)
    }
}

private let servers: [(String, InMemoryFileSystem.Profile)] = [
    ("full", .full), ("sftp", .sftp), ("ftp", .ftp), ("webDAV", .webDAV), ("smb", .smb), ("s3", .s3), ("drive", .googleDrive),
]

@Suite(.timeLimit(.minutes(5))) struct EditTests {
    @Test(arguments: servers) func openChangeSendClose(_ name: String, _ profile: InMemoryFileSystem.Profile) async throws {
        let bench = try Bench(profile), edits = bench.launch()
        try await bench.system.seed("docs/a.txt", "one")
        var edit = try await edits.open(bench.system.location("docs/a.txt"))
        #expect(edit.state == .clean)
        #expect(edit.fileURL.lastPathComponent == "a.txt")
        #expect(try text(edit) == "one")
        for round in ["two", "three, longer"] {
            try type(round, into: edit)
            #expect(try await edits.noteChange(edit.id).state == .dirty)
            edit = try await edits.upload(edit.id)
            #expect(edit.state == .clean)
            #expect(await bench.system.text("docs/a.txt") == round)
        }
        #expect(await bench.system.unfinishedUploads == 0)
        #expect(try bench.files().filter { $0.hasPrefix("base-") }.count == 1)
        try await edits.close(edit.id)
        #expect(try await edits.edits().isEmpty)
        #expect(try bench.files().isEmpty)
    }

    @Test func aFileOpenedTwiceIsOneEdit() async throws {
        let bench = try Bench(), edits = bench.launch()
        let file = try await bench.system.seed("a", "one")
        async let first = edits.open(file), second = edits.open(file)
        #expect(try await first.id == second.id)
        let edit = try await edits.open(file)
        #expect(try await edits.edits() == [edit])
        #expect(try bench.files().filter { $0 == "a" }.count == 1)
        // With changes in it, it opens even when the server is away
        try type("mine", into: edit)
        await bench.system.setOnline(false)
        #expect(try await edits.open(file).state == .dirty)
        #expect(try text(edit) == "mine")
    }

    @Test func anUnchangedCopyIsRenewedWhenTheServerHasANewerFile() async throws {
        let bench = try Bench(), edits = bench.launch()
        let file = try await bench.system.seed("a", "one")
        let edit = try await edits.open(file)
        try await bench.system.seed("a", "two")
        let again = try await edits.open(file)
        #expect(again.id == edit.id)
        #expect(again.state == .clean)
        #expect(try text(again) == "two")
        try type("three", into: again)
        #expect(try await edits.upload(again.id).state == .clean)
        #expect(await bench.system.text("a") == "three")
    }

    @Test func changesMadeDuringTheRenewalStay() async throws {
        let bench = try Bench(), edits = bench.launch()
        let file = try await bench.system.seed("a", "one")
        let edit = try await edits.open(file)
        try await bench.system.seed("a", "theirs")
        await bench.system.hold(.read)
        let opening = Task { try await edits.open(file) }
        await bench.system.waitUntilHeld(.read)
        try type("mine", into: edit)
        await bench.system.release(.read)
        #expect(try await opening.value.state == .dirty)
        #expect(try text(edit) == "mine")
        #expect(conflict(try await edits.upload(edit.id))?.kind == .changed)
    }

    @Test func onlyAFileOnAServerCanBeOpened() async throws {
        let bench = try Bench(.sftp), edits = bench.launch()
        let folder = try await bench.system.seedFolder("docs"), link = try await bench.system.seedLink("link", target: "/etc/passwd")
        await expect(FileSystemError.Code.wrongKind) { _ = try await edits.open(folder) }
        await expect(FileSystemError.Code.wrongKind) { _ = try await edits.open(link) }
        await expect(FileSystemError.Code.notFound) { _ = try await edits.open(bench.system.location("missing")) }
        let local = try #require(FileLocation(fileURL: bench.base))
        await expect(FileSystemError.Code.invalidRequest) { _ = try await edits.open(local) }
        #expect(try await edits.edits().isEmpty)
    }

    @Test func theCopyIsPrivateAndMarkedAsDownloaded() async throws {
        let bench = try Bench(), edits = bench.launch()
        try await bench.system.seedRawName("evil\u{202E}fdp.command")
        let entry = try #require(try await bench.system.listAll(bench.system.root).first)
        let edit = try await edits.open(entry.location)
        #expect(edit.fileURL.lastPathComponent == "evil_fdp.command")
        let values = try edit.fileURL.resourceValues(forKeys: [.quarantinePropertiesKey])
        #expect(values.quarantineProperties?["LSQuarantineAgentName"] as? String == "NSpace")
        var info = stat()
        #expect(lstat(edit.fileURL.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        for folder in [edit.folderToWatch, edit.folderToWatch.deletingLastPathComponent(), bench.directory] {
            #expect(lstat(folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        }
        #expect(mark(edit)?.hasPrefix("0081;") == true)
    }

    /// Most apps save a new file in the place of the old one, and the mark is gone with that
    @Test func aSavedCopyGetsItsMarkBack() async throws {
        let bench = try Bench(), edits = bench.launch()
        let file = try await bench.system.seed("run.command", "one")
        let edit = try await edits.open(file)
        func unmark() throws { #expect(removexattr(edit.fileURL.path, "com.apple.quarantine", 0) == 0); #expect(mark(edit) == nil) }
        try unmark()
        _ = try await edits.noteChange(edit.id)
        #expect(mark(edit) != nil)
        try unmark()
        _ = try await edits.open(file)
        #expect(mark(edit) != nil)
        try type("mine", into: edit)
        #expect(mark(edit) == nil)
        await bench.system.setOnline(false)
        #expect(try await edits.open(file).state == .dirty)
        #expect(mark(edit) != nil)
        // The mark is no change
        #expect(try text(edit) == "mine")
    }

    @Test func aCopyThatIsGoneIsDownloadedAgain() async throws {
        let bench = try Bench(), edits = bench.launch()
        let file = try await bench.system.seed("a", "one")
        let edit = try await edits.open(file)
        try FileManager.default.removeItem(at: edit.fileURL)
        #expect(failure(try await edits.noteChange(edit.id)) != nil)
        #expect(try await edits.open(file).state == .clean)
        #expect(try text(edit) == "one")
        // With its folder
        try FileManager.default.removeItem(at: edit.folderToWatch)
        #expect(try await edits.otherFiles(edit.id).isEmpty)
        #expect(try await edits.open(file).state == .clean)
        #expect(mark(edit) != nil)
        // An app that only took it away for a moment, and saves during the download, keeps what it saved
        try FileManager.default.removeItem(at: edit.fileURL)
        await bench.system.hold(.read)
        let opening = Task { try await edits.open(file) }
        await bench.system.waitUntilHeld(.read)
        try type("mine", into: edit)
        await bench.system.release(.read)
        #expect(try await opening.value.state == .dirty)
        #expect(try text(edit) == "mine")
    }

    @Test func aFailedOrCancelledDownloadLeavesNothing() async throws {
        let bench = try Bench(), edits = bench.launch()
        let file = try await bench.system.seed("a", "content")
        await bench.system.inject(.init(.read, .interrupted, skipping: 1))
        await expect(FileSystemError.Code.interrupted) { _ = try await edits.open(file) }
        #expect(try bench.files().isEmpty)
        await bench.system.hold(.read)
        let opening = Task { try await edits.open(file) }
        await bench.system.waitUntilHeld(.read)
        opening.cancel()
        await #expect(throws: CancellationError.self) { _ = try await opening.value }
        await bench.system.release(.read)
        #expect(try bench.files().isEmpty)
        #expect(try await edits.edits().isEmpty)
    }

    @Test func progressAndUpdatesAreReported() async throws {
        let bench = try Bench(), edits = bench.launch()
        let file = try await bench.system.seed("a", "content")
        let steps = Steps()
        let edit = try await edits.open(file) { steps.add($0, $1) }
        #expect(steps.all == [[7, 7]])
        var updates = try await edits.updates().makeAsyncIterator()
        #expect(await updates.next()?.map(\.state) == [.clean])
        try type("mine", into: edit)
        try await edits.noteChange(edit.id)
        #expect(await updates.next()?.map(\.state) == [.dirty])
        await bench.system.hold(.commit)
        let upload = Task { try await edits.upload(edit.id) { steps.add($0, $1) } }
        await bench.system.waitUntilHeld(.commit)
        #expect(await updates.next()?.map(\.state) == [.uploading])
        #expect(steps.all.last == [4, 4])
        await bench.system.release(.commit)
        _ = try await upload.value
        #expect(await updates.next()?.map(\.state) == [.clean])
    }
}

private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [[Int64?]] = []
    func add(_ done: Int64, _ total: Int64?) { lock.withLock { steps.append([done, total]) } }
    var all: [[Int64?]] { lock.withLock { steps } }
}

/// The three ways an edit could be lost: a crash, an upload that fails, and someone else's change
@Suite(.timeLimit(.minutes(5))) struct UnsentChangesTests {
    @Test func theySurviveACrash() async throws {
        let bench = try Bench()
        let edit = try await bench.launch().open(try await bench.system.seed("a", "one"))
        // Saved while nothing was running, so nobody noted it
        try type("mine", into: edit)
        let edits = bench.launch()
        let found = try #require(try await edits.edits().first)
        #expect(found.id == edit.id && found.state == .dirty)
        #expect(try text(found) == "mine")
        #expect(try await edits.upload(found.id).state == .clean)
        #expect(await bench.system.text("a") == "mine")
    }

    @Test(arguments: [InMemoryFileSystem.Operation.openWrite, .write, .commit])
    func theySurviveACrashDuringTheUpload(_ moment: InMemoryFileSystem.Operation) async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        await bench.system.hold(moment)
        let upload = Task { try await edits.upload(edit.id) }
        await bench.system.waitUntilHeld(moment)
        let after = try bench.crash()
        upload.cancel()
        await bench.system.release(moment)
        _ = try? await upload.value

        let found = try #require(try await after.edits().first)
        #expect(found.state == .dirty)
        #expect(try text(found) == "mine")
        #expect(try await after.upload(found.id).state == .clean)
        #expect(await bench.system.text("a") == "mine")
    }

    /// The content arrived, and the app was gone before it knew
    @Test(arguments: servers) func anUploadThatArrivedBeforeTheCrashIsNoConflict(_ name: String, _ profile: InMemoryFileSystem.Profile) async throws {
        let bench = try Bench(profile), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        await bench.system.hold(.commit)
        let upload = Task { try await edits.upload(edit.id) }
        await bench.system.waitUntilHeld(.commit)
        let after = try bench.crash()
        await bench.system.release(.commit)
        #expect(try await upload.value.state == .clean)

        // Edited further before the first upload after the crash
        let found = try #require(try await after.edits().first)
        #expect(found.state == .dirty)
        try type("mine, and more", into: found)
        #expect(try await after.upload(found.id).state == .clean)
        #expect(await bench.system.text("a") == "mine, and more")
    }

    @Test func theySurviveAFailedUploadAndARestart() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        for (operation, code) in [(InMemoryFileSystem.Operation.openWrite, FileSystemError.Code.permissionDenied),
                                  (.write, .interrupted), (.commit, .quotaExceeded), (.stat, .offline)] {
            await bench.system.inject(.init(operation, code))
            let failed = try await edits.upload(edit.id)
            #expect(failure(failed)?.code == code)
            #expect(failure(failed)?.mayHaveArrived == false)
            #expect(try text(edit) == "mine")
            #expect(await bench.system.text("a") == "one")
            #expect(await bench.system.unfinishedUploads == 0)
            await expect(RemoteEditsError.Kind.unsent) { try await edits.close(edit.id) }
        }
        let later = bench.launch()
        let found = try #require(try await later.edits().first)
        #expect(failure(found)?.code == .offline)
        #expect(try await later.upload(found.id).state == .clean)
        #expect(await bench.system.text("a") == "mine")
    }

    @Test(arguments: servers) func theySurviveAChangeOnTheServer(_ name: String, _ profile: InMemoryFileSystem.Profile) async throws {
        let bench = try Bench(profile), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        try await bench.system.seed("a", "their longer edit")
        let refused = try await edits.upload(edit.id)
        #expect(conflict(refused)?.kind == .changed)
        #expect(conflict(refused)?.size == 17)
        #expect(try text(edit) == "mine")
        #expect(await bench.system.text("a") == "their longer edit")
        await expect(RemoteEditsError.Kind.unsent) { try await edits.close(edit.id) }
        // Still a conflict at the next launch, and after saving again
        let later = bench.launch()
        #expect(conflict(try await later.edits().first)?.kind == .changed)
        try type("mine again", into: edit)
        #expect(conflict(try await later.noteChange(edit.id))?.kind == .changed)
        // The user decides
        #expect(try await later.overwrite(edit.id).state == .clean)
        #expect(await bench.system.text("a") == "mine again")
    }

    @Test func aChangeDuringTheUploadIsAConflict() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        await bench.system.hold(.commit)
        let upload = Task { try await edits.upload(edit.id) }
        await bench.system.waitUntilHeld(.commit)
        try await bench.system.seed("a", "theirs")
        await bench.system.release(.commit)
        #expect(conflict(try await upload.value)?.kind == .changed)
        #expect(await bench.system.text("a") == "theirs")
        #expect(await bench.system.unfinishedUploads == 0)
        #expect(try text(edit) == "mine")
    }

    @Test func aLostAnswerIsLookedInto() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        await bench.system.inject(.init(.commit, .timedOut, moment: .after))
        #expect(try await edits.upload(edit.id).state == .clean)
        #expect(await bench.count(.commit) == 1)

        // The server does not answer that question either
        try type("mine 2", into: edit)
        await bench.system.inject(.init(.commit, .timedOut, moment: .after))
        await bench.system.inject(.init(.stat, .offline, skipping: 1))
        let unsure = try await edits.upload(edit.id)
        #expect(failure(unsure)?.mayHaveArrived == true)
        #expect(try await edits.upload(edit.id).state == .clean)
        #expect(await bench.count(.commit) == 2)
        #expect(await bench.system.text("a") == "mine 2")
    }

    /// Undone here, but the server may hold what was undone
    @Test func goingBackAfterALostAnswerIsStillAChange() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        await bench.system.inject(.init(.commit, .timedOut, moment: .after))
        await bench.system.inject(.init(.stat, .offline, skipping: 1))
        #expect(failure(try await edits.upload(edit.id))?.mayHaveArrived == true)
        try type("one", into: edit)
        #expect(try await edits.noteChange(edit.id).hasUnsentChanges)
        await expect(RemoteEditsError.Kind.unsent) { try await edits.close(edit.id) }
        #expect(try await edits.upload(edit.id).state == .clean)
        #expect(await bench.system.text("a") == "one")
    }

    @Test func savingDuringTheUploadIsSentNextTime() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("first", into: edit)
        await bench.system.hold(.write)
        let upload = Task { try await edits.upload(edit.id) }
        await bench.system.waitUntilHeld(.write)
        try type("second", into: edit)
        #expect(try await edits.noteChange(edit.id).state == .uploading)
        await expect(RemoteEditsError.Kind.busy) { _ = try await edits.upload(edit.id) }
        await expect(RemoteEditsError.Kind.busy) { try await edits.close(edit.id) }
        await expect(RemoteEditsError.Kind.busy) { try await edits.discard(edit.id) }
        await bench.system.release(.write)
        #expect(try await upload.value.state == .dirty)
        #expect(await bench.system.text("a") == "first")
        #expect(try await edits.upload(edit.id).state == .clean)
        #expect(await bench.system.text("a") == "second")
    }

    @Test func aCancelledUploadChangesNothing() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        await bench.system.hold(.write)
        let upload = Task { try await edits.upload(edit.id) }
        await bench.system.waitUntilHeld(.write)
        upload.cancel()
        await #expect(throws: CancellationError.self) { _ = try await upload.value }
        await bench.system.release(.write)
        #expect(try await edits.edits().map(\.state) == [.dirty])
        #expect(await bench.system.unfinishedUploads == 0)
        #expect(await bench.system.text("a") == "one")

        // The server could not be told: that is said
        await bench.system.hold(.write)
        await bench.system.inject(.init(.abort, .offline))
        let second = Task { try await edits.upload(edit.id) }
        await bench.system.waitUntilHeld(.write)
        second.cancel()
        #expect(failure(try await second.value)?.mayHaveLeftovers == true)
        await bench.system.release(.write)
        #expect(try text(edit) == "mine")
    }
}

@Suite(.timeLimit(.minutes(5))) struct EditConflictTests {
    /// Opened, changed here and changed there
    private func conflicted(_ bench: Bench, _ edits: RemoteEdits) async throws -> RemoteEdit {
        let edit = try await edits.open(try await bench.system.seed("docs/a.txt", "one"))
        try type("mine", into: edit)
        try await bench.system.seed("docs/a.txt", "theirs")
        let refused = try await edits.upload(edit.id)
        #expect(conflict(refused)?.kind == .changed)
        return refused
    }

    @Test func overwritingStopsAtAThirdVersion() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await conflicted(bench, edits)
        try await bench.system.seed("docs/a.txt", "theirs, once more")
        #expect(conflict(try await edits.overwrite(edit.id))?.size == 17)
        #expect(await bench.system.text("docs/a.txt") == "theirs, once more")
        #expect(try await edits.overwrite(edit.id).state == .clean)
        #expect(await bench.system.text("docs/a.txt") == "mine")
        await expect(RemoteEditsError.Kind.noConflict) { _ = try await edits.overwrite(edit.id) }
    }

    @Test func theUserCanKeepBoth() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await conflicted(bench, edits)
        try await bench.system.seed("docs/b.txt", "taken")
        let refused = try await edits.uploadCopy(edit.id, named: try #require(RemoteName("b.txt")))
        #expect(failure(refused)?.code == .alreadyExists)
        #expect(await bench.system.text("docs/b.txt") == "taken")
        let copy = try await edits.uploadCopy(edit.id, named: try #require(RemoteName("c.txt")))
        #expect(copy.state == .clean)
        #expect(copy.location == bench.system.location("docs/c.txt"))
        #expect(await bench.system.text("docs/a.txt") == "theirs")
        // From now on the edit is about the new file
        try type("mine 2", into: copy)
        #expect(try await edits.upload(edit.id).state == .clean)
        #expect(await bench.system.text("docs/c.txt") == "mine 2")
        #expect(await bench.system.text("docs/a.txt") == "theirs")
    }

    @Test func aCopyWhoseAnswerWasLostIsNotMadeTwice() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await conflicted(bench, edits), name = try #require(RemoteName("c.txt"))
        await bench.system.inject(.init(.commit, .timedOut, moment: .after))
        await bench.system.inject(.init(.stat, .offline))
        #expect(failure(try await edits.uploadCopy(edit.id, named: name))?.mayHaveArrived == true)
        let copy = try await bench.launch().uploadCopy(edit.id, named: name)
        #expect(copy.state == .clean)
        #expect(await bench.system.text("docs/c.txt") == "mine")
    }

    @Test func theUserCanTakeTheirs() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await conflicted(bench, edits)
        // Not before their version is here
        await bench.system.inject(.init(.read, .interrupted))
        await expect(FileSystemError.Code.interrupted) { _ = try await edits.takeServerVersion(edit.id) }
        #expect(try text(edit) == "mine")
        #expect(try await edits.takeServerVersion(edit.id).state == .clean)
        #expect(try text(edit) == "theirs")
        #expect(await bench.system.text("docs/a.txt") == "theirs")
        try await edits.close(edit.id)
    }

    @Test(arguments: servers) func aRemovedFileIsNotBroughtBackUnasked(_ name: String, _ profile: InMemoryFileSystem.Profile) async throws {
        let bench = try Bench(profile), edits = bench.launch()
        try await bench.system.seed("docs/beside")
        try await bench.system.seed("docs/a.txt", "one")
        let edit = try await edits.open(bench.system.location("docs/a.txt"))
        try type("mine", into: edit)
        try await bench.system.removeExternally("docs/a.txt")
        #expect(conflict(try await edits.upload(edit.id))?.kind == .removed)
        #expect(await bench.system.text("docs/a.txt") == nil)
        // Someone puts another file there just before the user decides
        try await bench.system.seed("docs/a.txt", "new one")
        #expect(conflict(try await edits.overwrite(edit.id))?.kind == .changed)
        #expect(await bench.system.text("docs/a.txt") == "new one")
        #expect(try await edits.overwrite(edit.id).state == .clean)
        #expect(await bench.system.text("docs/a.txt") == "mine")
    }

    /// Size and date are the same, and the content is not
    @Test func aWeakVersionIsNotBelieved() async throws {
        let bench = try Bench(.sftp), date = Date(timeIntervalSinceReferenceDate: 5000)
        func put(_ text: String) async throws -> FileEntry {
            let writer = try await bench.system.write(bench.system.location("a"), options: WriteOptions(disposition: .replace(expecting: nil), modified: date))
            try await writer.write(Data(text.utf8))
            return try await writer.commit()
        }
        let first = try await put("one"), edits = bench.launch()
        let edit = try await edits.open(first.location)
        try type("mine", into: edit)
        #expect(try await put("two").version == first.version)
        #expect(conflict(try await edits.upload(edit.id))?.kind == .changed)
        #expect(await bench.system.text("a") == "two")

        // Too large to read again: the user is told that nobody knows
        let careful = bench.launch(comparisonLimit: 2)
        try type("mine", into: try await careful.takeServerVersion(edit.id))
        #expect(try await put("six").version == first.version)
        #expect(conflict(try await careful.upload(edit.id))?.kind == .possiblyChanged)
        #expect(await bench.system.text("a") == "six")
        #expect(try await careful.overwrite(edit.id).state == .clean)
        #expect(await bench.system.text("a") == "mine")
    }

    /// The date alone moved, for example after a restore from a backup
    @Test func theSameContentUnderANewVersionIsNoConflict() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        try await bench.system.seed("a", "one")
        #expect(try await edits.upload(edit.id).state == .clean)
        #expect(await bench.system.text("a") == "mine")
    }
}

@Suite(.timeLimit(.minutes(5))) struct EditStorageTests {
    @Test func discardIsTheOnlyWayToLoseChanges() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        // Nobody noted the change
        await expect(RemoteEditsError.Kind.unsent) { try await edits.close(edit.id) }
        #expect(try await edits.edits().map(\.state) == [.dirty])
        try await edits.discard(edit.id)
        #expect(try await edits.edits().isEmpty)
        #expect(try bench.files().isEmpty)
        #expect(await bench.system.text("a") == "one")
        await expect(RemoteEditsError.Kind.unknownEdit) { try await edits.close(edit.id) }
        await expect(RemoteEditsError.Kind.unknownEdit) { _ = try await edits.upload(edit.id) }
    }

    @Test func aFileSavedBesideTheCopyIsNotRemoved() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a.txt", "one"))
        let other = edit.folderToWatch.appendingPathComponent("export.pdf")
        try Data("work".utf8).write(to: other)
        for lock in [".~lock.a.txt#", "~$a.txt"] { try Data().write(to: edit.folderToWatch.appendingPathComponent(lock)) }
        await expect(RemoteEditsError.Kind.otherFiles) { try await edits.close(edit.id) }
        #expect(try await edits.otherFiles(edit.id) == ["export.pdf"])
        #expect(FileManager.default.fileExists(atPath: other.path))
        try FileManager.default.removeItem(at: other)
        try await edits.close(edit.id)
    }

    @Test func aCopyThatIsGoneOrALinkIsNotSent() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("a", "one"))
        try FileManager.default.removeItem(at: edit.fileURL)
        #expect(failure(try await edits.noteChange(edit.id)) != nil)
        #expect(failure(try await edits.upload(edit.id)) != nil)
        await expect(RemoteEditsError.Kind.missingCopy) { try await edits.close(edit.id) }
        #expect(failure(try await bench.launch().edits().first) != nil)

        let secret = bench.base.appendingPathComponent("secret")
        try Data("private".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(at: edit.fileURL, withDestinationURL: secret)
        await expect(RemoteEditsError.Kind.storage) { _ = try await edits.upload(edit.id) }
        #expect(await bench.system.text("a") == "one")
        try await edits.discard(edit.id)
        #expect(FileManager.default.fileExists(atPath: secret.path))
    }

    @Test func anUnreadableManifestKeepsItsFiles() async throws {
        let bench = try Bench()
        let edit = try await bench.launch().open(try await bench.system.seed("a", "one"))
        try type("mine", into: edit)
        let folder = edit.folderToWatch.deletingLastPathComponent()
        try Data("{".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        let edits = bench.launch()
        #expect(try await edits.edits().isEmpty)
        let problems = try await edits.takeProblems()
        #expect(problems.map(\.kind) == [.damaged])
        #expect(problems.first?.technicalDescription.contains(folder.path) == true)
        #expect(try await edits.takeProblems().isEmpty)
        #expect(try text(edit) == "mine")
    }

    @Test func whatACrashLeftHalfDoneIsCleanedUp() async throws {
        let bench = try Bench(), edits = bench.launch()
        let file = try await bench.system.seed("a", "content"), other = try await bench.system.seed("b", "content")
        _ = try await edits.open(file)
        await bench.system.hold(.read)
        let opening = Task { try await edits.open(other) }
        await bench.system.waitUntilHeld(.read)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bench.directory.path).count == 2)
        // The first process is gone without a word
        #expect(try await bench.launch().edits().map(\.location) == [file])
        #expect(try FileManager.default.contentsOfDirectory(atPath: bench.directory.path).count == 1)
        opening.cancel()
        _ = try? await opening.value
        await bench.system.release(.read)
    }

    @Test func withoutPermissionNothingIsSentAndNothingIsLost() async throws {
        let bench = try Bench(), edits = bench.launch()
        let file = try await bench.system.seed("a", "one")
        let edit = try await edits.open(file)
        try type("mine", into: edit)
        // What was sent could not be noted, so it is not sent
        try await FaultFixture.withReadOnly(edit.folderToWatch.deletingLastPathComponent()) {
            let refused = try await edits.upload(edit.id)
            #expect(failure(refused) != nil)
        }
        #expect(await bench.count(.openWrite) == 0)
        #expect(try text(edit) == "mine")
        try await FaultFixture.withUnreadable(bench.directory) {
            let later = bench.launch()
            await expect(RemoteEditsError.Kind.storage) { _ = try await later.edits() }
            await expect(RemoteEditsError.Kind.storage) { _ = try await later.open(file) }
        }
        #expect(try await edits.upload(edit.id).state == .clean)
        #expect(await bench.system.text("a") == "mine")
    }

    @Test func aFullDiskKeepsTheEditAndAnEjectedOneIsReported() async throws {
        let volume = try ScratchVolume(sizeMB: 8)
        let system = InMemoryFileSystem(.webDAV)
        let edits = RemoteEdits(directory: volume.url.appendingPathComponent("Edits"), resolver: Resolver(system: system))
        let edit = try await edits.open(try await system.seed("a", "one"))
        try type("mine", into: edit)
        let large = try await system.seed("large", String(repeating: "x", count: 9 << 20))
        await expect(RemoteEditsError.Kind.storage) { _ = try await edits.open(large) }
        #expect(try await edits.edits().map(\.id) == [edit.id])
        #expect(try text(edit) == "mine")
        #expect(try await edits.upload(edit.id).state == .clean)

        try type("mine 2", into: edit)
        try volume.eject()
        #expect(failure(try await edits.noteChange(edit.id)) != nil)
        #expect(failure(try await edits.upload(edit.id)) != nil)
        #expect(await system.text("a") == "mine")
    }

    @Test func messagesSayWhichFile() async throws {
        let bench = try Bench(), edits = bench.launch()
        let edit = try await edits.open(try await bench.system.seed("report.txt", "one"))
        try type("mine", into: edit)
        do {
            try await edits.close(edit.id)
            Issue.record("It has changes")
        } catch let error as RemoteEditsError {
            #expect(error.technicalDescription == "“report.txt” has changes that are not on the server.")
            #expect((error as any Error).localizedDescription == error.localizedDescription)
        }
    }
}
