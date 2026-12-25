import AppKit
import LocalFiles
import NSpaceContracts
import NSpaceKernel
import NSpaceTestSupport
import OperationHistory
import Scheduler
import Testing
@testable import NSpaceApp
@testable import SFTP

/// This Mac's files, and any number of servers
struct Places: FileSystemResolving {
    private let servers: [ConnectionID: any FileSystemProvider]
    private let thisMac = LocalFiles()

    init(_ servers: InMemoryFileSystem...) {
        self.servers = Dictionary(uniqueKeysWithValues: servers.map { ($0.connection, $0 as any FileSystemProvider) })
    }

    init(_ server: SFTPFileSystem) { servers = [server.connection: server] }

    func provider(for location: FileLocation) async throws -> any FileSystemProvider {
        guard let connection = location.remote?.connection else { return thisMac }
        guard let server = servers[connection] else { throw FileSystemError(.notFound, at: location) }
        return server
    }
}

/// `eventually`, for a condition that has to ask an actor
@MainActor
private func reaches(_ what: Comment, _ condition: @MainActor () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(120)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record(what)
}

/// Answers every conflict in one way
private actor Answer: ConflictArbiter {
    private let decision: ConflictDecision
    private(set) var seen: [FileConflict] = []

    init(_ decision: ConflictDecision) { self.decision = decision }

    func arbitrate(operation: UUID, conflicts: [FileConflict]) async -> [FileLocation: ConflictDecision]? {
        seen += conflicts
        return Dictionary(conflicts.map { ($0.source, decision) }) { first, _ in first }
    }
}

/// A coordinator with the nodes of the app, a folder of this Mac, a clipboard of its own and a history
@MainActor
final class ServerRig {
    let dir: URL
    let mac: URL
    let kernel: OperationKernel
    let coordinator: FileOpsCoordinator
    let history: HistoryStore
    private let grid: PaneGridController
    /// What the user was asked, and what the answer will be
    var asked: [PermanentDeletion] = []
    var answer = true

    init(_ places: Places) async throws {
        dir = try FaultFixture.tempDir("nspace-server-op").resolvingSymlinksInPath()
        mac = dir.appendingPathComponent("mac")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        kernel = OperationKernel()
        await kernel.registerNodes(files: places, pauseGate: { _ in }, compression: { .normal })
        grid = PaneGridController(initialDirectory: mac)
        coordinator = FileOpsCoordinator(kernel: kernel, grid: grid)
        coordinator.ownFileSystems = places
        coordinator.pasteboard = NSPasteboard(name: .init("nspace-test-\(UUID().uuidString)"))
        history = HistoryStore(directory: dir.appendingPathComponent("support"))
        coordinator.history = history
        coordinator.confirmPermanentDeletion = { [unowned self] deletion, _ in
            asked.append(deletion)
            return answer
        }
    }

    var here: FileLocation { FileLocation(onThisMac: mac) }
    func here(_ name: String) -> FileLocation { FileLocation(onThisMac: mac.appendingPathComponent(name)) }
    func save(_ text: String, _ name: String) throws { try FaultFixture.write(Data(text.utf8), to: mac.appendingPathComponent(name)) }
    func text(_ name: String) -> String? { try? String(contentsOf: mac.appendingPathComponent(name), encoding: .utf8) }
    var names: [String] { ((try? FileManager.default.subpathsOfDirectory(atPath: mac.path)) ?? []).sorted() }

    func close() {
        coordinator.pasteboard.releaseGlobally()
        FaultFixture.remove(dir)
    }

    @discardableResult
    func run(_ spec: OperationSpec) async -> (state: RunState?, receipt: OperationReceipt?) {
        let id = await kernel.submit(spec)
        for await run in await kernel.projections() where run.id == id && run.state.isTerminal { break }
        return (await kernel.projection(id)?.state, await kernel.receipt(id))
    }

    /// Runs the command and waits until it is in the history
    func recorded(_ body: () -> Void) async throws -> HistoryGroup {
        let before = await history.groups().count
        body()
        await reaches("recorded") { await self.history.groups().count > before }
        return try #require(await history.groups().first)
    }
}

@MainActor @Suite struct ServerCommandTests {
    private func with(_ profile: InMemoryFileSystem.Profile = .full, _ body: (ServerRig, InMemoryFileSystem) async throws -> Void) async throws {
        let server = InMemoryFileSystem(profile)
        let rig = try await ServerRig(Places(server))
        defer { rig.close() }
        try await body(rig, server)
    }

    // MARK: Copy and paste, drops

    @Test func copyAndPasteGoesBothWays() async throws {
        try await with { rig, server in
            _ = try await server.seed("docs/a.txt", "far")
            rig.coordinator.copy([server.location("docs")])
            #expect(rig.coordinator.pasteboard.string(forType: .string) == nil)
            _ = try await rig.recorded { rig.coordinator.paste(into: rig.here) }
            #expect(rig.text("docs/a.txt") == "far")
            try rig.save("near", "b.txt")
            rig.coordinator.copy([rig.here("b.txt")])
            _ = try await rig.recorded { rig.coordinator.paste(into: server.root) }
            #expect(await server.tree() == ["b.txt", "docs/", "docs/a.txt"])
            #expect(await server.text("b.txt") == "near")
            #expect(rig.text("b.txt") == "near")
        }
    }

    @Test func whatCameFromAServerIsMarkedAsDownloaded() async throws {
        try await with { rig, server in
            _ = try await server.seed("tool", "x")
            await rig.run(OperationSpec(kind: .copy, sources: [server.location("tool")], destination: rig.here))
            #expect(getxattr(rig.mac.appendingPathComponent("tool").path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
        }
    }

    @Test func cutMovesOnceAndOnlyWhatWasCut() async throws {
        try await with { rig, server in
            _ = try await server.seed("a.txt", "one")
            let item = server.location("a.txt")
            rig.coordinator.cut([item])
            #expect(rig.coordinator.isCut(item))
            _ = try await rig.recorded { rig.coordinator.paste(into: rig.here) }
            await eventually("not cut any more") { !rig.coordinator.isCut(item) }
            #expect(rig.text("a.txt") == "one")
            #expect(await server.tree().isEmpty)
        }
    }

    @Test func textOnTheClipboardBecomesAFileOnTheServer() async throws {
        try await with { rig, server in
            rig.coordinator.pasteboard.clearContents()
            rig.coordinator.pasteboard.setString("hello", forType: .string)
            _ = try await rig.recorded { rig.coordinator.paste(into: server.root) }
            #expect(await server.tree().count == 1)
            let name = try #require(await server.tree().first)
            #expect(await server.text(name) == "hello")
        }
    }

    @Test func aForeignOrBrokenClipboardGivesNothing() throws {
        let board = NSPasteboard(name: .init("nspace-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let place = InMemoryFileSystem().location("a")
        #expect(ItemPasteboard.write([place], to: board))
        #expect(ItemPasteboard.read(board) == [place])
        func put(_ parts: [Data]) {
            board.clearContents()
            board.writeObjects(parts.map { let item = NSPasteboardItem(); item.setData($0, forType: ItemPasteboard.remoteType); return item })
        }
        let good = try JSONEncoder().encode(place)
        put([good, Data("nonsense".utf8)])
        #expect(ItemPasteboard.read(board).isEmpty, "not a part of them")
        put([try JSONEncoder().encode(FileLocation(onThisMac: URL(fileURLWithPath: "/etc/hosts")))])
        #expect(ItemPasteboard.read(board).isEmpty, "a path does not come in through this type")
    }

    @Test func aDropMovesInsideAConnectionAndCopiesElsewhere() {
        let one = InMemoryFileSystem(), two = InMemoryFileSystem(), usr = FileLocation(onThisMac: URL(fileURLWithPath: "/usr"))
        func drop(_ item: FileLocation, _ folder: FileLocation, option: Bool = false, reachable: Bool = true) -> NSDragOperation {
            DropFeedback.operation([item], into: folder, optionCopy: option, isReachable: reachable, in: nil)
        }
        #expect(drop(one.location("a"), one.location("f")) == .move)
        #expect(drop(one.location("a"), one.location("f"), option: true) == .copy)
        #expect(drop(one.location("a"), two.location("f")) == .copy)
        #expect(drop(one.location("a"), usr) == .copy)
        #expect(drop(usr, one.location("f")) == .copy)
        #expect(drop(one.location("f"), one.location("f/g")) == [])
        #expect(drop(one.location("f/a"), one.location("f")) == [], "already there")
        #expect(drop(usr, one.root, reachable: false) == [])
    }

    // MARK: Conflicts and messages

    @Test func aTakenNameGoesToTheConflictPanel() async throws {
        try await with { rig, server in
            _ = try await server.seed("a.txt", "far")
            try rig.save("near", "a.txt")
            let spec = OperationSpec(kind: .copy, sources: [rig.here("a.txt")], destination: server.root)
            let arbiter = Answer(.replace)
            await rig.kernel.setArbiter(arbiter)
            await rig.run(spec)
            let seen = await arbiter.seen
            #expect(seen.map(\.existing) == [server.location("a.txt")])
            #expect(await server.text("a.txt") == "near")
        }
    }

    @Test func failuresAreToldByCodeAndNeverInTheServersWords() async throws {
        try await with { rig, server in
            _ = try await server.seed("a.txt")
            for code in [FileSystemError.Code.permissionDenied, .quotaExceeded] {
                await server.inject(.init(.openRead, code))
                let (state, _) = await rig.run(OperationSpec(kind: .copy, sources: [server.location("a.txt")], destination: rig.here))
                guard case .failed(let message, _) = state else { Issue.record("not failed"); return }
                #expect(message == L10n.t("remote.transfer.item"), "the name and the text for the code")
            }
            let full = RemoteErrorText.message(for: FileSystemError(.quotaExceeded, at: server.root, detail: "550 raw words"), quoting: false)
            #expect(full == L10n.t("remote.error.quotaExceeded"))
            #expect(RemoteErrorText.message(for: FileSystemError(.quotaExceeded, at: rig.here), quoting: false) == L10n.t("local.error.quotaExceeded"))
            #expect(rig.names.isEmpty)
        }
    }

    // MARK: Changes in place

    @Test func newItemsRenameAndDuplicate() async throws {
        for profile in [InMemoryFileSystem.Profile.full, .sftp, .webDAV, .s3] {
            try await with(profile) { rig, server in
                _ = try await rig.recorded { rig.coordinator.newFile(in: server.root, revealIn: nil) }
                let made = try #require(await server.tree().first)
                let renamed = await withCheckedContinuation { done in
                    rig.coordinator.rename(server.location(made), to: "b.txt") { done.resume(returning: $0) }
                }
                #expect(renamed)
                _ = try await rig.recorded { rig.coordinator.duplicate([server.location("b.txt")]) }
                #expect(await server.tree().count == 2)
                #expect(await server.tree().contains("b.txt"))
                _ = try await server.seed("taken", "kept")
                let refused = await withCheckedContinuation { done in
                    rig.coordinator.rename(server.location("b.txt"), to: "taken") { done.resume(returning: $0) }
                }
                #expect(!refused)
                #expect(await server.text("taken") == "kept")
                #expect(await server.tree().contains("b.txt"))
            }
        }
    }

    @Test func aServerWithATrashIsNotAskedAboutAndUndoBringsTheItemBack() async throws {
        try await with { rig, server in
            _ = try await server.seed("a.txt", "text")
            _ = try await rig.recorded { rig.coordinator.moveToTrash([server.location("a.txt")]) }
            #expect(rig.asked.isEmpty)
            #expect(await server.tree().isEmpty)
            await eventually("undo is offered") { rig.coordinator.undoManager.canUndo }
            rig.coordinator.undoManager.undo()
            await reaches("back") { await server.text("a.txt") == "text" }
        }
    }

    @Test func withoutATrashNothingIsDeletedBeforeAYes() async throws {
        try await with(.sftp) { rig, server in
            _ = try await server.seed("f/a.txt")
            _ = try await server.seed("b.txt")
            rig.answer = false
            rig.coordinator.moveToTrash([server.location("f")])
            await eventually("asked") { rig.asked.count == 1 }
            #expect(await server.log.contains(.delete) == false)
            rig.answer = true
            let line = try await rig.recorded { rig.coordinator.moveToTrash([server.location("f")]) }
            #expect(rig.asked.count == 2 && rig.asked[1].items == [server.location("f")] && !rig.asked[1].isUndo)
            #expect(await server.tree() == ["b.txt"])
            #expect(!line.canUndo && !rig.coordinator.undoManager.canUndo)
        }
    }

    @Test func theQuestionHasCancelFirstAndNamesTheItem() {
        let place = InMemoryFileSystem().location("report.txt")
        let alert = FileOpsCoordinator.permanentDeletionAlert(PermanentDeletion(items: [place], isUndo: false), first: place)
        #expect(alert.buttons.map(\.title) == [L10n.t("common.cancel"), L10n.t("alert.deleteOnServer.confirm")])
        #expect(alert.buttons[1].hasDestructiveAction && alert.buttons[1].keyEquivalent != "\r")
        #expect(alert.messageText == L10n.t("alert.deleteOnServer.titleOne"), "the item by its name")
    }

    /// A delete that names no folder, or one that holds other items, is not one the user saw
    @Test func aDeleteOutsideItsFolderOrOnThisMacIsRefused() async throws {
        try await with(.sftp) { rig, server in
            _ = try await server.seed("f/a.txt")
            try rig.save("near", "a.txt")
            for (items, folder) in [([server.location("f/a.txt")], server.root), ([server.location("f/a.txt")], nil),
                                    ([server.location("f/a.txt"), rig.here("a.txt")], server.location("f"))] as [([FileLocation], FileLocation?)] {
                guard case .failed = await rig.run(OperationSpec(kind: .delete, sources: items, destination: folder)).state else {
                    Issue.record("not refused"); return
                }
            }
            #expect(await server.tree() == ["f/", "f/a.txt"])
            #expect(rig.names == ["a.txt"])
        }
    }

    // MARK: Pause and locks

    @Test func aPausedTransferWaitsAndGoesOn() async throws {
        let scheduler = Scheduler()
        let server = InMemoryFileSystem()
        _ = try await server.seed("a", "text")
        let kernel = OperationKernel(queue: SchedulerRunQueue(scheduler))
        await kernel.registerNodes(files: Places(server), pauseGate: { scheduler.waitWhilePaused($0) },
                                   asyncPause: { try await scheduler.holdWhilePaused($0) }, compression: { .normal })
        let dir = try FaultFixture.tempDir("nspace-server-pause")
        defer { FaultFixture.remove(dir) }
        await server.hold(.openRead)
        let id = await kernel.submit(OperationSpec(kind: .copy, sources: [server.location("a")], destination: FileLocation(onThisMac: dir)))
        await server.waitUntilHeld(.openRead)
        scheduler.pause(id)
        await server.release(.openRead)
        #expect(await kernel.projection(id)?.state.isTerminal == false)
        scheduler.resume(id)
        await reaches("done") { await kernel.projection(id)?.state == .completed }
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("a").path))
    }
}

/// Whatever goes wrong during a move, every file is whole in one of the two places, and the original of one that did not
/// surely arrive is still there.
@MainActor @Suite struct ServerMoveLossTests {
    private static let files = ["f/one": "first text", "f/sub/two": "second text"]
    private static let steps: [InMemoryFileSystem.Operation] = [
        .capabilities, .list, .stat, .openRead, .read, .openWrite, .write, .commit, .finishReplace, .createFolder, .move, .copy, .delete, .setDate,
    ]

    private enum Trouble: CaseIterable { case lostBefore, lostAfter, offline, cancelled }

    /// `true` when something went wrong
    private func check(_ rig: ServerRig, from: InMemoryFileSystem?, to: InMemoryFileSystem?, _ state: RunState?, _ what: String) async {
        for (path, text) in Self.files {
            let old = if let from { await from.text("src/" + path) } else { rig.text("src/" + path) }
            let new = if let to { await to.text("dst/" + path) } else { rig.text("dst/" + path) }
            #expect(old == text || new == text, "\(path) lost: \(what)")
            if state == .completed { #expect(new == text && old == nil, "\(what) says completed") }
        }
    }

    @Test(arguments: ["down", "up", "across", "inside"])
    func noFileIsLostWhateverStepFails(_ way: String) async throws {
        for profile in [InMemoryFileSystem.Profile.full, .ftp, .s3] {
            for step in Self.steps {
                for trouble in Trouble.allCases {
                    for skipping in 0..<2 {
                        let one = InMemoryFileSystem(profile), two = InMemoryFileSystem(profile)
                        let rig = try await ServerRig(Places(one, two))
                        defer { rig.close() }
                        let from: InMemoryFileSystem? = way == "up" ? nil : one
                        let to: InMemoryFileSystem? = way == "down" ? nil : way == "across" ? two : one
                        for (path, text) in Self.files {
                            if let from { _ = try await from.seed("src/" + path, text) } else { try rig.save(text, "src/" + path) }
                        }
                        if let to { _ = try await to.seed("dst/keep", "k") } else { try rig.save("k", "dst/keep") }
                        let spec = OperationSpec(kind: .move, sources: [from.map { $0.location("src/f") } ?? rig.here("src/f")],
                                                 destination: to.map { $0.location("dst") } ?? rig.here("dst"))
                        let servers = way == "across" ? [one, two] : [one]
                        let what = "\(way) \(step) \(trouble) after \(skipping)"
                        let state: RunState?
                        if trouble == .cancelled {
                            for server in servers { await server.hold(step) }
                            let id = await rig.kernel.submit(spec)
                            let watch = Task { for await run in await rig.kernel.projections() where run.id == id && run.state.isTerminal { break } }
                            let arrival = Task { @MainActor in
                                await withTaskGroup(of: Void.self) { group in
                                    for server in servers { group.addTask { await server.waitUntilHeld(step) } }
                                    await group.next()
                                    await rig.kernel.cancel(id)
                                    for server in servers { await server.release(step) }
                                }
                            }
                            await watch.value
                            // A step that never came leaves its waiter; a call of the test ends it
                            for server in servers { _ = await Self.reach(step, server) }
                            await arrival.value
                            state = await rig.kernel.projection(id)?.state
                        } else {
                            for server in servers {
                                await server.inject(.init(step, trouble == .offline ? .offline : .interrupted, moment: trouble == .lostAfter ? .after : .before,
                                                          skipping: skipping, times: trouble == .offline ? 1000 : 1))
                            }
                            state = await rig.run(spec).state
                        }
                        await check(rig, from: from, to: to, state, what)
                    }
                }
            }
        }
    }

    /// Makes a call that stops at `step`, so that nobody waits for one for ever
    private static func reach(_ step: InMemoryFileSystem.Operation, _ server: InMemoryFileSystem) async {
        await server.satisfyWaiters(for: step)
    }

    @Test func aFullDiskKeepsTheOriginal() async throws {
        let volume = try ScratchVolume(sizeMB: 8)
        let server = InMemoryFileSystem()
        let big = String(repeating: "0123456789abcdef", count: 1 << 20)
        _ = try await server.seed("big", big)
        let rig = try await ServerRig(Places(server))
        defer { rig.close() }
        let (state, receipt) = await rig.run(OperationSpec(kind: .move, sources: [server.location("big")], destination: FileLocation(onThisMac: volume.url)))
        guard case .failed(let message, _) = state else { Issue.record("not failed"); return }
        #expect(!message.isEmpty)
        #expect(await server.contents("big")?.count == big.utf8.count)
        #expect(!FileManager.default.fileExists(atPath: volume.url.appendingPathComponent("big").path))
        #expect(receipt?.changes?.isEmpty != false)
    }
}

@MainActor @Suite struct ServerUndoTests {
    private func with(_ profile: InMemoryFileSystem.Profile, _ body: (ServerRig, InMemoryFileSystem) async throws -> Void) async throws {
        let server = InMemoryFileSystem(profile)
        let rig = try await ServerRig(Places(server))
        defer { rig.close() }
        try await body(rig, server)
    }

    @Test func anUploadIsUndoneAfterAQuestionAndOnlyWhileUnchanged() async throws {
        try await with(.sftp) { rig, server in
            try rig.save("one", "f/a")
            try rig.save("two", "f/sub/b")
            _ = try await server.seed("other", "stays")
            let line = try await rig.recorded { rig.coordinator.transfer([rig.here("f")], into: server.root, move: false) }
            #expect(line.canUndo)
            _ = try await server.seed("f/sub/b", "changed by someone")
            guard case .refused(let blockers) = await rig.coordinator.undoHistory(line) else { Issue.record("not refused"); return }
            #expect(blockers == [.changed("/f/sub/b")] && rig.asked.isEmpty)
            #expect(await server.tree().count == 5)
        }
        try await with(.sftp) { rig, server in
            try rig.save("one", "f/a")
            _ = try await server.seed("other", "stays")
            let line = try await rig.recorded { rig.coordinator.transfer([rig.here("f")], into: server.root, move: false) }
            rig.answer = false
            #expect(await rig.coordinator.undoHistory(line) == .stopped)
            #expect(await server.tree().count == 3)
            rig.answer = true
            #expect(await rig.coordinator.undoHistory(line) == .undone(leftInPlace: 0))
            #expect(rig.asked.last?.isUndo == true)
            #expect(await server.tree() == ["other"])
            #expect(rig.text("f/a") == "one")
        }
    }

    @Test func aNewItemInAFolderKeepsTheFolder() async throws {
        try await with(.full) { rig, server in
            try rig.save("one", "f/a")
            let line = try await rig.recorded { rig.coordinator.transfer([rig.here("f")], into: server.root, move: false) }
            _ = try await server.seed("f/new", "someone's")
            #expect(await rig.coordinator.undoHistory(line) == .refused([.changed("/f/new")]))
            try await server.removeExternally("f/new")
            #expect(await rig.coordinator.undoHistory(line) == .undone(leftInPlace: 0), "to the trash of the server")
            #expect(await server.tree().isEmpty)
            #expect(rig.asked.isEmpty)
        }
    }

    @Test func movesAndRenamesGoBack() async throws {
        try await with(.sftp) { rig, server in
            _ = try await server.seed("a", "text")
            _ = try await server.seedFolder("dst")
            let down = try await rig.recorded { rig.coordinator.transfer([server.location("a")], into: rig.here, move: true) }
            #expect(await rig.coordinator.undoHistory(down) == .undone(leftInPlace: 0))
            #expect(await server.text("a") == "text")
            #expect(rig.names.isEmpty)

            let inside = try await rig.recorded { rig.coordinator.transfer([server.location("a")], into: server.location("dst"), move: true) }
            _ = try await server.seed("a", "a new one")
            #expect(await rig.coordinator.undoHistory(inside) == .refused([.occupied("/a")]))
            try await server.removeExternally("a")
            #expect(await rig.coordinator.undoHistory(inside) == .undone(leftInPlace: 0))
            #expect(await server.tree() == ["a", "dst/"])

            let renamed = try await rig.recorded { rig.coordinator.rename(server.location("a"), to: "b") { _ in } }
            #expect(await rig.coordinator.undoHistory(renamed) == .undone(leftInPlace: 0))
            #expect(await server.tree() == ["a", "dst/"])
        }
    }

    @Test func whatReplacedAnotherFileIsNotOffered() async throws {
        try await with(.full) { rig, server in
            try rig.save("near", "a")
            _ = try await server.seed("a", "far")
            await rig.kernel.setArbiter(Answer(.replace))
            let line = try await rig.recorded { rig.coordinator.transfer([rig.here("a")], into: server.root, move: false) }
            #expect(!line.canUndo)
            #expect(await server.text("a") == "near")
        }
    }

    @Test func anUnreachableServerLeavesTheLineAsItIs() async throws {
        try await with(.full) { rig, server in
            try rig.save("near", "a")
            let line = try await rig.recorded { rig.coordinator.transfer([rig.here("a")], into: server.root, move: false) }
            await server.setOnline(false)
            guard case .unreachable = await rig.coordinator.undoHistory(line) else { Issue.record("not refused"); return }
            #expect(await rig.history.groups().first?.isUndone == false)
            await server.setOnline(true)
            #expect(await rig.coordinator.undoHistory(line) == .undone(leftInPlace: 0))
        }
    }

    /// The plan only, since carrying it out would use the user's Trash
    @Test func aDownloadGoesToTheTrashOfThisMac() async throws {
        try await with(.sftp) { rig, server in
            _ = try await server.seed("a", "text")
            let line = try await rig.recorded { rig.coordinator.transfer([server.location("a")], into: rig.here, move: false) }
            let plan = try await ServerUndoPlanner.plan(line, files: Places(server))
            #expect(plan.discards.map(\.lastPathComponent) == ["a"] && plan.blockers.isEmpty && plan.deletions.isEmpty)
            try rig.save("edited since", "a")
            #expect(try await ServerUndoPlanner.plan(line, files: Places(server)).blockers.count == 1)
        }
    }
}

/// Everything between a command and macOS's own sftp-server, which works in a scratch folder
@MainActor @Suite struct RealServerOperationTests {
    private struct NoSecrets: CredentialSource {
        func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret? { nil }
        func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {}
    }
    private struct NoTrust: ServerTrust {
        func hostKeyTypes(host: String, port: Int) async -> [String] { [] }
        func report(_ conflict: HostKeyConflict, for connection: ConnectionID) async {}
        func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool { false }
    }

    @Test func filesGoUpChangeAndComeBackThroughSFTP() async throws {
        let server = SFTPFileSystem(profile: ConnectionProfile(name: "test", kind: "sftp", host: "test.invalid"), credentials: NoSecrets(), trust: NoTrust(),
                                    settings: SFTPSettings(route: .program("/usr/libexec/sftp-server", arguments: [])))
        let rig = try await ServerRig(Places(server))
        defer { rig.close() }
        let far = rig.dir.appendingPathComponent("far")
        try FileManager.default.createDirectory(at: far, withIntermediateDirectories: true)
        var place = RemoteLocation(connection: server.connection)
        for part in far.path.split(separator: "/") { place = place.appending(try #require(RemoteName(String(part)))) }
        let folder = FileLocation.remote(place)
        func at(_ name: String) throws -> FileLocation { .remote(place.appending(try #require(RemoteName(name)))) }
        func names() throws -> [String] { try FileManager.default.subpathsOfDirectory(atPath: far.path).sorted() }

        try rig.save("one", "trip/a.txt")
        try rig.save("two", "trip/sub/é.txt")
        let up = try await rig.recorded { rig.coordinator.transfer([rig.here("trip")], into: folder, move: false) }
        #expect(try names().count == 4)
        #expect(await rig.coordinator.undoHistory(up) == .undone(leftInPlace: 0))
        #expect(try names().isEmpty && rig.asked.count == 1)

        _ = try await rig.recorded { rig.coordinator.transfer([rig.here("trip")], into: folder, move: true) }
        #expect(rig.names.isEmpty)
        #expect(await withCheckedContinuation { done in
            do { rig.coordinator.rename(try at("trip"), to: "journey") { done.resume(returning: $0) } } catch { done.resume(returning: false) }
        })
        _ = try await rig.recorded { rig.coordinator.newFolder(in: folder, revealIn: nil) }
        #expect(try names().count == 5)
        let journey = try at("journey")
        _ = try await rig.recorded { rig.coordinator.transfer([journey], into: rig.here, move: true) }
        #expect(rig.text("journey/a.txt") == "one")
        #expect(try names().count == 1)
        let rest = try at(L10n.t("newItem.folder"))
        _ = try await rig.recorded { rig.coordinator.moveToTrash([rest]) }
        #expect(try names().isEmpty)
        await server.disconnect()
    }
}
