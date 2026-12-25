import AppKit
import BatchRename
import NSpaceContracts

/// The "Batch Tools" submenu, shared by the File menu and the item context menu.
/// Actions have no target: they travel the responder chain to MainWindowController, which knows the active pane in any view mode.
@MainActor
enum BatchToolsMenu {
    static func item() -> NSMenuItem {
        let item = NSMenuItem(title: L10n.t("menu.batchTools"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: nil)
        let menu = NSMenu(title: L10n.t("menu.batchTools"))
        let rename = menu.addItem(withTitle: L10n.t("menu.batchRename"),
                                  action: #selector(MainWindowController.showBatchRename(_:)), keyEquivalent: "")
        KeyBindings.apply("batchRename", to: rename)
        let quick = menu.addItem(withTitle: L10n.t("menu.quickRename"),
                                 action: #selector(MainWindowController.showQuickRename(_:)), keyEquivalent: "")
        KeyBindings.apply("quickRename", to: quick)
        menu.addItem(textMenuItem())
        menu.addItem(withTitle: L10n.t("menu.renameLog"),
                     action: #selector(MainWindowController.showRenameLog(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        let pattern = menu.addItem(withTitle: L10n.t("menu.selectByPattern"),
                                   action: #selector(MainWindowController.showSelectByPattern(_:)), keyEquivalent: "")
        KeyBindings.apply("selectByPattern", to: pattern)
        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.t("menu.mergeFolders"),
                     action: #selector(MainWindowController.showMergeFolders(_:)), keyEquivalent: "")
        menu.addItem(withTitle: L10n.t("menu.flattenFolder"),
                     action: #selector(MainWindowController.showFlattenFolder(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.t("menu.fileHash"),
                     action: #selector(MainWindowController.showFileHash(_:)), keyEquivalent: "")
        menu.addItem(withTitle: L10n.t("menu.imageConvert"),
                     action: #selector(MainWindowController.showImageConvert(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.t("menu.folderSync"),
                     action: #selector(MainWindowController.showFolderSync(_:)), keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// What each entry of the text submenu does to the name, before the extension
    static let textSteps: [(titleKey: String, step: RenameStep)] =
        NameCase.allCases.map { ("rename.case.\($0.rawValue)", .changeCase($0, scope: .stem)) }
        + TextProcess.allCases.map { ("rename.process.\($0.rawValue)", .text($0, scope: .stem)) }

    private static func textMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: L10n.t("menu.textProcessing"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: L10n.t("menu.textProcessing"))
        for (index, entry) in textSteps.enumerated() {
            let textItem = menu.addItem(withTitle: L10n.t(entry.titleKey),
                                        action: #selector(MainWindowController.processSelectedNames(_:)), keyEquivalent: "")
            textItem.tag = index
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.t("menu.copyNames"), action: #selector(MainWindowController.copySelectedNames(_:)), keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// The text copied by Copy Names, one per line
    static func nameList(_ items: [FileItem]) -> String { items.map(\.name).joined(separator: "\n") }

    /// nil = not a batch tool, the caller decides
    static func validate(_ item: NSMenuItem, in window: MainWindowController) -> Bool? {
        switch item.action {
        case #selector(MainWindowController.showBatchRename(_:)), #selector(MainWindowController.processSelectedNames(_:)):
            return window.renamableSelection != nil
        case #selector(MainWindowController.copySelectedNames(_:)):
            return !window.grid.activePane.toolSelection.isEmpty
        case #selector(MainWindowController.showQuickRename(_:)):
            return (window.renamableSelection?.count ?? .max) <= QuickRenameSheetController.itemLimit
        case #selector(MainWindowController.showMergeFolders(_:)):
            return (window.selectedFolders?.count ?? 0) > 1
        case #selector(MainWindowController.showFlattenFolder(_:)):
            return window.selectedFolders?.count == 1
        case #selector(MainWindowController.showFileHash(_:)):
            return !window.grid.activePane.toolSelection.isEmpty
        case #selector(MainWindowController.showImageConvert(_:)):
            return !window.selectedImages.isEmpty
        case #selector(MainWindowController.showCompressWithPassword(_:)):
            return !window.grid.activePane.toolSelection.isEmpty
        case #selector(MainWindowController.showArchiveBrowser(_:)):
            return window.selectedArchive != nil
        default:
            return nil
        }
    }
}

extension PaneViewController {
    /// The selection in whichever view mode this pane is showing
    var toolSelection: [FileItem] {
        switch activeTab.viewMode {
        case .list: return activeTab.listVC.selectedItems
        case .icons: return activeTab.iconVC?.selectedItems ?? []
        case .columns: return activeTab.columnVC?.selectedItems ?? []
        }
    }

    /// The column the keyboard is in, whose items are "this folder" in column view
    private var toolColumn: ColumnUnit? {
        guard let view = activeTab.columnVC else { return nil }
        return view.columns.last { $0.location == view.currentLocation }
    }

    /// Everything shown in the current folder, in order
    var toolItems: [FileItem] {
        activeTab.viewMode == .columns ? toolColumn?.items ?? [] : activeTab.model.items
    }

    /// Why a tool of the window cannot run on what this pane shows, or nil when it can
    func toolRefusal(of action: Selector?) -> RemoteGate.Reason? {
        RemoteGate.reason(for: action, folder: contentLocation, isReachable: activeTab.model.isServerReachable, selection: toolSelection)
    }

    /// Replaces the selection in whichever view mode this pane is showing
    func applyToolSelection(_ items: [FileLocation]) {
        switch activeTab.viewMode {
        case .list:
            activeTab.listVC.select(items)
        case .icons:
            activeTab.iconVC?.select(items)
        case .columns:
            guard let column = toolColumn else { return }
            let wanted = Set(items.map { ItemKey($0) })
            let rows = IndexSet(column.items.indices.filter { wanted.contains(ItemKey(column.items[$0])) })
            column.tableView.selectRowIndexes(rows, byExtendingSelection: false)
        }
    }
}

extension MainWindowController {
    func refusal(of action: Selector?) -> RemoteGate.Reason? { grid.activePane.toolRefusal(of: action) }

    /// The selection as files of this Mac. nil, with the reason on screen, when the tool cannot run on it.
    func localToolSelection(for action: Selector) -> [URL]? {
        if let reason = refusal(of: action) {
            RemoteGate.say(reason, in: window)
            return nil
        }
        guard let urls = RemoteGate.localURLs(of: grid.activePane.toolSelection), !urls.isEmpty else {
            NSSound.beep()
            return nil
        }
        return urls
    }

    /// Items a name-changing tool may touch, so of this Mac. The Trash is left out: its names are what Put Back finds items by.
    var renamableSelection: [FileItem]? {
        let selection = grid.activePane.toolSelection
        guard !selection.isEmpty, let urls = RemoteGate.localURLs(of: selection),
              !urls.contains(where: TrashLocation.isInsideTrash) else { return nil }
        return selection
    }

    @objc func showBatchRename(_ sender: Any?) {
        guard localToolSelection(for: #selector(showBatchRename(_:))) != nil else { return }
        guard let items = renamableSelection, let window else { NSSound.beep(); return }
        BatchRenameSheetController.present(items: items, ops: renameOps, store: renameStore, in: window)
    }

    /// Opens the rename sheet with this one step: the same preview and the same check, one click away
    @objc func processSelectedNames(_ sender: Any?) {
        guard localToolSelection(for: #selector(processSelectedNames(_:))) != nil else { return }
        guard let items = renamableSelection, let window, let tag = (sender as? NSMenuItem)?.tag,
              let entry = BatchToolsMenu.textSteps[safe: tag] else {
            NSSound.beep()
            return
        }
        BatchRenameSheetController.present(items: items, steps: [entry.step], ops: renameOps, store: renameStore, in: window)
    }

    @objc func copySelectedNames(_ sender: Any?) {
        let items = grid.activePane.toolSelection
        guard !items.isEmpty else { NSSound.beep(); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(BatchToolsMenu.nameList(items), forType: .string)
        Toast.show(L10n.f("toast.namesCopied", items.count), in: window)
    }

    @objc func showQuickRename(_ sender: Any?) {
        guard localToolSelection(for: #selector(showQuickRename(_:))) != nil else { return }
        guard let items = renamableSelection, items.count <= QuickRenameSheetController.itemLimit, let window else {
            NSSound.beep()
            return
        }
        QuickRenameSheetController.present(items: items, ops: renameOps, in: window)
    }

    @objc func showFileHash(_ sender: Any?) {
        guard let files = localToolSelection(for: #selector(showFileHash(_:))), let window else { return }
        FileHashSheetController.present(files: files, in: window)
    }

    var selectedImages: [URL] {
        grid.activePane.toolSelection.filter(ImageConvertModel.isImage).compactMap(\.location.localURL)
    }

    @objc func showImageConvert(_ sender: Any?) {
        guard localToolSelection(for: #selector(showImageConvert(_:))) != nil else { return }
        let images = selectedImages
        guard !images.isEmpty, let window else { NSSound.beep(); return }
        ImageConvertSheetController.present(sources: images, coordinator: coordinator, in: window)
    }

    @objc func showSelectByPattern(_ sender: Any?) {
        guard let window else { return }
        let pane = grid.activePane
        SelectByPatternSheetController.present(items: pane.toolItems, selected: pane.toolSelection, in: window) { [weak pane] items in
            pane?.applyToolSelection(items)
        }
    }

    @objc func showRenameLog(_ sender: Any?) {
        guard let window, let store = renameStore else { NSSound.beep(); return }
        RenameLogSheetController.present(ops: renameOps, store: store, in: window)
    }

    var renameStore: RenameStore? { (NSApp.delegate as? AppDelegate)?.renameStore }
    var renameOps: BatchRenameOps { BatchRenameOps(coordinator: coordinator, store: renameStore) }
}
