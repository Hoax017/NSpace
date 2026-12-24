import AppKit
import Connections
import NSpaceContracts
import NSpaceTestSupport
import RemoteSession
import Testing
@testable import NSpaceApp

/// For a condition that asks an actor
@MainActor private func soon(_ what: Comment, _ condition: () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(120)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record(what)
}

/// Panes on servers in memory, opened through the app's own center, on a clock the test moves
@MainActor private final class ServerBench {
    let dir: URL
    let library: ConnectionLibrary
    let center: ConnectionCenter
    let time = ManualTime()
    let saved = SavedConnection(name: "Work", host: "example.test", options: .webdav(WebDAVOptions()))
    let server: InMemoryFileSystem
    private var panes: [PaneViewController] = []
    private var windows: [NSWindow] = []

    init(_ profile: InMemoryFileSystem.Profile = .webDAV) async throws {
        dir = try FaultFixture.tempDir("nspace-server-pane")
        library = ConnectionLibrary(directory: dir, credentials: MemoryCredentialStore())
        let server = InMemoryFileSystem(profile, connection: saved.id)
        self.server = server
        _ = try await server.seed("docs/inner.txt")
        _ = try await server.seedFolder("other")
        _ = try await server.seed("a.txt", "12345")
        let time = time
        center = ConnectionCenter(library: library, trust: TrustStore(directory: dir), providers: RemoteProviders([(.webdav, { _, _, _ in server })]),
                                  desk: QuestionDesk(present: { _ in .no }),
                                  sessionClock: SessionClock(now: { time.now }, sleep: { try await time.sleep($0) }, random: { 1 }))
        try await library.save(saved)
        _ = await center.refresh()
    }

    func pane(_ mode: PaneViewMode = .list) -> PaneViewController {
        let pane = PaneViewController(location: server.root, fileSystems: AppFileSystems(connections: center))
        // Never shown. Columns only follow the order of a pane that is in a window.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(pane.view)
        windows.append(window)
        pane.setViewMode(mode, takeFocus: false)
        panes.append(pane)
        return pane
    }

    func names(_ pane: PaneViewController) -> Set<String> {
        let column = pane.activeTab.viewMode == .columns ? pane.activeTab.columnVC?.columns.last : nil
        return Set((column?.items ?? pane.activeTab.model.items).map(\.name))
    }

    func listed(_ names: Set<String>, in pane: PaneViewController) async {
        await eventually("\(names) listed") { self.names(pane) == names }
    }

    func bar(_ pane: PaneViewController) -> (text: String, isWarning: Bool, action: String?) { pane.statusBar.testServer }

    /// Time goes on, in steps that let what waits do its work
    func pass(_ duration: Duration) async {
        time.advance(by: duration)
        for _ in 0..<20 { await Task.yield() }
    }

    /// Until the poll finds the server gone, or the reconnection finds it again
    func passUntil(_ what: Comment, _ step: Duration = .seconds(5), _ condition: () -> Bool) async {
        await eventually(what) {
            if condition() { return true }
            time.advance(by: step)
            return false
        }
    }

    func offline(_ pane: PaneViewController) async {
        await server.setOnline(false)
        await passUntil("noticed") { self.bar(pane).text.hasPrefix(L10n.t("remote.status.offline")) }
    }

    /// Nobody asks, and nobody waits to ask
    func checkSilence(_ what: Comment) async {
        await eventually(what) { time.sleeping.isEmpty }
        // A request that was on its way when the pane stopped may still arrive
        var before = -1, same = 0
        await soon(what) {
            let count = await server.log.count
            (same, before) = (count == before ? same + 1 : 0, count)
            return same >= 5
        }
        for _ in 0..<4 { await pass(.seconds(900)) }
        #expect(await server.log.count == before, what)
        #expect(time.sleeping.isEmpty, what)
    }

    func close() {
        panes.forEach { $0.letGo() }
        FaultFixture.remove(dir)
    }
}

@MainActor @Suite(.serialized) struct ServerPaneTests {
    private nonisolated static let modes: [PaneViewMode] = [.list, .icons, .columns]
    private static let all: Set<String> = ["docs", "other", "a.txt"]

    private func with(_ profile: InMemoryFileSystem.Profile = .webDAV, _ body: (ServerBench) async throws -> Void) async throws {
        let b = try await ServerBench(profile)
        defer { b.close() }
        try await body(b)
    }

    // MARK: Age and offline

    @Test(arguments: modes) func theListStaysWithItsAgeWhenTheServerIsGone(mode: PaneViewMode) async throws {
        try await with { b in
            let pane = b.pane(mode)
            await b.listed(Self.all, in: pane)
            await eventually("current, so nothing is said") { b.bar(pane) == ("", false, nil) }

            await b.offline(pane)
            #expect(b.names(pane) == Self.all)
            #expect(b.bar(pane).isWarning)
            await b.passUntil("the age is told") { b.bar(pane).text.contains(ServerFolder.age(.seconds(300))) }
            #expect(b.names(pane) == Self.all)
            #expect(!pane.activeTab.model.isServerReachable)

            // It comes back by itself, with what changed meanwhile
            _ = try await b.server.seed("new.txt")
            await b.server.setOnline(true)
            await b.passUntil("up to date") { b.names(pane) == Self.all.union(["new.txt"]) && b.bar(pane) == ("", false, nil) }
            #expect(pane.activeTab.model.isServerReachable)
        }
    }

    @Test(arguments: modes) func reconnectBringsTheServerBackAtOnce(mode: PaneViewMode) async throws {
        try await with { b in
            let pane = b.pane(mode)
            await b.listed(Self.all, in: pane)
            await b.offline(pane)
            await b.passUntil("the button is there") { b.bar(pane).action == L10n.t("remote.status.reconnect") }
            let item = NSMenuItem(title: "x", action: #selector(PaneViewController.reconnect(_:)), keyEquivalent: "")
            #expect(pane.validateMenuItem(item))
            _ = try await b.server.seed("new.txt")
            await b.server.setOnline(true)
            pane.statusBar.onServerAction?()
            await b.passUntil("back", .milliseconds(100)) { b.names(pane) == Self.all.union(["new.txt"]) && b.bar(pane).text.isEmpty }
            #expect(!pane.validateMenuItem(item))
        }
    }

    @Test func aFolderSeenBeforeOpensOfflineAndAnotherSaysWhyNot() async throws {
        try await with { b in
            let pane = b.pane()
            await b.listed(Self.all, in: pane)
            pane.navigate(to: b.server.location("docs"))
            await b.listed(["inner.txt"], in: pane)
            await b.offline(pane)

            pane.goBack(nil)
            await b.listed(Self.all, in: pane)
            #expect(b.bar(pane).isWarning, "an old list never passes for a new one")
            pane.navigate(to: b.server.location("other"))
            await eventually("why there is nothing") { pane.activeTab.model.emptyText == L10n.t("remote.error.offline") }
            #expect(b.names(pane).isEmpty)
            pane.goBack(nil)
            await b.listed(Self.all, in: pane)
        }
    }

    /// The order and the hidden items change without the server
    @Test(arguments: modes) func theViewCanBeChangedOffline(mode: PaneViewMode) async throws {
        try await with { b in
            _ = try await b.server.seed(".secret")
            let pane = b.pane(mode)
            await b.listed(Self.all, in: pane)
            await b.offline(pane)
            let model = pane.activeTab.model
            model.includeHidden = true
            await b.listed(Self.all.union([".secret"]), in: pane)
            model.includeHidden = false
            model.sort = SortSpec(key: .name, ascending: false, foldersFirst: false)
            @MainActor func order() -> [String] { (mode == .columns ? pane.activeTab.columnVC?.columns.last?.items ?? [] : model.items).map(\.name) }
            await eventually("reversed") { order() == ["other", "docs", "a.txt"] }
            #expect(b.bar(pane).isWarning)
        }
    }

    @Test func whileAServerThinksNoOtherFolderIsShownInItsPlace() async throws {
        try await with { b in
            let pane = b.pane()
            await b.listed(Self.all, in: pane)
            await b.server.hold(.list)
            pane.navigate(to: b.server.location("docs"))
            await eventually("empty, and it says that it loads") {
                b.names(pane).isEmpty && pane.activeTab.model.emptyText == L10n.t("remote.loading")
            }
            await b.server.release(.list)
            await b.listed(["inner.txt"], in: pane)
        }
    }

    @Test func aServerWithAProblemKeepsTheListAndOffersToTryAgain() async throws {
        try await with(.ftp) { b in
            let pane = b.pane()
            await b.listed(Self.all, in: pane)
            // Nobody asks such a server by himself, so the list ages
            await b.passUntil("it says how old") { b.bar(pane).text == ServerFolder.age(.seconds(120)) }
            #expect(!b.bar(pane).isWarning)
            #expect(b.bar(pane).action == L10n.t("remote.status.tryAgain"))
            await b.server.inject(.init(.list, .quotaExceeded))
            await b.server.inject(.init(.list, .serverFailure, times: 10))
            pane.refresh(nil)
            await eventually("a refusal ends the list") { b.names(pane).isEmpty }
            pane.refresh(nil)
            await b.passUntil("and a problem says so") { pane.activeTab.model.emptyText == L10n.t("remote.error.serverFailure") }
        }
    }

    @Test func anUnchangedListIsNotDrawnAgain() async throws {
        try await with { b in
            let pane = b.pane()
            await b.listed(Self.all, in: pane)
            await eventually("settled") { !pane.activeTab.model.isLoading }
            var draws = 0
            pane.activeTab.model.addOnUpdate { draws += 1 }
            let before = await b.server.log.filter { $0 == .list }.count
            await soon("polled again") {
                b.time.advance(by: .seconds(30))
                return await b.server.log.filter { $0 == .list }.count >= before + 3
            }
            #expect(draws == 0)
        }
    }

    // MARK: Out of sight

    @Test(arguments: modes) func aPaneNobodySeesCostsNothing(mode: PaneViewMode) async throws {
        try await with { b in
            let pane = b.pane(mode)
            await b.listed(Self.all, in: pane)
            pane.setOnScreen(false)
            await b.checkSilence("behind other windows")
            pane.navigate(to: b.server.location("docs"))
            await b.checkSilence("a script moves it")
            pane.goBack(nil)
            pane.setOnScreen(true)
            await b.listed(Self.all, in: pane)

            pane.suspendPane()
            await b.checkSilence("switched away by the layout")
            _ = try await b.server.seed("new.txt")
            pane.resumePane()
            await b.passUntil("current again", .seconds(1)) { b.names(pane) == Self.all.union(["new.txt"]) }

            await b.offline(pane)
            pane.setOnScreen(false)
            await b.checkSilence("offline and not seen: no attempt to reconnect")
            pane.setOnScreen(true)
            await b.passUntil("the age went on") { b.bar(pane).text.contains(ServerFolder.age(.seconds(3600))) }
            pane.letGo()
            await b.checkSilence("closed")
        }
    }

    @Test func theWindowTellsWhetherItIsSeen() async throws {
        try await with { b in
            let pane = b.pane()
            let window = try #require(pane.view.window)
            #expect(pane.isOnScreen)
            // Never ordered in, so it is as hidden as one in the Dock
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: NSWindow())
            #expect(pane.isOnScreen, "another window")
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            #expect(!pane.isOnScreen)
        }
    }

    // MARK: The connection

    @Test func disconnectingKeepsTheListAndReconnectingInOnePaneServesTheOther() async throws {
        try await with { b in
            let one = b.pane(), two = b.pane(.columns)
            await b.listed(Self.all, in: one)
            await b.listed(Self.all, in: two)
            await b.center.disconnect(b.saved.id)
            for pane in [one, two] {
                await eventually("says so") {
                    b.bar(pane).text.hasPrefix(L10n.t("remote.status.disconnected")) && b.bar(pane).action == L10n.t("remote.status.reconnect")
                }
                #expect(b.names(pane) == Self.all)
            }
            // Only the user connects again
            #expect(!b.center.isInUse(b.saved.id))
            one.setOnScreen(false)
            one.setOnScreen(true)
            await b.pass(.seconds(600))
            #expect(!b.center.isInUse(b.saved.id))

            _ = try await b.server.seed("new.txt")
            one.reconnect(nil)
            for pane in [one, two] {
                await eventually("back") { b.names(pane) == Self.all.union(["new.txt"]) && b.bar(pane).text.isEmpty }
            }
        }
    }

    @Test func aRefusedSignInIsNotAskedAgainByAWindowThatComesBack() async throws {
        try await with { b in
            let pane = b.pane()
            await b.listed(Self.all, in: pane)
            await b.server.inject(.init(.list, .authenticationFailed, times: 100))
            await b.server.inject(.init(.stat, .authenticationFailed, times: 1))
            await b.passUntil("signed out") { b.bar(pane).text.hasPrefix(L10n.t("remote.status.signedOut")) }
            #expect(b.names(pane) == Self.all)
            let asked = await b.server.log.count
            for _ in 0..<3 {
                pane.setOnScreen(false)
                pane.setOnScreen(true)
                await b.pass(.seconds(600))
            }
            #expect(await b.server.log.count == asked)
            pane.reconnect(nil)
            await soon("asked again") { await b.server.log.count > asked }
        }
    }

    @Test func aConnectionThatIsGoneSaysSoAndKeepsWhatIsOnScreen() async throws {
        try await with { b in
            let pane = b.pane()
            await b.listed(Self.all, in: pane)
            try await b.library.delete(b.saved.id)
            _ = await b.center.refresh()
            await eventually("not connected") { b.bar(pane).text.hasPrefix(L10n.t("remote.status.disconnected")) }
            pane.reconnect(nil)
            await eventually("why") { pane.serverStatus?.explanation == L10n.t("remote.noConnection") && b.bar(pane).action != nil }
            #expect(b.names(pane) == Self.all)
        }
    }

    // MARK: Status bar

    @Test func theStatusBarSaysItInWordsAndNeverWidensAPane() {
        let bar = StatusBarView()
        bar.frame = NSRect(x: 0, y: 0, width: 220, height: 24)
        bar.update(itemCount: 1234, selectedCount: 0, selectedBytes: 0)
        let width = bar.fittingSize.width
        bar.updateServer(ServerStatus(text: "Offline · Updated 5 minutes ago", explanation: "The server cannot be reached.", isWarning: true, action: "Reconnect"))
        #expect(bar.testServer == ("Offline · Updated 5 minutes ago", true, "Reconnect"))
        for priority in [NSLayoutConstraint.Priority.windowSizeStayPut] {
            let hold = bar.widthAnchor.constraint(equalToConstant: 220)
            hold.priority = priority
            hold.isActive = true
            bar.layoutSubtreeIfNeeded()
            #expect(bar.fittingSize.width < max(width, 0) + 240)
            #expect(bar.frame.width == 220)
        }
        bar.updateServer(nil)
        #expect(bar.testServer == ("", false, nil))
    }

    @Test func theAgeIsTold() {
        #expect(ServerFolder.age(.seconds(20)) == L10n.t("remote.status.updatedNow"))
        #expect(ServerFolder.age(.seconds(60)) != ServerFolder.age(.seconds(59)))
        #expect(ServerFolder.age(.seconds(125)) == ServerFolder.age(.seconds(120)))
    }
}
