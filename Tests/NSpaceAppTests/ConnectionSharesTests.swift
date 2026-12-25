import AppKit
import Connections
import NetworkShares
import NSpaceContracts
import NSpaceKernel
import NSpaceTestSupport
import SessionStore
import Testing
@testable import NSpaceApp

/// A macOS that "mounts" folders of the test's own directory
private final class FakeShares: ShareSystem, @unchecked Sendable {
    struct State {
        var table: [Mount] = []
        var targets: [ShareTarget] = []
        var forced: [Bool] = []
        var password: String?
        var busy: ShareError?
        var isSilent = false
        var isSlow = false
    }
    private let lock = NSLock()
    private var state = State()
    let root: String
    init(root: String) { self.root = root }

    var now: State { lock.withLock { state } }
    func change(_ body: (inout State) -> Void) { lock.withLock { body(&state) } }
    func point(_ share: String) -> String { root + "/" + share }
    func add(_ share: String, user: String = "me", host: String = "nas") {
        change { $0.table.append(Mount(path: point(share), type: "smbfs", source: "//\(user)@\(host)/\(share)", isNetwork: true)) }
    }

    func mounts() -> [Mount] { now.table }
    func mount(_ target: ShareTarget, password: Secret?, mayAsk: Bool) async throws -> [String] {
        change { $0.targets.append(target) }
        while now.isSlow { try Task.checkCancellation(); await Task.yield() }
        if let right = now.password, password?.reveal() != Data(right.utf8) { throw ShareError(.wrongPassword) }
        guard ["Public", "Other"].contains(target.share) else { throw ShareError(.shareMissing) }
        add(target.share)
        return [point(target.share)]
    }
    func unmount(_ mountPoint: String, force: Bool) async throws {
        change { $0.forced.append(force) }
        if let busy = now.busy, !force { throw busy }
        change { $0.table.removeAll { $0.path == mountPoint } }
    }
    func look(_ names: [String], on mountPoint: String) async throws -> ShareItem {
        while now.isSilent { await Task.yield() }
        let path = ([mountPoint] + names).joined(separator: "/")
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { throw ShareError(.folderMissing) }
        return isFolder.boolValue ? .folder(path) : .file(path)
    }
}

@MainActor private final class Person {
    var asked: [ConnectionQuestion] = []
    var answer: (ConnectionQuestion) -> ConnectionAnswer = { _ in .no }
}

@MainActor private final class ShareBench {
    let dir: URL
    let system: FakeShares
    let library: ConnectionLibrary
    let center: ConnectionCenter
    let person = Person()
    private var windows: [(MainWindowController, ScratchDefaults)] = []

    init(limit: Duration = .seconds(60)) throws {
        dir = try FaultFixture.tempDir("nspace-share-center").standardizedFileURL
        for folder in ["mnt/Public/docs", "mnt/Other"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try Data("a".utf8).write(to: dir.appendingPathComponent("mnt/Public/docs/a.txt"))
        system = FakeShares(root: dir.path + "/mnt")
        library = ConnectionLibrary(directory: dir, credentials: MemoryCredentialStore())
        let person = person
        center = ConnectionCenter(library: library, trust: TrustStore(directory: dir),
                                  providers: RemoteProviders([], shares: NetworkShares(system: system, answerLimit: limit, unmountLimit: limit)),
                                  desk: QuestionDesk(present: { person.asked.append($0); return person.answer($0) }))
    }

    func add(_ share: String = "Public", user: String = "me", guest: Bool = false, path: String = "", password: String? = "secret") async throws -> SavedConnection {
        let saved = SavedConnection(name: "NAS \(share)", host: "nas", user: user, initialPath: path, options: .smb(SMBOptions(share: share, guest: guest)))
        try await library.save(saved, secrets: guest || password == nil ? [:] : [.password: .set(Secret(password!))])
        #expect(await center.refresh() == nil)
        return saved
    }

    func place(_ saved: SavedConnection, _ path: String) -> FileLocation { .remote(RemoteLocation(connection: saved.id).following(path)!) }
    func local(_ path: String) -> FileLocation { FileLocation(onThisMac: URL(fileURLWithPath: system.root + "/" + path, isDirectory: true)) }

    func window() throws -> MainWindowController {
        let defaults = try ScratchDefaults()
        let wc = MainWindowController(kernel: OperationKernel(), initialLocation: FileLocation(onThisMac: dir),
                                      fileSystems: AppFileSystems(connections: center), connections: center, supportDirectory: dir, defaults: defaults.defaults)
        wc.window?.isReleasedWhenClosed = false
        windows.append((wc, defaults))
        return wc
    }

    func close() {
        system.change { $0.isSilent = false; $0.isSlow = false }
        for (wc, defaults) in windows {
            wc.grid.visiblePanes.forEach { $0.activeTab.model.stopWatching() }
            wc.teardown()
            wc.window?.close()
            defaults.remove()
        }
        FaultFixture.remove(dir)
    }
}

@MainActor @Suite(.serialized) struct ConnectionSharesTests {
    private func with(_ limit: Duration = .seconds(60), _ body: (ShareBench) async throws -> Void) async throws {
        let b = try ShareBench(limit: limit)
        defer { b.close() }
        try await body(b)
    }

    private func path(_ location: FileLocation?) -> String? { location?.localURL?.standardizedFileURL.path }

    private func reason(_ body: () async throws -> Void) async -> ShareError.Reason? {
        do { try await body(); return nil } catch { return (error as? ShareError)?.reason }
    }

    // MARK: Connecting

    @Test func aConnectionLeadsToAFolderOfThisMac() async throws {
        try await with { b in
            b.system.change { $0.password = "secret" }
            let saved = try await b.add(path: "/docs")
            #expect(b.center.mountPoints(of: saved.id).isEmpty)
            let entry = try await b.center.open(saved.id)
            #expect(path(entry.location) == b.system.point("Public/docs") && entry.kind == .folder)
            #expect(b.center.mountPoints(of: saved.id) == [b.system.point("Public")] && b.center.isInUse(saved.id))
            #expect(try await b.center.open(saved.id, at: "/docs/a.txt").kind == .file)
            #expect(b.system.now.targets.count == 1 && b.person.asked.isEmpty)
            #expect(await reason { _ = try await b.center.open(saved.id, at: "/nope") } == .folderMissing)
        }
    }

    @Test func aWrongPasswordIsAskedAgain() async throws {
        try await with { b in
            b.system.change { $0.password = "right" }
            let saved = try await b.add()
            b.person.answer = { _ in .secret(Secret("right"), isKept: false) }
            _ = try await b.center.open(saved.id)
            guard case .secret(.password, _, let rejected, _, _)? = b.person.asked.first else { Issue.record("must ask"); return }
            #expect(rejected && b.person.asked.count == 1)
        }
    }

    @Test func whoSignsInIsWhatTheUserChose() async throws {
        try await with { b in
            let guest = try await b.add(guest: true)
            _ = try await b.center.open(guest.id)
            b.system.change { $0.table = [] }
            try await b.library.delete(guest.id)
            let nobody = try await b.add(user: "", password: nil)
            _ = try await b.center.open(nobody.id)
            #expect(b.system.now.targets.map(\.account) == [.guest, .ask], "no user is not a guest")
        }
    }

    @Test func oneToAllSharesHasThemAsItsFirstLevel() async throws {
        try await with { b in
            let saved = try await b.add("")
            #expect(path(try await b.center.open(saved.id, at: "/Public/docs").location) == b.system.point("Public/docs"))
            #expect(b.system.now.targets.map(\.share) == ["Public"])
            #expect(b.center.sharePlace(of: b.local("Public/docs").localURL!).map(FileLocation.remote) == b.place(saved, "/Public/docs"))
            // Another share of the server, mounted by the Finder, is not this connection's to disconnect
            b.system.add("Other")
            #expect(b.center.mountPoints(of: saved.id) == [b.system.point("Public")])
        }
    }

    @Test func anAddressFindsTheConnectionToItsShareFirst() async throws {
        try await with { b in
            _ = try await b.add("")
            let exact = try await b.add("Public")
            guard case .folder(let folder) = await b.center.open(address: "smb://nas/public/docs", clean: { _ in }) else { Issue.record("must open"); return }
            #expect(path(folder) == b.system.point("Public/docs"))
            #expect(b.center.sharePlace(of: folder.localURL!)?.connection == exact.id)
            guard case .folder(let other) = await b.center.open(address: "smb://nas/Other", clean: { _ in }) else { Issue.record("must open"); return }
            #expect(path(other) == b.system.point("Other"))
        }
    }

    @Test func aPlaceIsNeverMountedByItself() async throws {
        try await with { b in
            let saved = try await b.add()
            #expect(try await b.center.findMounted(b.place(saved, "/docs")) == nil)
            await #expect(throws: ShareError(.notConnected)) { _ = try await b.center.provider(for: b.place(saved, "/docs")) }
            #expect(b.system.now.targets.isEmpty)
            b.system.add("Public")
            #expect(b.center.answeredFolder(of: b.place(saved, "/docs")) == nil, "its server has not answered yet")
            #expect(path(try await b.center.findMounted(b.place(saved, "/docs"))) == b.system.point("Public/docs"))
            #expect(path(b.center.answeredFolder(of: b.place(saved, "/docs"))) == b.system.point("Public/docs"))
        }
    }

    // MARK: Disconnecting

    @Test func openFilesAreAskedAboutBeforeAnythingIsForced() async throws {
        try await with { b in
            let saved = try await b.add()
            _ = try await b.center.open(saved.id)
            b.system.change { $0.busy = ShareError(.busy(app: "TextEdit")) }
            await b.center.disconnect(saved.id)
            #expect(b.system.now.forced == [false] && b.system.now.table.count == 1)
            guard case .forceShare("Public", "TextEdit", false)? = b.person.asked.last else { Issue.record("must ask"); return }
            b.person.answer = { _ in .yes }
            // Another question, since a no counts for a moment
            b.system.change { $0.busy = ShareError(.busy(app: nil)) }
            await b.center.disconnect(saved.id)
            #expect(b.system.now.forced == [false, false, true] && b.system.now.table.isEmpty)
        }
    }

    @Test func aFailureToDisconnectIsTold() async throws {
        try await with { b in
            b.system.add("Public")
            b.system.change { $0.busy = ShareError(.unmountFailed) }
            #expect(await b.center.disconnectShare(at: b.system.point("Public")) == false)
            guard case .shareStays? = b.person.asked.last else { Issue.record("must tell"); return }
            #expect(b.system.now.forced == [false])
        }
    }

    @Test func stoppingAnAttemptMountsAndUnmountsNothing() async throws {
        try await with { b in
            let saved = try await b.add()
            b.system.change { $0.isSlow = true }
            let task = Task { try await b.center.open(saved.id) }
            await eventually("mounting") { b.system.now.targets.count == 1 && b.center.isOpening(saved.id) }
            await b.center.disconnect(saved.id)
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(b.system.now.forced.isEmpty && b.system.now.table.isEmpty && !b.center.isInUse(saved.id))
        }
    }

    // MARK: Launch

    @Test func aTabOnASilentShareDoesNotHoldTheLaunch() async throws {
        try await with(.milliseconds(50)) { b in
            b.system.add("Other")
            func snapshot(_ paths: [String]) -> SessionSnapshot {
                let panes = paths.map { SessionPane(tab: SessionTab(path: $0)) }
                return SessionSnapshot(windows: [SessionWorkspaces(workspaces: [SessionWindow(layoutRaw: 0, panes: panes, activePaneIndex: 0)], activeWorkspace: 0)])
            }
            func paths(_ snapshot: SessionSnapshot) -> [String] { snapshot.windows[0].workspaces[0].panes.map(\.tab.path) }
            let share = b.system.point("Other"), here = b.dir.path
            #expect(paths(await b.center.settle(snapshot([share, here]))) == [share, here])
            b.system.change { $0.isSilent = true }
            #expect(paths(await b.center.settle(snapshot([share, here]))) == ["", here])
            #expect(PaneViewController.restoredLocation(of: SessionTab(path: "")).localURL == FileManager.default.homeDirectoryForCurrentUser)
        }
    }

    // MARK: Panes

    @Test func aSavedTabWaitsForTheShareAndOffersToConnect() async throws {
        try await with { b in
            let saved = try await b.add(), wc = try b.window(), pane = wc.grid.activePane
            let place = b.place(saved, "/docs")
            pane.restoreSession(SessionPane(tab: SessionTab(location: place)))
            #expect(pane.activeTab.browser.location == place)
            await eventually("the bar offers it") { pane.statusBar.testServer.action != nil }
            #expect(pane.activeTab.model.items.isEmpty && b.system.now.targets.isEmpty)
            #expect(pane.sessionPane().tab.location == place)

            pane.reconnect(nil)
            await eventually("listed") { pane.activeTab.model.items.map(\.name) == ["a.txt"] }
            #expect(path(pane.activeTab.browser.location) == b.system.point("Public/docs"))
            #expect(pane.sessionPane().tab.location == place, "saved as a place that can be connected again")

            // It goes away, and comes back through the Finder
            b.system.change { $0.table = [] }
            pane.leaveShare(at: b.system.point("Public"))
            #expect(pane.activeTab.browser.location == place)
            b.system.add("Public")
            pane.findShare()
            await eventually("back") { path(pane.activeTab.browser.location) == b.system.point("Public/docs") }
            #expect(b.system.now.targets.count == 1)
        }
    }

    @Test func aPaneOnASilentShareStaysUsable() async throws {
        try await with(.milliseconds(50)) { b in
            b.system.add("Public")
            b.system.change { $0.isSilent = true }
            let saved = try await b.add(), wc = try b.window(), pane = wc.grid.activePane
            pane.restoreSession(SessionPane(tab: SessionTab(location: b.place(saved, "/docs"))))
            await eventually("the bar offers it") { pane.statusBar.testServer.action != nil }
            #expect(pane.activeTab.browser.location == b.place(saved, "/docs"))
            pane.navigate(to: FileLocation(onThisMac: b.dir.appendingPathComponent("mnt")))
            await eventually("another folder") { Set(pane.activeTab.model.items.map(\.name)) == ["Public", "Other"] }
        }
    }

    @Test func theSidebarTellsWhatIsMounted() async throws {
        try await with { b in
            let saved = try await b.add(), wc = try b.window()
            @MainActor func leaf() -> SidebarLeafNode? { wc.sidebar.model.groups.first { $0.kind == .connections }?.children.first }
            await eventually("listed") { leaf()?.location != nil && leaf()?.subtitle == nil }
            await wc.open(saved.id)
            await eventually("connected") { leaf()?.subtitle == L10n.t("sidebar.mounted") }
            #expect(path(wc.grid.activePane.activeTab.browser.location) == b.system.point("Public"))
            await b.center.disconnect(saved.id)
            await eventually("no longer") { leaf()?.subtitle == nil }
        }
    }
}
