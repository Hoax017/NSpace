import AppKit
import NSpaceContracts
import NSpaceKernel
import NSpaceTestSupport
import SidePanel
import Testing
@testable import NSpaceApp

private struct OneServer: FileSystemResolving {
    let server: InMemoryFileSystem
    func provider(for location: FileLocation) async throws -> any FileSystemProvider {
        guard location.remote != nil else { throw FileSystemError(.notFound, at: location) }
        return server
    }
}

private enum Kind: CaseIterable { case list, icons, columns }

/// What each command does when the folder shown is on a server. Serialized: what is said on screen goes through one place.
@MainActor @Suite(.serialized) struct RemoteGateTests {
    typealias Reason = RemoteGate.Reason

    // MARK: Set-up

    private func server() async throws -> InMemoryFileSystem {
        let server = InMemoryFileSystem()
        _ = try await server.seed("a.txt", "12345")
        _ = try await server.seed("b.zip")
        _ = try await server.seedFolder("docs")
        return server
    }

    private func coordinator() -> FileOpsCoordinator {
        FileOpsCoordinator(kernel: OperationKernel(), grid: PaneGridController(initialDirectory: URL(fileURLWithPath: "/")))
    }

    /// A view that shows the root of the server
    private func show(_ kind: Kind, _ server: InMemoryFileSystem, _ coordinator: FileOpsCoordinator) async -> any LocationAwareView {
        let model = DirectoryViewModel(location: server.root, fileSystems: OneServer(server: server))
        switch kind {
        case .list:
            let view = FileListViewController(model: model)
            view.coordinator = coordinator
            _ = view.view
            await eventually("listed") { model.items.count == 3 }
            return view
        case .icons:
            let view = FileIconGridViewController(model: model)
            view.coordinator = coordinator
            _ = view.view
            model.reload()   // The list, which a pane always has, does it there
            await eventually("listed") { model.items.count == 3 }
            return view
        case .columns:
            let view = FileColumnViewController(model: model)
            view.coordinator = coordinator
            _ = view.view
            view.showDirectory(server.root)
            await eventually("listed") { view.columns.last?.items.count == 3 }
            return view
        }
    }

    private func select(_ names: [String], in view: any LocationAwareView, _ server: InMemoryFileSystem) async {
        let locations = names.map(server.location)
        switch view {
        case let view as FileListViewController: view.select(locations)
        case let view as FileIconGridViewController: view.select(locations)
        case let view as FileColumnViewController: view.select(locations)
        default: Issue.record("unknown view")
        }
        await eventually("selected") { Set(view.selectedItems.map(\.name)) == Set(names) }
    }

    /// Runs the body and returns the reasons shown on screen
    private func said(_ body: () -> Void) -> [Reason] {
        let real = RemoteGate.announce
        defer { RemoteGate.announce = real }
        var heard: [Reason] = []
        RemoteGate.announce = { reason, _ in heard.append(reason) }
        body()
        return heard
    }

    private func entry(_ action: Selector) -> NSMenuItem { NSMenuItem(title: "x", action: action, keyEquivalent: "") }

    // MARK: Commands of the three views

    @Test func everyGatedCommandIsDisabledWithItsReasonAndSaysItWhenAKeyReachesIt() async throws {
        let server = try await server()
        let coordinator = coordinator()
        for kind in Kind.allCases {
            let view = await show(kind, server, coordinator)
            await select(["b.zip"], in: view, server)
            #expect(view.selectedURLs.isEmpty)
            let commands = RemoteGate.reasons.filter { view.responds(to: $0.key) }
            // The list has all of them, the others lack AirDrop and Extract To
            #expect(commands.count >= 6, "\(kind)")
            for (action, reason) in commands {
                let item = entry(action)
                #expect((view as? NSMenuItemValidation)?.validateMenuItem(item) == false, "\(kind) \(action)")
                #expect(item.toolTip == reason.text, "\(kind) \(action)")
                #expect(item.accessibilityHelp() == reason.text, "\(kind) \(action)")
                item.representedObject = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
                #expect(said { view.perform(action, with: item) } == [reason], "\(kind) \(action)")
            }
        }
        #expect(await server.tree().count == 3)
    }

    @Test func aFolderOpensInThePaneAndAFileInItsApp() async throws {
        let server = try await server()
        let coordinator = coordinator()
        let dir = try FaultFixture.tempDir("nspace-remotegate")
        defer { FaultFixture.remove(dir) }
        let editing = RemoteEditing(directory: dir.appendingPathComponent("Edits"), fileSystems: OneServer(server: server))
        coordinator.ownRemoteEditing = editing
        var opened: [(name: String, app: URL?)] = []
        editing.opener = { opened.append(($0.lastPathComponent, $1)) }
        let open = #selector(FileListViewController.openSelected(_:)), with = #selector(FileListViewController.openWithApp(_:))
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        for kind in Kind.allCases {
            let view = await show(kind, server, coordinator)
            var visited: [FileLocation] = []
            (view as? FileListViewController)?.onNavigate = { visited.append($0) }
            (view as? FileIconGridViewController)?.onNavigate = { visited.append($0) }
            (view as? FileColumnViewController)?.onNavigate = { visited.append($0) }

            await select(["docs"], in: view, server)
            visited = []
            #expect((view as? NSMenuItemValidation)?.validateMenuItem(entry(open)) == true, "\(kind)")
            #expect(said { view.perform(open, with: nil) }.isEmpty, "\(kind)")
            #expect(visited == [server.location("docs")], "\(kind)")
            let folderEntry = entry(with)
            #expect((view as? NSMenuItemValidation)?.validateMenuItem(folderEntry) == false, "\(kind)")
            #expect(folderEntry.toolTip == Reason.localOnly.text, "\(kind)")

            await select(["a.txt"], in: view, server)
            visited = []
            opened = []
            #expect((view as? NSMenuItemValidation)?.validateMenuItem(entry(open)) == true, "\(kind)")
            #expect(said { view.perform(open, with: nil) }.isEmpty, "\(kind)")
            await eventually("opened") { opened.count == 1 && editing.downloads.isEmpty }
            let item = entry(with)
            item.representedObject = textEdit
            #expect((view as? NSMenuItemValidation)?.validateMenuItem(item) == true, "\(kind)")
            #expect(said { view.perform(with, with: item) }.isEmpty, "\(kind)")
            await eventually("opened in an app") { opened.count == 2 && editing.downloads.isEmpty }
            #expect(opened.map(\.name) == ["a.txt", "a.txt"], "\(kind)")
            #expect(opened.map(\.app) == [nil, textEdit], "\(kind)")
            #expect(visited.isEmpty, "\(kind)")
        }
    }

    @Test func aLinkDoesNotOpenYetAndNothingOpensWithoutTheServer() {
        let place = InMemoryFileSystem().root, open = #selector(FileListViewController.openSelected(_:))
        func item(link: Bool) -> FileItem {
            FileItem(location: .remote(RemoteLocation(connection: place.remote!.connection).appending(RemoteName("a")!)), name: "a", isDirectory: false,
                     isPackage: false, isSymlink: link, isHidden: false, size: 1, modified: nil, created: nil, contentTypeID: nil)
        }
        #expect(RemoteGate.reason(for: open, folder: place, isReachable: true, selection: [item(link: true)]) == .notYet)
        #expect(RemoteGate.reason(for: open, folder: place, isReachable: true, selection: [item(link: false)]) == nil)
        #expect(RemoteGate.reason(for: open, folder: place, isReachable: false, selection: [item(link: false)]) == .offline)
        #expect(RemoteGate.reason(for: open, folder: place, isReachable: false, selection: []) == nil)
        let menu = FileContextMenuBuilder.menu(selection: [item(link: true)], folder: place, target: NSObject())
        #expect(menu.items.first { $0.identifier?.rawValue == "openWith" }?.toolTip == Reason.notYet.text)
    }

    @Test func theContextMenuKeepsItsEntriesAndGraysThem() async throws {
        let server = try await server()
        let coordinator = coordinator()
        let view = await show(.list, server, coordinator)
        await select(["b.zip"], in: view, server)
        let zip = FileContextMenuBuilder.menu(selection: view.selectedItems, folder: server.root, target: view)
        await select(["docs"], in: view, server)
        let folder = FileContextMenuBuilder.menu(selection: view.selectedItems, folder: server.root, target: view)
        let blank = FileContextMenuBuilder.menu(selection: [], folder: server.root, target: view)

        func check(_ menu: NSMenu, _ ids: [String]) {
            for id in ids {
                let item = menu.items.first { $0.identifier?.rawValue == id }
                #expect(item != nil, "\(id) is shown")
                #expect(item?.submenu == nil && item?.isEnabled == false, "\(id) is disabled")
                #expect(item?.toolTip == Reason.localOnly.text, "\(id) says why")
                #expect(item?.accessibilityHelp() == Reason.localOnly.text, "\(id) says why to VoiceOver")
            }
        }
        check(zip, ["tags", "editComment", "fileColor"])
        check(folder, ["openWith", "editFolderIcon"])
        // By its name: there is no file on this Mac to ask about
        let apps = try #require(zip.items.first { $0.identifier?.rawValue == "openWith" }?.submenu)
        #expect(apps.items.last?.action == #selector(FileListViewController.openWithOther(_:)))
        #expect(apps.items.contains { $0.action == #selector(FileListViewController.openWithApp(_:)) })
        check(blank, ["filterByTag", "sortByTags"])
        let ids = Set(zip.items.compactMap { $0.identifier?.rawValue })
        #expect(ids.isSuperset(of: ["compress", "compressWithPassword", "extract", "extractTo", "browseArchive", "moveToTrash", "hideItems"]))
    }

    @Test func dragsOfRemoteItemsCarryNoFileAndTheMetadataStaysEmpty() async throws {
        let server = try await server()
        let coordinator = coordinator()
        let list = try #require(await show(.list, server, coordinator) as? FileListViewController)
        for row in 0..<list.tableView.numberOfRows {
            let writer = try #require(list.tableView(list.tableView, pasteboardWriterForRow: row) as? NSPasteboardItem)
            #expect(writer.types == [ItemPasteboard.remoteType], "no path, no URL and no text for other apps")
        }
        #expect(list.model.metadata.isEmpty)
    }

    // MARK: Tools of the window

    @Test func theWindowsToolsFollowTheFolderShownAndLoseTheirReasonOnThisMac() async throws {
        let server = try await server()
        let pane = PaneViewController(directory: URL(fileURLWithPath: "/usr"))
        let tools = RemoteGate.reasons.filter {
            MainWindowController.instancesRespond(to: $0.key) && !FileListViewController.instancesRespond(to: $0.key)
        }
        #expect(tools.count == 17)
        for (action, reason) in tools {
            let item = entry(action)
            #expect(!RemoteGate.disables(item, for: pane.toolRefusal(of: action)), "\(action) on this Mac")
            #expect(item.toolTip == nil)
            pane.activeTab.model.navigate(to: server.root)
            #expect(RemoteGate.disables(item, for: pane.toolRefusal(of: action)), "\(action) on a server")
            #expect(item.toolTip == reason.text)
            #expect(item.accessibilityHelp() == reason.text)
            pane.activeTab.model.navigate(to: FileLocation(onThisMac: URL(fileURLWithPath: "/usr")))
            #expect(!RemoteGate.disables(item, for: pane.toolRefusal(of: action)), "\(action) back on this Mac")
            #expect(item.toolTip == nil)
            #expect(item.accessibilityHelp() ?? "" == "")
        }
        // What needs no file stays
        for action in [#selector(MainWindowController.copySelectedNames(_:)), #selector(MainWindowController.showSelectByPattern(_:)),
                       #selector(MainWindowController.showRenameLog(_:)), #selector(MainWindowController.showSearchGlobal(_:))] {
            #expect(RemoteGate.reason(for: action, folder: server.root, isReachable: true, selection: []) == nil)
        }
    }

    /// What works on a server waits for it, and what will never work there keeps saying so
    @Test func aCommandThatNeedsTheServerSaysThatItIsAway() {
        let place = InMemoryFileSystem().root, mac = FileLocation(onThisMac: URL(fileURLWithPath: "/usr"))
        for action in RemoteGate.needsServer {
            #expect(RemoteGate.reason(for: action, folder: place, isReachable: false, selection: []) == .offline, "\(action)")
            #expect(RemoteGate.reason(for: action, folder: place, isReachable: true, selection: []) == nil, "\(action)")
            #expect(RemoteGate.reason(for: action, folder: mac, isReachable: false, selection: []) == nil, "\(action)")
        }
        let look = #selector(FileListViewController.toggleQuickLook(_:))
        #expect(RemoteGate.reason(for: look, folder: place, isReachable: false, selection: []) != .offline)
        // The ways back stay open
        for action in [#selector(PaneViewController.refresh(_:)), #selector(PaneViewController.reconnect(_:)), #selector(PaneViewController.goBack(_:))] {
            #expect(RemoteGate.reason(for: action, folder: place, isReachable: false, selection: []) == nil, "\(action)")
        }
        let item = entry(#selector(FileListViewController.newFolderHere(_:)))
        #expect(RemoteGate.disables(item, for: .offline))
        #expect(item.toolTip == Reason.offline.text)
        #expect(!RemoteGate.disables(item, for: nil))
        #expect(item.toolTip == nil)
    }

    @Test func anotherPaneOnAServerTakesACopyWhileItCanBeReached() async throws {
        let dir = try FaultFixture.tempDir("nspace-remotegate")
        defer { FaultFixture.remove(dir) }
        let grid = PaneGridController(initialDirectory: dir)
        _ = grid.view
        grid.apply(layout: try #require(PaneLayout.allCases.first { $0.paneCount == 2 }))
        let coordinator = FileOpsCoordinator(kernel: OperationKernel(), grid: grid)
        let list = FileListViewController(model: DirectoryViewModel(directory: dir))
        list.coordinator = coordinator
        let copy = #selector(FileListViewController.copyToOtherPane(_:))
        #expect(list.refusal(of: copy) == nil)
        let other = try #require(grid.nextPane).activeTab.browser
        // No such connection, so this server is out of reach
        other.navigate(to: InMemoryFileSystem().root)
        let model = try #require(grid.nextPane).activeTab.model
        #expect((list.refusal(of: copy) == nil) == model.isServerReachable)
        #expect(list.refusal(of: #selector(FileListViewController.copyItems(_:))) == nil)
        _ = other.goBack()
    }

    @Test func aSelectionThatIsPartlyRemoteIsNeverCutDown() {
        let local = FileItem(url: URL(fileURLWithPath: "/usr/a"), name: "a", isDirectory: false, isPackage: false, isSymlink: false,
                             isHidden: false, size: 1, modified: nil, created: nil, contentTypeID: nil)
        #expect(RemoteGate.localURLs(of: [local]) == [URL(fileURLWithPath: "/usr/a")])
        #expect(RemoteGate.localURLs(of: [local, remoteItem("b")]) == nil)
    }

    // MARK: Buttons

    @Test func deckAndPanelButtonsShowTheReasonInPlaceOfTheirName() throws {
        let deck = TopDeckView()
        deck.validateActions(hasSelection: true) { RemoteGate.reasons[$0] }
        for button in deck.testActionButtons {
            #expect(!button.isEnabled)
            #expect(button.toolTip == Reason.localOnly.text)
            #expect(button.accessibilityHelp() == Reason.localOnly.text)
        }
        deck.validateActions(hasSelection: true)
        #expect(deck.testActionButtons.map(\.isEnabled) == [true, true])
        #expect(deck.testActionButtons.map(\.toolTip) == [L10n.t("toolbar.airdrop"), L10n.t("toolbar.terminal")])

        let panel = PreviewSectionView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        panel.drawsPreview = false
        panel.setAvailability({ RemoteGate.reasons[$0.selector] == nil }, refusal: { RemoteGate.reasons[$0.selector] })
        #expect(!panel.testActionButtons.isEmpty)
        for (id, button) in zip(panel.testActionIDs, panel.testActionButtons) {
            let action = try #require(PanelAction.action(id))
            #expect(button.toolTip == RemoteGate.reasons[action.selector]?.text ?? L10n.t(action.titleKey), "\(id)")
        }
    }

    // MARK: Information and stores kept by path

    private func remoteItem(_ name: String, folder: Bool = false, size: Int64? = 5) -> FileItem {
        FileItem(location: InMemoryFileSystem().location("srv/" + name), name: name, isDirectory: folder, isPackage: folder,
                 isSymlink: false, isHidden: false, size: size, modified: nil, created: nil, added: nil, contentTypeID: nil)
    }

    @Test func getInfoAndTheSidePanelTellWhatTheListingSays() {
        let item = remoteItem("a.txt")
        let facts = InfoPanel.remoteFacts(for: item, at: item.location).map(\.value)
        #expect(facts == [L10n.t("kind.document"), Formatters.size.string(fromByteCount: 5), "—", "—", "/srv/a.txt"])

        let inspector = InspectorSectionView(frame: .zero)
        inspector.show(selection: [item], folder: item.location.parent!)
        #expect(inspector.testHeader == "a.txt")
        #expect(inspector.testRows.contains("/srv/a.txt"))
        inspector.show(selection: [item, remoteItem("d", folder: true, size: nil)], folder: item.location.parent!)
        #expect(inspector.testRows.last == L10n.f("inspector.atLeast", Formatters.size.string(fromByteCount: 5)))

        let preview = PreviewSectionView(frame: .zero)
        preview.drawsPreview = false
        preview.show(PreviewSubject(selection: [item]))
        #expect(preview.testName == "a.txt")
        #expect(preview.testMessage == Reason.localOnly.text)
    }

    @Test func iconsOfRemotePackagesComeFromTheirType() {
        let app = remoteItem("X.app", folder: true)
        #expect(Formatters.icon(for: app).isValid)
        #expect(Formatters.fullIcon(for: app).isValid)
        #expect(Formatters.customIcon(for: app).isValid)
    }

    @Test func aServerHasNoTrashOfThisMac() {
        #expect(!TrashLocation.isInsideTrash(InMemoryFileSystem().location(".Trash/a")))
    }

    @Test func selectByPatternWorksOnAServer() async throws {
        let server = try await server()
        let list = try #require(await show(.list, server, coordinator()) as? FileListViewController)
        let model = SelectByPatternModel(items: list.model.items, selected: [])
        model.text = "*.txt"
        #expect(model.result == [server.location("a.txt")])
        list.select(model.result)
        #expect(list.selectedItems.map(\.name) == ["a.txt"])
    }

    /// The selection is kept across a reload by location, and an item can be revealed once its folder has loaded
    @Test func theSelectionAndARevealUseLocations() async throws {
        let server = try await server()
        let list = try #require(await show(.list, server, coordinator()) as? FileListViewController)
        list.select([server.location("a.txt")])
        _ = try await server.seed("0.txt")
        list.model.reload()
        await eventually("reloaded") { list.model.items.count == 4 }
        #expect(list.selectedItems.map(\.name) == ["a.txt"])
        list.prepareReveal(server.location("b.zip"), rename: false)
        list.model.reload()
        await eventually("revealed") { list.selectedItems.map(\.name) == ["b.zip"] }
    }
}
