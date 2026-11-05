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
        menu.addItem(withTitle: L10n.t("menu.renameLog"),
                     action: #selector(MainWindowController.showRenameLog(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: L10n.t("menu.fileHash"),
                     action: #selector(MainWindowController.showFileHash(_:)), keyEquivalent: "")
        menu.addItem(withTitle: L10n.t("menu.imageConvert"),
                     action: #selector(MainWindowController.showImageConvert(_:)), keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// nil = not a batch tool, the caller decides
    static func validate(_ item: NSMenuItem, in window: MainWindowController) -> Bool? {
        switch item.action {
        case #selector(MainWindowController.showBatchRename(_:)):
            return window.renamableSelection != nil
        case #selector(MainWindowController.showQuickRename(_:)):
            return (window.renamableSelection?.count ?? .max) <= QuickRenameSheetController.itemLimit
        case #selector(MainWindowController.showFileHash(_:)):
            return !window.grid.activePane.toolSelection.isEmpty
        case #selector(MainWindowController.showImageConvert(_:)):
            return !window.selectedImages.isEmpty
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
}

extension MainWindowController {
    /// Items a name-changing tool may touch. The Trash is left out: its names are what Put Back finds items by.
    var renamableSelection: [FileItem]? {
        let selection = grid.activePane.toolSelection
        guard !selection.isEmpty, !selection.contains(where: { TrashLocation.isInsideTrash($0.url) }) else { return nil }
        return selection
    }

    @objc func showBatchRename(_ sender: Any?) {
        guard let items = renamableSelection, let window else { NSSound.beep(); return }
        BatchRenameSheetController.present(items: items, ops: renameOps, store: renameStore, in: window)
    }

    @objc func showQuickRename(_ sender: Any?) {
        guard let items = renamableSelection, items.count <= QuickRenameSheetController.itemLimit, let window else {
            NSSound.beep()
            return
        }
        QuickRenameSheetController.present(items: items, ops: renameOps, in: window)
    }

    @objc func showFileHash(_ sender: Any?) {
        let files = grid.activePane.toolSelection.map(\.url)
        guard !files.isEmpty, let window else { NSSound.beep(); return }
        FileHashSheetController.present(files: files, in: window)
    }

    var selectedImages: [URL] {
        grid.activePane.toolSelection.filter(ImageConvertModel.isImage).map(\.url)
    }

    @objc func showImageConvert(_ sender: Any?) {
        let images = selectedImages
        guard !images.isEmpty, let window else { NSSound.beep(); return }
        ImageConvertSheetController.present(sources: images, coordinator: coordinator, in: window)
    }

    @objc func showRenameLog(_ sender: Any?) {
        guard let window, let store = renameStore else { NSSound.beep(); return }
        RenameLogSheetController.present(ops: renameOps, store: store, in: window)
    }

    var renameStore: RenameStore? { (NSApp.delegate as? AppDelegate)?.renameStore }
    var renameOps: BatchRenameOps { BatchRenameOps(coordinator: coordinator, store: renameStore) }
}
