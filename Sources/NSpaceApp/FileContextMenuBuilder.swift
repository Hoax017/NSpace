import AppKit
import NSpaceContracts
import ArchiveEngine
import UniformTypeIdentifiers

/// Context menu builder: generates the menu from the selection; commands route by selector to the responder-chain actions of each content view (list/icon/column).
/// A target only has to implement @objc actions of the same name to reuse it (unimplemented items gray out automatically: honest disabling).
/// Right-click on empty space → directory-level menu (New/Paste/Get Info for the current directory).
@MainActor
enum FileContextMenuBuilder {

    static func menu(selection: [FileItem], directory: URL, target: AnyObject) -> NSMenu {
        menu(selection: selection, folder: FileLocation(onThisMac: directory), target: target)
    }

    /// The same entries for a folder of a server. Those that cannot work there are disabled and say why (`RemoteGate`).
    static func menu(selection: [FileItem], folder: FileLocation, target: AnyObject) -> NSMenu {
        let menu = selection.isEmpty
            ? directoryMenu(folder: folder, target: target)
            : itemMenu(selection: selection, folder: folder, target: target)
        // The owner's choices of entries and order (L64), applied last so every entry above stays one line
        ContextMenuCustomization.apply(to: menu, kind: selection.isEmpty ? .directory : .item)
        return menu
    }

    // MARK: Directory-level menu (empty space)

    private static func directoryMenu(folder: FileLocation, target: AnyObject) -> NSMenu {
        let menu = NSMenu()
        add(menu, "menu.newFolder", #selector(FileListViewController.newFolderHere(_:)), target,
            key: "N", mods: [.command, .shift], symbol: "folder.badge.plus")
        add(menu, "menu.newFile", #selector(FileListViewController.newFileHere(_:)), target,
            key: "n", mods: [.command, .option], symbol: "doc.badge.plus")
        menu.addItem(tagged(TemplateMenu.item(), "newFromTemplate"))
        add(menu, "menu.paste", #selector(FileListViewController.pasteItems(_:)), target,
            key: "v", mods: .command, symbol: "doc.on.clipboard")
        menu.addItem(.separator())
        MetadataMenu.addDirectoryEntries(to: menu, folder: folder, target: target)
        menu.addItem(.separator())
        menu.addItem(tagged(BatchToolsMenu.item(), "batchTools"))
        add(menu, "menu.getInfo", #selector(FileListViewController.getInfo(_:)), target,
            key: "i", mods: .command, symbol: "info.circle")
        add(menu, "menu.openInTerminal", #selector(FileListViewController.openInTerminal(_:)), target,
            symbol: "terminal")
        RunCommandMenu.add(to: menu, folder: folder, forItems: false)
        return menu
    }

    // MARK: Item menu (with a selection)

    private static func itemMenu(selection: [FileItem], folder: FileLocation,
                                 target: AnyObject) -> NSMenu {
        let menu = NSMenu()
        let single = selection.count == 1 ? selection.first : nil

        add(menu, "menu.open", #selector(FileListViewController.openSelected(_:)), target,
            symbol: "arrow.up.forward.app")
        if let single {
            menu.addItem(openWithSubmenu(for: single, target: target))
        }
        menu.addItem(.separator())

        add(menu, "menu.copy", #selector(FileListViewController.copyItems(_:)), target,
            key: "c", mods: .command, symbol: "doc.on.doc")
        add(menu, "menu.cut", #selector(FileListViewController.cutItems(_:)), target,
            key: "x", mods: .command, symbol: "scissors")
        add(menu, "menu.paste", #selector(FileListViewController.pasteItems(_:)), target,
            key: "v", mods: .command, symbol: "doc.on.clipboard")
        add(menu, "menu.copyPath", #selector(FileListViewController.copyPath(_:)), target,
            key: "c", mods: [.command, .shift], symbol: "link")
        menu.addItem(.separator())

        // Add to Bookmarks: shown only when the selection contains a real directory (FG-1); the action travels the responder chain to MainWindowController
        if selection.contains(where: { $0.isDirectory && !$0.isPackage }) {
            let bm = menu.addItem(withTitle: L10n.t("menu.addBookmark"),
                                  action: #selector(MainWindowController.addSelectionToBookmarks(_:)),
                                  keyEquivalent: "")
            bm.image = NSImage(systemSymbolName: "bookmark", accessibilityDescription: nil)
            tagged(bm, "addBookmark")
            menu.addItem(.separator())
        }

        MetadataMenu.addItemEntries(to: menu, selection: selection, target: target)
        let hide = menu.addItem(withTitle: L10n.t("menu.hideItems"),
                                action: #selector(MainWindowController.hideSelection(_:)), keyEquivalent: "")
        hide.image = NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)
        tagged(hide, "hideItems")
        menu.addItem(.separator())

        if single != nil {
            add(menu, "menu.rename", #selector(FileListViewController.renameSelected(_:)), target,
                symbol: "pencil")
        }
        add(menu, "menu.duplicate", #selector(FileListViewController.duplicateItems(_:)), target,
            key: "d", mods: .command, symbol: "plus.square.on.square")
        // In the Trash, "Move to Trash" is meaningless (already there), so it becomes "Put Back".
        // Shown only here: a permanent item that is always gray elsewhere would be the same never-working button as I-25.
        if TrashLocation.isInsideTrash(folder) {
            add(menu, "menu.putBack", #selector(FileListViewController.putBackItems(_:)), target,
                symbol: "arrow.uturn.backward")
        } else {
            add(menu, "menu.moveToTrash", #selector(FileListViewController.moveToTrash(_:)), target,
                key: "\u{8}", mods: .command, symbol: "trash")
        }
        menu.addItem(.separator())
        CloudMenu.addItemEntries(to: menu, selection: selection)
        menu.addItem(tagged(BatchToolsMenu.item(), "batchTools"))
        menu.addItem(.separator())

        // Archives: compress any selection / extract supported archives (FG-1 honest disabling: no "Extract" without a supported item)
        addArchiveItems(menu, selection: selection, single: single, target: target)
        menu.addItem(.separator())

        // The item menu also offers New Folder/New File: when content fills the list there is no empty space to right-click
        // (user report: "there's no blank area left, I have nowhere to click"). Any row can create new items.
        add(menu, "menu.newFolder", #selector(FileListViewController.newFolderHere(_:)), target,
            key: "N", mods: [.command, .shift], symbol: "folder.badge.plus")
        add(menu, "menu.newFile", #selector(FileListViewController.newFileHere(_:)), target,
            key: "n", mods: [.command, .option], symbol: "doc.badge.plus")
        menu.addItem(tagged(TemplateMenu.item(), "newFromTemplate"))
        add(menu, "menu.getInfo", #selector(FileListViewController.getInfo(_:)), target,
            key: "i", mods: .command, symbol: "info.circle")
        add(menu, "menu.openInTerminal", #selector(FileListViewController.openInTerminal(_:)), target,
            symbol: "terminal")
        RunCommandMenu.add(to: menu, folder: folder, forItems: true)
        if let single, single.isPackage {
            add(menu, "menu.showPackageContents",
                #selector(FileListViewController.showPackageContents(_:)), target,
                symbol: "shippingbox")
        }
        return menu
    }

    // MARK: Open With submenu (lists apps + icons + default marker + Other…)

    private static func openWithSubmenu(for file: FileItem, target: AnyObject) -> NSMenuItem {
        let url = file.location.localURL
        // The entries below are validated by the view, which also knows whether the server can be reached
        if url == nil, file.isDirectory || file.isSymlink {
            return RemoteGate.disabledEntry("menu.openWith", symbol: "app.dashed", id: "openWith", reason: file.isSymlink ? .notYet : .localOnly)
        }
        let item = NSMenuItem(title: L10n.t("menu.openWith"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "app.dashed", accessibilityDescription: nil)
        tagged(item, "openWith")
        let submenu = NSMenu()
        // On a server there is no file to ask about yet, only its name
        let type = url == nil ? UTType(filenameExtension: (file.name as NSString).pathExtension) : nil
        let apps = url.map(NSWorkspace.shared.urlsForApplications(toOpen:)) ?? type.map(NSWorkspace.shared.urlsForApplications(toOpen:)) ?? []
        let defaultApp = url.map(NSWorkspace.shared.urlForApplication(toOpen:)) ?? type.map(NSWorkspace.shared.urlForApplication(toOpen:)) ?? nil
        for app in apps {
            let name = FileManager.default.displayName(atPath: app.path)
            let isDefault = app == defaultApp
            let title = isDefault ? "\(name) \(L10n.t("openWith.default"))" : name
            let mi = NSMenuItem(title: title,
                                action: #selector(FileListViewController.openWithApp(_:)),
                                keyEquivalent: "")
            mi.target = target
            mi.representedObject = app
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            mi.image = icon
            submenu.addItem(mi)
        }
        if !apps.isEmpty { submenu.addItem(.separator()) }
        let other = NSMenuItem(title: L10n.t("openWith.other"),
                               action: #selector(FileListViewController.openWithOther(_:)),
                               keyEquivalent: "")
        other.target = target
        submenu.addItem(other)
        if url != nil { MetadataMenu.addDefaultAppEntries(to: submenu, file: file, apps: apps, target: target) }
        item.submenu = submenu
        return item
    }

    // MARK: Archive items (compress title follows the selection count/name; extract appears only when the selection has a supported archive)

    private static func addArchiveItems(_ menu: NSMenu, selection: [FileItem],
                                        single: FileItem?, target: AnyObject) {
        let compressTitle = single != nil
            ? L10n.f("menu.compressOne", single!.name)
            : L10n.f("menu.compressN", selection.count)
        let compress = NSMenuItem(title: compressTitle,
                                  action: #selector(FileListViewController.compressItems(_:)),
                                  keyEquivalent: "")
        compress.target = target
        compress.image = NSImage(systemSymbolName: "doc.zipper", accessibilityDescription: nil)
        tagged(compress, "compress")
        menu.addItem(compress)
        // No target: the responder chain reaches MainWindowController in any view mode
        let encrypted = menu.addItem(withTitle: L10n.t("menu.compressWithPassword"),
                                     action: #selector(MainWindowController.showCompressWithPassword(_:)), keyEquivalent: "")
        encrypted.image = NSImage(systemSymbolName: "lock.doc", accessibilityDescription: nil)
        tagged(encrypted, "compressWithPassword")

        // An archive is known by its name alone, so one on a server gets its entries too, disabled
        guard selection.contains(where: { ArchiveEngineNode.isSupportedArchive(name: $0.name) }) else { return }
        add(menu, "menu.extract", #selector(FileListViewController.extractItems(_:)), target,
            symbol: "arrow.up.bin")
        add(menu, "menu.extractTo", #selector(FileListViewController.extractItemsTo(_:)), target,
            symbol: "arrow.up.bin.fill")
        if let single, ArchiveEngineNode.isBrowsable(name: single.name) {
            let browse = menu.addItem(withTitle: L10n.t("menu.browseArchive"),
                                      action: #selector(MainWindowController.showArchiveBrowser(_:)), keyEquivalent: "")
            browse.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: nil)
            tagged(browse, "browseArchive")
        }
    }

    // MARK: Construction helpers

    @discardableResult
    private static func add(_ menu: NSMenu, _ key: String, _ action: Selector,
                            _ target: AnyObject,
                            key equiv: String = "", mods: NSEvent.ModifierFlags = [],
                            symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: L10n.t(key), action: action, keyEquivalent: equiv)
        item.keyEquivalentModifierMask = mods
        item.target = target
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        tagged(item, key.hasPrefix("menu.") ? String(key.dropFirst(5)) : key)
        menu.addItem(item)
        return item
    }

    /// Names a top-level entry for the owner's menu layout (`ContextMenuCatalog`)
    @discardableResult
    static func tagged(_ item: NSMenuItem, _ id: String) -> NSMenuItem {
        item.identifier = NSUserInterfaceItemIdentifier(id)
        return item
    }
}
