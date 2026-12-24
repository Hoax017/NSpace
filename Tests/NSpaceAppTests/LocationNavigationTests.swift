import AppKit
import NSpaceContracts
import NSpaceTestSupport
import SessionStore
import Testing
@testable import NSpaceApp

/// History, breadcrumb, path field and saved tabs over locations of this Mac and of a server
@MainActor @Suite struct LocationNavigationTests {
    private let connection = ConnectionID()

    private func remote(_ names: String...) -> FileLocation {
        .remote(RemoteLocation(connection: connection, components: names.map { .init(name: RemoteName($0)!) }))
    }

    private func local(_ path: String) -> FileLocation { FileLocation(onThisMac: URL(fileURLWithPath: path)) }

    @Test func historyCrossesFromThisMacToAServerAndBack() {
        let state = BrowserState(location: local("/usr"))
        state.navigate(to: remote("srv", "www"))
        #expect(state.goUp() == remote("srv"))
        #expect(state.goUp() == remote())
        #expect(!state.canGoUp)
        #expect(state.goUp() == nil)
        #expect(state.backHistory == [remote("srv"), remote("srv", "www"), local("/usr")])
        #expect(state.jumpBack(to: 2) == local("/usr"))
        #expect(state.forwardHistory == [remote("srv", "www"), remote("srv"), remote()])
        #expect(state.goForward() == remote("srv", "www"))
    }

    @Test func anotherSpellingOfTheSameFolderIsNotANewStep() {
        let state = BrowserState(location: local("/usr/lib"))
        state.navigate(to: FileLocation(onThisMac: URL(fileURLWithPath: "/usr/lib/", isDirectory: true)))
        state.navigate(to: local("/usr/./lib"))
        #expect(!state.canGoBack)
        // The same path on a server is another folder
        state.navigate(to: remote("usr", "lib"))
        #expect(state.canGoBack)
    }

    @Test func goingUpStopsAtTheRootOfThisMac() {
        let state = BrowserState(location: local("/usr"))
        #expect(state.goUp() == local("/"))
        #expect(state.goUp() == nil)
    }

    @Test func theBreadcrumbHasOneLevelPerFolder() {
        #expect(BreadcrumbBar.ancestry(of: local("/usr/lib")) == [local("/"), local("/usr"), local("/usr/lib")])
        #expect(BreadcrumbBar.ancestry(of: local("/")) == [local("/")])
        #expect(BreadcrumbBar.ancestry(of: remote("srv", "www")) == [remote(), remote("srv"), remote("srv", "www")])
    }

    @Test func aPathTypedOnAServerStaysOnThatServer() throws {
        let here = try #require(remote("srv", "www").remote)
        func place(_ text: String) -> FileLocation? { PathEditorField.remotePlace(text, from: here).map(FileLocation.remote) }
        #expect(place("/etc/hosts") == remote("etc", "hosts"))
        #expect(place("logs/") == remote("srv", "www", "logs"))
        #expect(place("../../../../x/./y") == remote("x", "y"))
        #expect(place("/") == remote())
        #expect(place("/a/\u{301}b") == remote("a", "\u{301}b"))
        #expect(place("a\0b") == nil)
    }

    @Test func aTypedPathIsAskedOfTheFileSystemItBelongsTo() async throws {
        // This Mac's resolver knows no server: an error is shown, and no file of this Mac is looked up
        let here = try #require(remote("srv").remote)
        guard case .failed = await PathEditorField.resolve("/usr", from: here, Engines.fileSystems) else {
            Issue.record("a path on a server was found on this Mac")
            return
        }
        #expect(await PathEditorField.resolve("  ", from: here, Engines.fileSystems) == .empty)
    }

    @Test func savedTabsReopenTheirFolderOrTheHomeFolder() {
        let home = FileLocation(onThisMac: FileManager.default.homeDirectoryForCurrentUser)
        #expect(PaneViewController.restoredLocation(of: SessionTab(path: "/usr")) == local("/usr"))
        #expect(PaneViewController.restoredLocation(of: SessionTab(path: "/no-such-folder")) == home)
        // Until V2f, when the rest of the pane no longer needs a URL
        #expect(PaneViewController.restoredLocation(of: SessionTab(location: remote("srv"))) == home)
    }

    @Test func aWorkspaceOnAServerIsNamedAfterItsFolderAndHasNoLocalPath() {
        func window(_ location: FileLocation) -> SessionWindow {
            SessionWindow(layoutRaw: 1, panes: [SessionPane(tab: SessionTab(location: location))], activePaneIndex: 0)
        }
        #expect(WorkspaceManager.title(of: window(remote("srv", "www"))) == "www")
        #expect(WorkspaceManager.path(of: window(remote("srv", "www"))) == nil)
        #expect(WorkspaceManager.title(of: window(local("/usr/lib"))) == "lib")
        #expect(WorkspaceManager.path(of: window(local("/usr/lib"))) == "/usr/lib")
    }
}
