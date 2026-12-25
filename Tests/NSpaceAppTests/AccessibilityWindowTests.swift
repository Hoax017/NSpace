import AppKit
import ArchivePasswords
import BatchRename
import Connections
import CoreGraphics
import FolderSync
import NSpaceContracts
import NSpaceKernel
import NSpaceTestSupport
import OperationHistory
import PhotoLibrary
import Scheduler
import Testing
import ViewStyles
@testable import NSpaceApp

private final class MemorySecrets: SecretStore, @unchecked Sendable {
    func read() throws -> Data? { nil }
    func write(_ data: Data) throws {}
    func delete() throws {}
}

private struct NoPhotos: PhotoLibraryProviding {
    func access() -> PhotoAccess { .denied }
    func requestAccess() async -> PhotoAccess { .denied }
    func collections() async throws -> [PhotoCollection] { [] }
    func assets(in collection: PhotoCollection) async throws -> [PhotoAsset] { [] }
    func thumbnail(of asset: PhotoAsset, side: CGFloat) async -> CGImage? { nil }
    func originalFilename(of asset: PhotoAsset) async throws -> String { "" }
    func writeOriginal(of asset: PhotoAsset, to url: URL) async throws {}
}

/// A window on a folder with a file, a folder, a hidden file and a tag. Nothing shows on screen.
@MainActor final class AccessibilityBench {
    let dir: URL
    let support: URL
    let defaults: ScratchDefaults
    let wc: MainWindowController

    init() throws {
        dir = try FaultFixture.tempDir("nspace-ax").resolvingSymlinksInPath()
        support = try FaultFixture.tempDir("nspace-ax-support")
        defaults = try ScratchDefaults()
        for name in ["a.txt", ".hidden", "docs/inner.txt", "docs/deep/x.txt"] { try FaultFixture.write(to: dir.appendingPathComponent(name)) }
        wc = MainWindowController(kernel: OperationKernel(), initialLocation: FileLocation(onThisMac: dir),
                                  supportDirectory: support, defaults: defaults.defaults)
        wc.window?.isReleasedWhenClosed = false
    }

    var pane: PaneViewController { wc.grid.activePane }
    var root: NSView { wc.window!.contentView! }

    func listed() async { #expect(await eventually { pane.toolItems.count == 2 }) }

    func close() {
        wc.grid.visiblePanes.forEach { $0.activeTab.model.stopWatching() }
        wc.teardown()
        wc.window?.close()
        defaults.remove()
        FaultFixture.remove(dir)
        FaultFixture.remove(support)
    }
}

@MainActor func withAccessibilityBench(_ body: (AccessibilityBench) async throws -> Void) async throws {
    let bench = try AccessibilityBench()
    defer { bench.close() }
    try await body(bench)
}

/// Every window of the app, against the rules of `AccessibilityAudit`. A new window gets a line here.
@MainActor @Suite(.serialized) struct AccessibilityWindowTests {
    private func check(_ window: NSWindow?, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
        window?.contentView?.layoutSubtreeIfNeeded()
        let problems = AccessibilityAudit.problems(in: window)
        #expect(problems.isEmpty, "\(what):\n\(problems.joined(separator: "\n"))", sourceLocation: sourceLocation)
    }

    private func check(_ view: NSView, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let problems = AccessibilityAudit.problems(in: view)
        #expect(problems.isEmpty, "\(what):\n\(problems.joined(separator: "\n"))", sourceLocation: sourceLocation)
    }

    /// The rules find what they are for, or all the tests below would pass on anything
    @Test func theAuditFindsWhatHasNoName() {
        final class Clickable: NSView { override func mouseDown(with event: NSEvent) {} }
        let button = NSButton(image: NSImage(size: NSSize(width: 8, height: 8)), target: nil, action: nil)
        let popup = NSPopUpButton()
        popup.addItems(withTitles: ["Name", "Date"])
        let segments = NSSegmentedControl(images: [NSImage(size: NSSize(width: 8, height: 8))], trackingMode: .momentary, target: nil, action: nil)
        let bare: [NSView] = [button, popup, segments, NSTextField(string: ""), NSTableView(), NSProgressIndicator(), NSSlider(), NSTextView(),
                              NSImageView(image: NSImage(size: NSSize(width: 8, height: 8))), Clickable()]
        for view in bare {
            let root = NSView()
            root.addSubview(view)
            #expect(AccessibilityAudit.problems(in: root).count == 1, "\(type(of: view))")
        }
        for view in [button, popup, NSSlider(), NSTableView()] as [NSView] {
            view.setAccessibilityLabel("name")
            #expect(AccessibilityAudit.problems(in: view).isEmpty)
        }
    }

    @Test func theMainWindow() async throws {
        try await withAccessibilityBench { bench in
            bench.wc.window?.setContentSize(NSSize(width: 1100, height: 700))
            await bench.listed()
            for layout in PaneLayout.allCases { bench.wc.grid.apply(layout: layout) }
            bench.wc.grid.apply(layout: .single)
            for mode in [PaneViewMode.list, .icons, .columns] {
                bench.pane.setViewMode(mode)
                bench.root.layoutSubtreeIfNeeded()
                check(bench.wc.window, "\(mode)")
            }
            bench.wc.detail.setPreview(visible: true)
            bench.wc.detail.setInspector(visible: true)
            defer {
                bench.wc.detail.setPreview(visible: false)
                bench.wc.detail.setInspector(visible: false)
            }
            check(bench.wc.window, "side panel")
        }
    }

    @Test func theSettings() {
        check(SettingsWindowController.shared.window, "settings")
    }

    @Test func theSearchPanelAndTheQuickPanels() throws {
        check(AccessibilityAudit.window(of: SearchPanelController.shared), "search")
        let list = QuickListView()
        list.show([QuickRow(id: "1", title: "One", symbol: "folder")])
        check(list, "quick list")
    }

    @Test func theTaskList() {
        check(ProgressWindowController.shared.window, "tasks")
        for kind in [OperationSpec.Kind.copy, .trash, .compress] {
            let row = ProgressRowView(kind: kind), id = UUID()
            for state in [RunState.pending, .running, .completed, .cancelled, .failed(message: "No space", errorClass: .transient)] {
                row.update(OperationProjection(id: id, kind: kind, state: state, filesDone: 0, filesTotal: 1, bytesDone: 0, bytesTotal: 0, currentPath: nil),
                           entry: TaskEntry(id: id, phase: .active, priority: .normal, canPause: true), rate: nil)
                check(row, "\(kind) \(state)")
            }
        }
    }

    @Test func theToolSheets() throws {
        let dir = try FaultFixture.tempDir("nspace-ax-sheets")
        defer { FaultFixture.remove(dir) }
        let file = dir.appendingPathComponent("a.txt")
        try FaultFixture.write(to: file)
        let host = NSWindow()
        host.isReleasedWhenClosed = false
        let coordinator = FileOpsCoordinator(kernel: OperationKernel(), grid: PaneGridController(initialDirectory: dir))
        let renames = RenameStore(directory: dir)
        let ops = BatchRenameOps(coordinator: coordinator, store: renames)
        let steps: [RenameStep] = [.replace(ReplaceStep(find: "", replacement: ""))]
        let sheets: [(String, Any)] = [
            ("batch rename", BatchRenameSheetController(items: [], steps: steps, ops: ops, store: renames, host: host)),
            ("quick rename", QuickRenameSheetController(sources: [file], ops: ops, host: host)),
            ("rename log", RenameLogSheetController(ops: ops, store: renames, host: host)),
            ("hash", FileHashSheetController(files: [file], host: host)),
            ("convert images", ImageConvertSheetController(sources: [file], coordinator: coordinator, host: host)),
            ("folder sync", FolderSyncSheetController(coordinator: coordinator, store: SyncPresetStore(directory: dir), host: host)),
            ("history", OperationHistorySheetController(coordinator: coordinator, store: HistoryStore(directory: dir), host: host)),
            ("select by pattern", SelectByPatternSheetController(items: [], selected: [], host: host, apply: { _ in })),
            ("view styles", ViewStyleManagerSheet(store: ViewStyleStore(directory: dir), host: host)),
            ("archive passwords", ArchivePasswordsSheetController(list: PasswordList(store: MemorySecrets()), host: host)),
            ("tags", TagPickerSheet(state: TagPickerState(selection: [[]], known: []), title: "Tags", onApply: { _ in })),
            ("comment", CommentSheet(start: CommentEditStart(comments: ["a", "b"]), title: "Comment", onSave: { _ in })),
            ("folder icon", FolderIconSheet(title: "Icon", onApply: { _ in })),
        ]
        for (name, sheet) in sheets { check(AccessibilityAudit.window(of: sheet), name) }
    }

    @Test func theInformationPanel() async throws {
        try await withAccessibilityBench { bench in
            check(InfoPanel.buildContent(for: bench.dir.appendingPathComponent("a.txt")), "information")
        }
    }

    @Test func theWindowsOfTheirOwn() throws {
        let archive = ArchiveBrowserWindowController(archive: URL(fileURLWithPath: "/tmp/none.zip"), coordinator: nil)
        check(archive.window, "archive")
        check(PhotosBrowserWindowController(library: NoPhotos(), destination: { nil }).window, "photos")
        let file = FileConflict(source: URL(fileURLWithPath: "/a/x"), existing: URL(fileURLWithPath: "/b/x"), bothDirectories: false)
        check(ConflictSheet.uiTestPanel([file], host: NSWindow()), "conflict")
    }
}
