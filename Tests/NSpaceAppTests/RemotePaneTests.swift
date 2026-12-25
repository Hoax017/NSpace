import AppKit
import LocalFiles
import NSpaceContracts
import NSpaceKernel
import NSpaceTestSupport
import ScriptSupport
import SessionStore
import SidePanel
import Testing
import WindowRules
@testable import NSpaceApp

/// This Mac's files, and one server
private struct MacAndServer: FileSystemResolving {
    let server: InMemoryFileSystem
    private let thisMac = LocalFiles()

    init(_ server: InMemoryFileSystem) { self.server = server }

    func provider(for location: FileLocation) async throws -> any FileSystemProvider {
        location.remote == nil ? thisMac : server
    }
}

/// A window on a folder of a server, while a folder of this Mac has the same path and other files in it.
/// Serialized: what is said on screen, and to a script, goes through one place.
@MainActor @Suite(.serialized) struct RemotePaneTests {
    @MainActor
    private final class Fixture {
        let local: URL
        let support: URL
        let defaults: ScratchDefaults
        let server: InMemoryFileSystem
        /// The same path as `local`, on the server
        let folder: FileLocation
        let docs: FileLocation
        let wc: MainWindowController
        private var windows: [MainWindowController] = []

        init(_ profile: InMemoryFileSystem.Profile = .full) async throws {
            local = try FaultFixture.tempDir("nspace-remotepane").resolvingSymlinksInPath()
            support = try FaultFixture.tempDir("nspace-remotepane-support")
            defaults = try ScratchDefaults()
            try FaultFixture.write(Data("on this Mac".utf8), to: local.appendingPathComponent("same.txt"))
            try FaultFixture.write(Data("on this Mac".utf8), to: local.appendingPathComponent("docs/only-here.txt"))
            server = InMemoryFileSystem(profile)
            folder = try await server.seedFolder(local.path)
            docs = try await server.seedFolder(local.path + "/docs")
            _ = try await server.seed(local.path + "/same.txt", "on the server")
            _ = try await server.seed(local.path + "/docs/inner.txt", "on the server")
            wc = MainWindowController(kernel: OperationKernel(), initialLocation: folder, fileSystems: MacAndServer(server),
                                      supportDirectory: support, defaults: defaults.defaults)
            windows = [wc]
            wc.window?.isReleasedWhenClosed = false
        }

        var pane: PaneViewController { wc.grid.activePane }
        var location: FileLocation { pane.activeTab.browser.location }

        func anotherWindow() -> MainWindowController {
            let other = MainWindowController(kernel: OperationKernel(), initialLocation: FileLocation(onThisMac: local),
                                             fileSystems: MacAndServer(server), supportDirectory: support, defaults: defaults.defaults)
            other.window?.isReleasedWhenClosed = false
            windows.append(other)
            return other
        }

        /// Of the folder the pane shows. In column view that is the last column, while the focus stays in the one clicked.
        func names(_ pane: PaneViewController) -> Set<String> {
            let column = pane.activeTab.viewMode == .columns ? pane.activeTab.columnVC?.columns.last : nil
            return Set((column?.items ?? pane.toolItems).map(\.name))
        }

        func listed(_ names: Set<String>, in pane: PaneViewController? = nil) async {
            await eventually("\(names) listed") { self.names(pane ?? self.pane) == names }
        }

        /// Nothing here was touched, and nothing there either
        func checkUntouched() async throws {
            let left = try FileManager.default.subpathsOfDirectory(atPath: local.path).sorted()
            #expect(left == ["docs", "docs/only-here.txt", "same.txt"])
            #expect(try String(contentsOf: local.appendingPathComponent("same.txt"), encoding: .utf8) == "on this Mac")
            #expect(await server.text(local.path + "/same.txt") == "on the server" || server.profile.usesItemIDs)
            #expect(await server.tree().filter { $0.hasSuffix(".txt") }.count == 2)
        }

        func close() {
            for wc in windows {
                wc.grid.visiblePanes.forEach { $0.activeTab.model.stopWatching() }
                wc.teardown()
                wc.window?.close()
            }
            defaults.remove()
            FaultFixture.remove(local)
            FaultFixture.remove(support)
        }
    }

    private func with(_ profile: InMemoryFileSystem.Profile = .full, _ body: (Fixture) async throws -> Void) async throws {
        let f = try await Fixture(profile)
        defer { f.close() }
        try await body(f)
        try await f.checkUntouched()
    }

    private func said(_ body: () -> Void) -> [RemoteGate.Reason] {
        let real = RemoteGate.announce
        defer { RemoteGate.announce = real }
        var heard: [RemoteGate.Reason] = []
        RemoteGate.announce = { reason, _ in heard.append(reason) }
        body()
        return heard
    }

    private func scriptErrors(_ body: () -> Void) -> [Int] {
        let real = scriptErrorReporter
        defer { scriptErrorReporter = real }
        var codes: [Int] = []
        scriptErrorReporter = { codes.append($0.code) }
        body()
        return codes
    }

    // MARK: Browsing

    @Test(arguments: [PaneViewMode.list, .icons, .columns], [false, true])
    func aFolderOnAServerIsBrowsedInEveryView(mode: PaneViewMode, ids: Bool) async throws {
        try await with(ids ? .googleDrive : .full) { f in
            f.pane.setViewMode(mode)
            await f.listed(["same.txt", "docs"])
            checkChrome(f, at: f.folder)

            f.pane.applyToolSelection([f.docs])
            await eventually("docs shown") {
                // A click on a folder opens it in column view, a command does elsewhere
                if f.location != f.docs { f.pane.goDownFolder(nil) }
                return f.location == f.docs
            }
            await f.listed(["inner.txt"])
            checkChrome(f, at: f.docs)

            f.pane.goBack(nil)
            await f.listed(["same.txt", "docs"])
            checkChrome(f, at: f.folder)
            f.pane.goForward(nil)
            await f.listed(["inner.txt"])
            f.pane.goUpFolder(nil)
            await f.listed(["same.txt", "docs"])
            await eventually("the folder left is selected") { f.pane.currentSelectedItems().map(\.name) == ["docs"] }
            f.pane.refresh(nil)
            await f.listed(["same.txt", "docs"])

            // Another view keeps the place and the selection
            for next in [PaneViewMode.list, .icons, .columns] where next != mode {
                f.pane.setViewMode(next)
                await f.listed(["same.txt", "docs"])
                checkChrome(f, at: f.folder)
            }
            // Up to the root of the connection, and no further
            while f.pane.activeTab.browser.canGoUp { f.pane.goUpFolder(nil) }
            #expect(f.location == f.server.root)
            #expect(f.wc.window?.title == "—")
        }
    }

    /// Title, breadcrumb, status bar, sidebar, side panel and scripting
    private func checkChrome(_ f: Fixture, at place: FileLocation) {
        #expect(f.location == place)
        #expect(f.wc.window?.title == place.displayName)
        #expect(f.wc.window?.representedURL == nil)
        #expect(f.pane.uiTestBreadcrumb.location == place)
        #expect(f.pane.uiTestBreadcrumb.uiTestLastSegmentFullName == place.displayName)
        #expect(f.pane.uiTestBreadcrumb.uiTestVisibleSegments.isEmpty, "no level is a folder of this Mac")
        #expect(f.pane.statusBar.testTexts.space.isEmpty, "the free space of this Mac")
        #expect(f.pane.statusBar.testTexts.count == String(format: L10n.t("status.items"), f.pane.toolItems.count))
        #expect(f.wc.sidebar.uiTestSelectedURL == nil)
        #expect(!f.pane.uiTestEmptyTrashButtonVisible)

        let source = f.wc.detail.source?()
        #expect(source?.folder == place)
        let inspector = InspectorSectionView(frame: .zero)
        inspector.show(selection: [], folder: place)
        #expect(inspector.testHeader == place.displayName)
        let preview = PreviewSectionView(frame: .zero)
        preview.drawsPreview = false
        preview.show(PreviewSubject(selection: f.pane.toolItems.filter { !$0.isDirectory }))
        #expect(preview.testMessage == RemoteGate.Reason.localOnly.text)

        let script = ScriptBrowserWindow(f.wc)
        #expect(script.name == place.displayName)
        #expect(script.activePane.location == nil)
        #expect(script.activePane.selectedItems.isEmpty)
    }

    @Test func aPathTypedOnTheServerOpensThereAndAFileIsShownSelected() async throws {
        try await with { f in
            await f.listed(["same.txt", "docs"])
            f.pane.beginPathEditing()
            let editor = f.pane.uiTestPathEditor
            #expect(editor.stringValue == f.folder.remote?.displayPath)
            let found = await PathEditorField.resolve("docs", from: try #require(f.folder.remote), editor.fileSystems)
            #expect(found == .folder(f.docs))
            let file = f.server.location(f.local.path + "/same.txt")
            #expect(await PathEditorField.resolve(f.local.path + "/same.txt", from: try #require(f.docs.remote), editor.fileSystems) == .item(file))
            editor.onRevealFile?(file)
            #expect(f.pane.uiTestBreadcrumbVisible)
            await eventually("the file is selected") { f.pane.currentSelectedItems().map(\.location) == [file] }
            #expect(f.location == f.folder)
        }
    }

    /// The server answers, and there is no such folder: what was in it is not shown any more
    @Test func aFolderThatIsGoneSaysWhyInEveryView() async throws {
        try await with { f in
            await f.listed(["same.txt", "docs"])
            f.pane.navigate(to: f.server.location("/gone"))
            await eventually("the error is shown") { f.pane.activeTab.model.emptyText == RemoteErrorText.message(for: FileSystemError(.notFound)) }
            #expect(f.pane.toolItems.isEmpty)
            f.pane.setViewMode(.columns)
            await eventually("the column says why") {
                f.pane.activeTab.columnVC?.columns.last?.problemLabel.stringValue == RemoteErrorText.message(for: FileSystemError(.notFound))
            }
            _ = try await f.server.seedFolder("/gone")
            f.pane.refresh(nil)
            await eventually("the column is empty and says nothing") { f.pane.activeTab.columnVC?.columns.last?.problemLabel.stringValue == "" }
            try await f.server.removeExternally("/gone")
        }
    }

    @Test func itemsLeftOutForTheirNameAreCounted() async throws {
        try await with { f in
            try await f.server.seedRawName("a/b", in: f.local.path)
            f.pane.refresh(nil)
            for mode in [PaneViewMode.list, .icons, .columns] {
                f.pane.setViewMode(mode)
                await eventually("\(mode) counts it") { f.pane.statusBar.testTexts.count.hasSuffix(L10n.f("status.leftOut", 1)) }
            }
        }
    }

    // MARK: Tabs, panes and the session

    @Test func tabsAndTheSessionKeepTheirPlaceOnTheServer() async throws {
        try await with { f in
            await f.listed(["same.txt", "docs"])
            f.wc.newWorkspaceTab(nil)
            #expect(f.location == f.folder)
            f.pane.navigate(to: f.docs)
            await f.listed(["inner.txt"])
            f.wc.switchWorkspace(to: 0)
            #expect(f.location == f.folder)
            await f.listed(["same.txt", "docs"])
            f.wc.newWorkspaceTab(nil)
            f.pane.navigate(to: f.local)
            await f.listed(["same.txt", "docs"])
            #expect(f.wc.window?.representedURL?.path == f.local.path)
            let name = f.local.lastPathComponent
            #expect(f.wc.uiTestWorkspaceTitles == [name, "docs", name])
            #expect(f.wc.switcherEntries().count == 3)
            f.wc.switchWorkspace(to: 1)
            #expect(f.location == f.docs)

            let store = SessionStore(directory: f.support)
            await store.save(SessionSnapshot(windows: [f.wc.workspaceSnapshot()]))
            await store.flush()
            let saved = try #require(await SessionStore(directory: f.support).load()?.windows.first)
            #expect(saved == f.wc.workspaceSnapshot())
            #expect(saved.workspaces.map(WorkspaceManager.location(of:)) == [f.folder, f.docs, FileLocation(onThisMac: f.local)])

            let other = f.anotherWindow()
            other.restoreWorkspaces(saved)
            #expect(other.grid.activePane.activeTab.browser.location == f.docs)
            await f.listed(["inner.txt"], in: other.grid.activePane)
            #expect(other.uiTestWorkspaceTitles == f.wc.uiTestWorkspaceTitles)
            // Saved again, the place is still there
            #expect(other.workspaceSnapshot() == saved)
            other.switchWorkspace(to: 0)
            #expect(other.grid.activePane.activeTab.browser.location == f.folder)
            #expect(other.window?.title == name)
        }
    }

    @Test func aFolderOpenedFromAnotherAppLeavesTheServer() async throws {
        try await with { f in
            await f.listed(["same.txt", "docs"])
            f.wc.openWorkspaceTab(at: f.local.appendingPathComponent("docs"))
            await f.listed(["only-here.txt"])
            f.wc.switchWorkspace(to: 0)
            #expect(f.location == f.folder)
        }
    }

    @Test func theOtherPaneOpensAtTheSamePlaceAndTheTitleNamesBoth() async throws {
        try await with { f in
            f.wc.grid.apply(layout: .dualH)
            let next = try #require(f.wc.grid.nextPane)
            #expect(next.activeTab.browser.location == f.folder)
            next.navigate(to: f.docs)
            await f.listed(["inner.txt"], in: next)
            f.pane.navigate(to: f.local)
            let name = f.local.lastPathComponent
            #expect(f.wc.window?.title == "\(name) | docs")
            // Nothing is copied to the folder of this Mac with the server's path
            f.wc.coordinator.copyToOtherPane([f.local.appendingPathComponent("same.txt")])
            f.wc.grid.cycleFocus()
            #expect(f.wc.window?.title == "docs | \(name)")
            #expect(f.wc.window?.representedURL == nil)
        }
    }

    // MARK: Commands

    /// Everything the menu bar offers, in each view: what cannot run says so, and the rest runs without a file of this Mac
    @Test(arguments: [PaneViewMode.list, .icons, .columns])
    func noCommandOfTheMenuBarActsOnThisMac(mode: PaneViewMode) async throws {
        try await with { f in
            f.pane.setViewMode(mode)
            await f.listed(["same.txt", "docs"])
            f.pane.applyToolSelection([f.server.location(f.local.path + "/same.txt")])
            var actions: Set<Selector> = []
            func collect(_ menu: NSMenu) {
                for item in menu.items {
                    if let action = item.action { actions.insert(action) }
                    if let submenu = item.submenu { collect(submenu) }
                }
            }
            collect(MainMenu.build())
            let content = try #require(f.pane.children.first { $0 is any LocationAwareView && $0.view.superview != nil })
            var gated = 0
            for action in actions {
                let chain: [NSObject] = [content, f.pane, f.wc.grid, f.wc]
                guard let target = chain.first(where: { $0.responds(to: action) }) else { continue }
                let item = NSMenuItem(title: "x", action: action, keyEquivalent: "")
                let enabled = (target as? any NSMenuItemValidation)?.validateMenuItem(item) ?? true
                guard let reason = RemoteGate.reasons[action] else { continue }
                gated += 1
                #expect(!enabled, "\(action)")
                #expect(said { target.perform(action, with: item) } == [reason], "\(action)")
            }
            #expect(gated > 12)
            #expect(f.wc.window?.attachedSheet == nil)
            #expect(f.location == f.folder)
        }
    }

    @Test func theTrashAndHomeOfThisMacAreAStepAwayAndBack() async throws {
        try await with { f in
            await f.listed(["same.txt", "docs"])
            #expect(TrashLocation.trash(for: f.location) == TrashLocation.userTrash)
            f.pane.navigate(to: f.local)
            let menu = try #require(f.wc.deck.historyMenu(forward: false))
            #expect(menu.items.map(\.title) == [f.local.lastPathComponent])
            #expect(f.wc.deckHistory(forward: false) == [f.folder])
            f.wc.deckJumpHistory(forward: false, index: 0)
            #expect(f.location == f.folder)
            await f.listed(["same.txt", "docs"])
        }
    }

    @Test func theStashIsNotEmptiedIntoTheFolderOfThisMacWithTheSamePath() async throws {
        try await with { f in
            let file = f.support.appendingPathComponent("stashed.txt")
            try FaultFixture.write(to: file)
            f.wc.stashShelf.add([file])
            await eventually("stashed") { f.wc.stashShelf.items.count == 1 }
            // This kernel has no nodes, so the transfer is asked for and fails
            f.wc.stashShelf.perform(.moveHere)
            let runs = await f.wc.kernel.projections()
            for await run in runs where run.state.isTerminal { break }
            #expect(f.wc.stashShelf.items.count == 1, "it stays on the shelf until it has landed")
            #expect(FileManager.default.fileExists(atPath: file.path))
        }
    }

    @Test func aScriptIsToldWhatItCannotDoOnAServer() async throws {
        try await with { f in
            await f.listed(["same.txt", "docs"])
            f.pane.applyToolSelection([f.docs])
            let pane = ScriptBrowserWindow(f.wc).activePane
            // The path is one of this Mac, and the pane does not show it
            #expect(scriptErrors { pane.selectedItems = [f.local.appendingPathComponent("same.txt")] } == [-1728])
            #expect(f.pane.currentSelectedItems().map(\.name) == ["docs"])
            #expect(scriptErrors { pane.selectedItems = [] }.isEmpty)
            #expect(f.pane.currentSelectedItems().isEmpty)
            #expect(scriptErrors { pane.location = nil } == [-50])
            #expect(f.location == f.folder)
            #expect(scriptErrors { pane.location = f.local }.isEmpty)
            #expect(f.location == FileLocation(onThisMac: f.local))
            #expect(pane.location?.path == f.local.path)
        }
    }

    // MARK: Without a connection

    /// What a session of a later version meets in this one
    @Test func aPlaceWhoseConnectionIsMissingStaysAndSaysWhy() async throws {
        let place = InMemoryFileSystem().location("etc")
        await #expect(throws: FileSystemError.self) { _ = try await AppFileSystems().provider(for: place) }
        let pane = PaneViewController(location: place)
        var messages: [String] = []
        pane.activeTab.model.addOnError { messages.append($0) }
        _ = pane.view
        await eventually("the pane says why") { messages == [L10n.t("remote.noConnection")] }
        #expect(pane.activeTab.model.items.isEmpty)
        let saved = pane.sessionPane()
        #expect(saved.tab.location == place && saved.tab.path.isEmpty)
        pane.restoreSession(saved)
        #expect(pane.sessionPane() == saved)
    }

    @Test func aNewWindowOpensAtTheServersFolderOnlyWhenAskedTo() {
        let place = InMemoryFileSystem().location("etc")
        let home = FileLocation(onThisMac: FileManager.default.homeDirectoryForCurrentUser)
        #expect(AppDelegate.newWindowFolder(current: place, options: WindowOptions(newWindow: .current)) == place)
        #expect(AppDelegate.newWindowFolder(current: place, options: WindowOptions()) == home)
        #expect(AppDelegate.newWindowFolder(current: nil, options: WindowOptions(newWindow: .current)) == home)
    }
}
