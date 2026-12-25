import AppKit
import NSpaceContracts
import NSpaceTestSupport
import RemoteEdits
import Testing
@testable import NSpaceApp

/// `eventually`, for conditions of the main actor
@MainActor
private func reaches(_ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ condition: @MainActor () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(60)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record(what, sourceLocation: sourceLocation)
}

/// A server, and the folder of the copies, which outlives the app
@MainActor
private final class Bench {
    let system: InMemoryFileSystem
    let dir: URL
    var directory: URL { dir.appendingPathComponent("Edits") }
    var opened: [URL] = []
    var attention = 0
    var sent = 0
    private var running: [RemoteEditing] = []

    init(_ profile: InMemoryFileSystem.Profile = .webDAV) throws {
        system = InMemoryFileSystem(profile)
        dir = try FaultFixture.tempDir("nspace-remote-editing")
    }

    /// The app, started for the first time or once more
    func launch(settle: Duration = .milliseconds(50), keepClean: TimeInterval = 1000, places: Places? = nil) -> RemoteEditing {
        var timing = RemoteEditing.Timing()
        timing.settle = settle
        timing.quitUpload = .milliseconds(300)
        timing.stop = .seconds(2)
        timing.keepClean = keepClean
        let editing = RemoteEditing(directory: directory, fileSystems: places ?? Places(system), timing: timing)
        editing.opener = { [unowned self] url, _ in opened.append(url) }
        editing.onAttention = { [unowned self] in attention += 1 }
        editing.onSent = { [unowned self] _ in sent += 1 }
        running.append(editing)
        return editing
    }

    /// Opens a file and returns it as the panel shows it
    func open(_ path: String, _ text: String, in editing: RemoteEditing) async throws -> RemoteEdit {
        editing.open([try await system.seed(path, text)])
        await reaches("opened") { editing.downloads.isEmpty && !editing.list.isEmpty }
        return try #require(editing.list.first { $0.location == system.location(path) })
    }

    func commits() async -> Int { await system.log.filter { $0 == .commit }.count }

    func close() { FaultFixture.remove(dir) }
}

/// Saves as most apps do: a new file put in place of the old one
private func save(_ text: String, _ edit: RemoteEdit) throws { try Data(text.utf8).write(to: edit.fileURL, options: .atomic) }
private func text(_ edit: RemoteEdit) -> String? { try? String(contentsOf: edit.fileURL, encoding: .utf8) }

@MainActor private func state(_ edit: RemoteEdit, _ editing: RemoteEditing) -> RemoteEditState? { editing.list.first { $0.id == edit.id }?.state }
@MainActor private func isConflict(_ edit: RemoteEdit, _ editing: RemoteEditing) -> Bool {
    if case .conflict = state(edit, editing) { !editing.isTransferring(edit.id) } else { false }
}
@MainActor private func isFailed(_ edit: RemoteEdit, _ editing: RemoteEditing) -> Bool {
    if case .failed = state(edit, editing) { !editing.isTransferring(edit.id) } else { false }
}
@MainActor private func isClean(_ edit: RemoteEdit, _ editing: RemoteEditing) -> Bool { state(edit, editing) == .clean && !editing.isTransferring(edit.id) }

@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct RemoteEditingTests {
    private func with(_ profile: InMemoryFileSystem.Profile = .webDAV, _ body: @MainActor (Bench) async throws -> Void) async throws {
        let bench = try Bench(profile)
        defer { bench.close() }
        try await body(bench)
    }

    // MARK: Opening

    @Test func aFileIsDownloadedMarkedAndOpened() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("docs/run.command", "echo", in: editing)
            #expect(bench.opened == [edit.fileURL])
            #expect(text(edit) == "echo")
            #expect(getxattr(edit.fileURL.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0)
            // Not a program on this Mac, whatever it was on the server
            #expect(!FileManager.default.isExecutableFile(atPath: edit.fileURL.path))
            #expect(edit.fileURL.path.hasPrefix(bench.directory.path + "/"))
            #expect(bench.attention == 0)
            // Once more: the same copy
            editing.open(edit)
            await reaches("opened again") { bench.opened.count == 2 && editing.downloads.isEmpty }
            #expect(editing.list.count == 1)
        }
    }

    @Test func aDownloadCanBeCancelledAndAFailedOneTriedAgain() async throws {
        try await with { bench in
            let editing = bench.launch()
            let file = try await bench.system.seed("a", "content")
            await bench.system.hold(.read)
            editing.open([file, file])
            #expect(editing.downloads.count == 1, "one file is downloaded once")
            await bench.system.waitUntilHeld(.read)
            editing.cancel(editing.downloads[0])
            #expect(editing.downloads.isEmpty)
            await bench.system.release(.read)
            #expect(try await editing.edits.edits().isEmpty)
            #expect(bench.opened.isEmpty && bench.attention == 0)

            await bench.system.setOnline(false)
            editing.open([file])
            await reaches("failed") { editing.downloads.first?.failure != nil }
            #expect(editing.downloads.first?.failure == L10n.t("remote.error.offline"))
            #expect(bench.attention == 1)
            await bench.system.setOnline(true)
            editing.retry(editing.downloads[0])
            await reaches("opened") { bench.opened.count == 1 && editing.downloads.isEmpty }
        }
    }

    @Test func manyFilesComeAFewAtATime() async throws {
        try await with { bench in
            let editing = bench.launch()
            var files: [FileLocation] = []
            for name in 0..<8 { files.append(try await bench.system.seed("f\(name)", "x")) }
            editing.open(files)
            await reaches("all opened") { bench.opened.count == 8 && editing.downloads.isEmpty }
            #expect(editing.list.count == 8)
        }
    }

    // MARK: Saves. Noticed by the real watcher of the folder

    @Test func aSaveIsSent() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("a.txt", "one", in: editing)
            for round in ["two", "three"] {
                try save(round, edit)
                await reaches("sent") { await bench.system.text("a.txt") == round && isClean(edit, editing) }
            }
            #expect(bench.sent == 2 && bench.attention == 0)
            // In place, without a new file
            let handle = try FileHandle(forWritingTo: edit.fileURL)
            try handle.write(contentsOf: Data("four!".utf8))
            try handle.close()
            await reaches("sent") { await bench.system.text("a.txt") == "four!" && isClean(edit, editing) }
        }
    }

    @Test func anAppThatDeletesAndMakesTheFileAnewIsUnderstood() async throws {
        try await with { bench in
            let editing = bench.launch(settle: .milliseconds(400))
            let edit = try await bench.open("a.txt", "one", in: editing)
            try FileManager.default.removeItem(at: edit.fileURL)
            await editing.changed(edit.id)
            try save("two", edit)
            await reaches("sent") { await bench.system.text("a.txt") == "two" && isClean(edit, editing) }
            // By way of a backup file with another name
            let backup = edit.folderToWatch.appendingPathComponent("a.txt~")
            try FileManager.default.moveItem(at: edit.fileURL, to: backup)
            try save("three", edit)
            try FileManager.default.removeItem(at: backup)
            await reaches("sent") { await bench.system.text("a.txt") == "three" && isClean(edit, editing) }
            #expect(bench.attention == 0)
        }
    }

    @Test func twoQuickSavesGoAsTheLastOne() async throws {
        try await with { bench in
            let editing = bench.launch(settle: .milliseconds(500))
            let edit = try await bench.open("a.txt", "one", in: editing)
            try save("half", edit)
            await editing.changed(edit.id)
            try save("whole", edit)
            await editing.changed(edit.id)
            await reaches("sent") { await bench.system.text("a.txt") == "whole" && isClean(edit, editing) }
            #expect(await bench.commits() == 1)
        }
    }

    @Test func aSaveDuringTheUploadIsSentAfterIt() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("a.txt", "one", in: editing)
            await bench.system.hold(.write)
            try save("first", edit)
            await bench.system.waitUntilHeld(.write)
            try save("second", edit)
            await bench.system.release(.write)
            await reaches("sent") { await bench.system.text("a.txt") == "second" && isClean(edit, editing) }
            #expect(await bench.commits() == 2)
            #expect(await bench.system.unfinishedUploads == 0)
        }
    }

    @Test func aCopyThatBecameEmptyWaitsForTheUser() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("a.txt", "one", in: editing)
            try save("", edit)
            await reaches("held") { editing.held.contains(edit.id) }
            #expect(bench.attention == 1)
            #expect(await bench.system.text("a.txt") == "one")
            await editing.send(edit.id).value
            #expect(await bench.system.text("a.txt") == "")
            #expect(editing.held.isEmpty)
        }
    }

    // MARK: Trouble

    @Test func aChangedFileOnTheServerIsNeverReplacedUnasked() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("a.txt", "one", in: editing)
            _ = try await bench.system.seed("a.txt", "theirs")
            try save("mine", edit)
            await reaches("conflict") { isConflict(edit, editing) }
            await reaches("told") { bench.attention == 1 }
            // Saving again is no answer
            try save("mine 2", edit)
            await editing.changed(edit.id)
            #expect(!editing.isAboutToSend(edit.id))
            #expect(isConflict(edit, editing))
            #expect(await bench.system.text("a.txt") == "theirs")

            // Both
            await editing.send(edit.id, .copy(try #require(RemoteName("b.txt")))).value
            #expect(isClean(edit, editing))
            #expect(await bench.system.text("b.txt") == "mine 2")
            #expect(await bench.system.text("a.txt") == "theirs")

            // Mine
            _ = try await bench.system.seed("b.txt", "theirs too")
            try save("mine 3", edit)
            await reaches("conflict") { isConflict(edit, editing) }
            await editing.send(edit.id, .overwrite).value
            #expect(await bench.system.text("b.txt") == "mine 3")

            // Theirs
            _ = try await bench.system.seed("b.txt", "theirs at last")
            try save("mine 4", edit)
            await reaches("conflict") { isConflict(edit, editing) }
            await editing.send(edit.id, .takeServerVersion).value
            #expect(isClean(edit, editing))
            #expect(text(edit) == "theirs at last")
            #expect(await bench.system.text("b.txt") == "theirs at last")
        }
    }

    @Test func aTakenNameKeepsBothFiles() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("a.txt", "one", in: editing)
            _ = try await bench.system.seed("a.txt", "theirs")
            _ = try await bench.system.seed("b.txt", "taken")
            try save("mine", edit)
            await reaches("conflict") { isConflict(edit, editing) }
            await editing.send(edit.id, .copy(try #require(RemoteName("b.txt")))).value
            #expect(isFailed(edit, editing))
            // And the conflict is still one
            await editing.send(edit.id).value
            #expect(isConflict(edit, editing))
            #expect(await bench.system.text("a.txt") == "theirs")
            #expect(await bench.system.text("b.txt") == "taken")
            #expect(text(edit) == "mine")
        }
    }

    @Test func aLostAnswerIsNoConflictAndNoSecondUpload() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("a.txt", "one", in: editing)
            await bench.system.inject(.init(.commit, .timedOut, moment: .after))
            try save("mine", edit)
            await reaches("sent") { isClean(edit, editing) && bench.sent == 1 }
            #expect(await bench.commits() == 1)
            // And when the server cannot be asked either
            await bench.system.inject(.init(.commit, .timedOut, moment: .after))
            await bench.system.inject(.init(.stat, .offline, skipping: 1))
            try save("mine 2", edit)
            await reaches("unsure") { isFailed(edit, editing) }
            let row = try #require(editing.list.first)
            #expect(RemoteEditsPanelController.text(row).isTrouble)
            await editing.send(edit.id).value
            #expect(isClean(edit, editing))
            #expect(await bench.commits() == 2)
            #expect(await bench.system.text("a.txt") == "mine 2")
        }
    }

    @Test func aLostConnectionKeepsTheChangesUntilTheNextTry() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("a.txt", "one", in: editing)
            await bench.system.setOnline(false)
            try save("mine", edit)
            await reaches("failed") { isFailed(edit, editing) }
            await reaches("told") { bench.attention == 1 }
            // Another event in the folder, without a save, is no reason to try again
            let asked = await bench.system.log.count
            try Data().write(to: edit.folderToWatch.appendingPathComponent(".lock"))
            await editing.changed(edit.id)
            #expect(!editing.isAboutToSend(edit.id))
            #expect(await bench.system.log.count == asked)
            await bench.system.setOnline(true)
            // The copy opens without the server too, with the changes in it
            editing.open(edit)
            await reaches("opened") { bench.opened.count == 2 }
            #expect(text(edit) == "mine")
            try save("mine 2", edit)
            await reaches("sent") { await bench.system.text("a.txt") == "mine 2" && isClean(edit, editing) }
        }
    }

    // MARK: The next launch

    @Test func whatACrashLeftIsShownAndNotSentUnasked() async throws {
        try await with { bench in
            let first = bench.launch(settle: .seconds(3600))
            let edit = try await bench.open("a.txt", "one", in: first)
            try save("mine", edit)

            let editing = bench.launch()
            await editing.start()
            #expect(bench.attention >= 1)
            #expect(state(edit, editing) == .dirty)
            await editing.checkAll()
            #expect(!editing.isAboutToSend(edit.id))
            #expect(await bench.commits() == 0)
            await editing.send(edit.id).value
            #expect(await bench.system.text("a.txt") == "mine")
        }
    }

    @Test func aRemovedConnectionKeepsTheChangesAndSaysSo() async throws {
        try await with { bench in
            let edit = try await bench.open("a.txt", "one", in: bench.launch(settle: .seconds(3600)))
            try save("mine", edit)
            let editing = bench.launch(places: Places())
            await editing.start()
            #expect(editing.unsent(on: bench.system.connection.value).map(\.id) == [edit.id])
            await editing.send(edit.id).value
            #expect(isFailed(edit, editing))
            let row = try #require(editing.list.first)
            #expect(RemoteEditsPanelController.text(row).text == L10n.t("edits.state.noConnection"))
            #expect(RemoteEditsPanelController.server(of: edit.location) == L10n.t("edits.server.removed"))
            #expect(text(edit) == "mine")
            #expect(await bench.system.text("a.txt") == "one")
        }
    }

    @Test func onlyCopiesWithoutChangesAreClearedAway() async throws {
        try await with { bench in
            let first = bench.launch(settle: .seconds(3600))
            let changed = try await bench.open("a.txt", "one", in: first), same = try await bench.open("b.txt", "two", in: first)
            let gone = try await bench.open("c.txt", "three", in: first)
            try save("mine", changed)
            try FileManager.default.removeItem(at: gone.fileURL)
            let second = bench.launch()
            await second.start()
            #expect(Set(second.list.map(\.id)) == [changed.id, same.id], "used a moment ago")
            // An app still has it open
            let lock = same.folderToWatch.appendingPathComponent(".b.txt.swp")
            try Data().write(to: lock)
            let third = bench.launch(keepClean: -1000)
            await third.start()
            #expect(Set(third.list.map(\.id)) == [changed.id, same.id])
            try FileManager.default.removeItem(at: lock)
            let editing = bench.launch(keepClean: -1000)
            await editing.start()
            #expect(editing.list.map(\.id) == [changed.id])
            #expect(text(changed) == "mine")
            #expect(text(same) == nil)
        }
    }

    // MARK: Quitting

    @Test func quittingAsksAboutUnsentChangesAndKeepsThem() async throws {
        try await with { bench in
            let editing = bench.launch(settle: .seconds(3600))
            #expect(!editing.hasQuestionsAtQuit)
            let edit = try await bench.open("a.txt", "one", in: editing)
            #expect(editing.hasQuestionsAtQuit)
            #expect(await editing.mayQuit { _ in Issue.record("nothing to ask"); return .stay })
        }
        try await with { bench in
            let editing = bench.launch(settle: .seconds(3600))
            let edit = try await bench.open("a.txt", "one", in: editing)
            // Saved a moment before, and not noticed yet
            try save("mine", edit)
            var asked: [[UUID]] = []
            #expect(await !editing.mayQuit { asked.append($0.map(\.id)); return .stay })
            #expect(asked == [[edit.id]])
            #expect(bench.attention >= 1)
            #expect(await editing.mayQuit { _ in .keep })
            #expect(await bench.system.text("a.txt") == "one")
            #expect(text(edit) == "mine")
            let next = bench.launch()
            await next.start()
            #expect(state(edit, next) == .dirty)
        }
    }

    @Test func quittingCanSendFirst() async throws {
        try await with { bench in
            let editing = bench.launch(settle: .seconds(3600))
            let edit = try await bench.open("a.txt", "one", in: editing)
            try save("mine", edit)
            var questions = 0
            #expect(await editing.mayQuit { _ in questions += 1; return .upload })
            #expect(questions == 1)
            #expect(await bench.system.text("a.txt") == "mine")
        }
        try await with { bench in
            let editing = bench.launch(settle: .seconds(3600))
            let edit = try await bench.open("a.txt", "one", in: editing)
            _ = try await bench.system.seed("a.txt", "theirs")
            try save("mine", edit)
            var questions = 0
            // A conflict comes back as a question, and is not settled by quitting
            #expect(await editing.mayQuit { _ in questions += 1; return questions < 3 ? .upload : .keep })
            #expect(questions == 3)
            #expect(await bench.system.text("a.txt") == "theirs")
            #expect(text(edit) == "mine")
        }
    }

    @Test func aDeadServerDoesNotHoldTheApp() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("a.txt", "one", in: editing)
            await bench.system.hold(.write)
            try save("mine", edit)
            await bench.system.waitUntilHeld(.write)
            var questions: [RemoteEditState?] = []
            let started = ContinuousClock.now
            #expect(await editing.mayQuit { questions.append($0.first?.state); return questions.count == 1 ? .upload : .keep })
            #expect(ContinuousClock.now - started < .seconds(30))
            #expect(questions == [.uploading, .uploading])
            #expect(text(edit) == "mine")
            #expect(await bench.system.text("a.txt") == "one")
            await bench.system.release(.write)
            let next = bench.launch()
            await next.start()
            #expect(next.list.first?.hasUnsentChanges == true)
        }
    }

    // MARK: Letting go

    @Test func discardAlsoStopsTheUpload() async throws {
        try await with { bench in
            let editing = bench.launch()
            let edit = try await bench.open("a.txt", "one", in: editing)
            await bench.system.hold(.write)
            try save("mine", edit)
            await bench.system.waitUntilHeld(.write)
            await editing.discard(edit.id)
            await bench.system.release(.write)
            #expect(try await editing.edits.edits().isEmpty)
            #expect(text(edit) == nil)
            #expect(await bench.system.text("a.txt") == "one")
        }
    }

    // MARK: The panel

    @Test func everythingInThePanelHasAName() async throws {
        try await with { bench in
            let editing = bench.launch(settle: .seconds(3600))
            let panel = RemoteEditsPanelController(editing)
            editing.onAttention = nil
            _ = try await bench.open("a.txt", "one", in: editing)
            let problems = AccessibilityAudit.problems(in: panel.window)
            #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
        }
    }

    @Test func thePanelTellsTheStateAndOffersTheWayOn() async throws {
        try await with { bench in
            let editing = bench.launch(settle: .seconds(3600))
            let panel = RemoteEditsPanelController(editing)
            editing.onAttention = nil       // No window on the screen of whoever runs the tests
            let clean = try await bench.open("a.txt", "one", in: editing), edit = try await bench.open("b.txt", "two", in: editing)
            #expect(panel.rows.count == 2)
            try save("mine", edit)
            await editing.changed(edit.id)
            await reaches("shown") { panel.rows.first?.id == edit.id }
            @MainActor func shown(_ id: UUID) throws -> (RemoteEditsPanelController.Primary, String) {
                let row = try #require(panel.rows.first { $0.id == id })
                return (panel.primary(of: row), panel.state(of: row).text)
            }
            #expect(try shown(edit.id) == (.upload, L10n.t("edits.state.dirty")))
            #expect(try shown(clean.id) == (.open, L10n.t("edits.state.clean")))
            panel.select(clean.id)
            #expect(panel.removeButton.title == L10n.t("edits.remove"))
            panel.select(edit.id)
            #expect(panel.removeButton.title == L10n.t("edits.discard"))
            _ = try await bench.system.seed("b.txt", "theirs")
            await editing.send(edit.id).value
            await reaches("shown") { panel.rows.first.map { panel.primary(of: $0) } == .resolve }
            var shownFile: URL?
            panel.onShow = { shownFile = $0 }
            panel.select(edit.id)
            panel.showCopy(nil)
            #expect(shownFile == edit.fileURL)
            await editing.close(clean.id)
            await reaches("gone") { panel.rows.map(\.id) == [edit.id] }
        }
    }

    @Test func progressIsKnownOnlyWithASize() {
        #expect(RemoteEditsPanelController.amount(nil) == "")
        #expect(RemoteEditsPanelController.amount((0, nil)) == "")
        #expect(RemoteEditsPanelController.amount((5_000_000, nil)) == ByteCountFormatter.string(fromByteCount: 5_000_000, countStyle: .file))
        #expect(RemoteEditsPanelController.amount((1, 4)) == 0.25.formatted(.percent))
        #expect(RemoteEditsPanelController.amount((9, 4)) == 1.0.formatted(.percent))
    }

    /// Cancel is first, so Return and Escape never lose anything
    @Test func noQuestionHasADangerousDefault() async throws {
        try await with { bench in
            let editing = bench.launch(settle: .seconds(3600))
            let edit = try await bench.open("a.txt", "one", in: editing)
            _ = try await bench.system.seed("a.txt", "theirs")
            try save("mine", edit)
            await editing.send(edit.id).value
            guard case .conflict(let changed) = state(edit, editing) else { return #expect(Bool(false), "a conflict") }
            let first = RemoteEditsPanelController.conflictAlert(edit, changed)
            #expect(first.answers == [.later, .copy, .server, .mine])
            #expect(first.alert.buttons.map(\.hasDestructiveAction) == [false, false, true, true])
            try await bench.system.removeExternally("a.txt")
            await editing.send(edit.id).value
            guard case .conflict(let removed) = state(edit, editing) else { return #expect(Bool(false), "a conflict") }
            #expect(removed.kind == .removed)
            let second = RemoteEditsPanelController.conflictAlert(edit, removed)
            #expect(second.answers == [.later, .copy, .mine])
            for alert in [first.alert, second.alert, RemoteEditsPanelController.discardAlert(edit, others: ["b"]), RemoteEditsPanelController.quitAlert([edit])] {
                #expect(alert.buttons.first?.title == L10n.t("common.cancel"))
            }
            #expect(RemoteEditsPanelController.quitAnswer(.alertFirstButtonReturn) == .stay)
            #expect(RemoteEditsPanelController.quitAnswer(.abort) == .stay)
            #expect(RemoteEditsPanelController.quitAnswer(.alertThirdButtonReturn) == .keep)
        }
    }
}
