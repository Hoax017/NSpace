import AppKit
import NSpaceContracts
import Quartz

/// Commands that cannot work on a server, and what the user is told there. A command in this table is disabled with its reason,
/// never hidden, and says the reason when a key or a click reaches it without a menu.
@MainActor
enum RemoteGate {
    enum Reason: String, CaseIterable {
        /// Needs a file on this Mac, by its nature
        case localOnly = "remote.reason.localOnly"
        /// Can work on a server, and is not wired yet: opening links
        case notYet = "remote.reason.notYet"
        /// Works where the server has what it takes
        case unsupported = "remote.reason.unsupported"
        /// Works on a server, once it can be reached again
        case offline = "remote.reason.offline"

        var text: String { L10n.t(rawValue) }
    }

    /// What cannot be done from the list in memory, so not while the server is away. Opening a folder and reloading are not
    /// here: they work from memory, or are how the server is tried again.
    static let needsServer: Set<Selector> = [
        #selector(FileListViewController.copyItems(_:)),
        #selector(FileListViewController.cutItems(_:)),
        #selector(FileListViewController.pasteItems(_:)),
        #selector(FileListViewController.copy(_:)),
        #selector(FileListViewController.cut(_:)),
        #selector(FileListViewController.paste(_:)),
        #selector(FileListViewController.duplicateItems(_:)),
        #selector(FileListViewController.moveToTrash(_:)),
        #selector(FileListViewController.renameSelected(_:)),
        #selector(FileListViewController.newFolderHere(_:)),
        #selector(FileListViewController.newFileHere(_:)),
        #selector(FileListViewController.copyToOtherPane(_:)),
        #selector(FileListViewController.moveToOtherPane(_:)),
        #selector(MainWindowController.newFromTemplate(_:)),
        #selector(MainWindowController.saveAsTemplate(_:)),
    ]

    /// The three content views share their selectors, so naming one of them covers all
    static let reasons: [Selector: Reason] = {
        let localOnly: [Selector] = [
            #selector(FileListViewController.toggleQuickLook(_:)),
            #selector(FileListViewController.openInTerminal(_:)),
            #selector(FileListViewController.airdropSelected(_:)),
            #selector(FileListViewController.editTags(_:)),
            #selector(FileListViewController.editComment(_:)),
            #selector(FileListViewController.editFolderIcon(_:)),
            #selector(FileListViewController.compressItems(_:)),
            #selector(FileListViewController.extractItems(_:)),
            #selector(FileListViewController.extractItemsTo(_:)),
            #selector(MainWindowController.showCompressWithPassword(_:)),
            #selector(MainWindowController.showArchiveBrowser(_:)),
            #selector(MainWindowController.showBatchRename(_:)),
            #selector(MainWindowController.processSelectedNames(_:)),
            #selector(MainWindowController.showQuickRename(_:)),
            #selector(MainWindowController.showMergeFolders(_:)),
            #selector(MainWindowController.showFlattenFolder(_:)),
            #selector(MainWindowController.showFileHash(_:)),
            #selector(MainWindowController.downloadFromCloud(_:)),
            #selector(MainWindowController.removeCloudDownload(_:)),
            #selector(MainWindowController.stopCloudDownload(_:)),
            #selector(MainWindowController.showImageConvert(_:)),
            #selector(MainWindowController.showFolderSync(_:)),
            #selector(MainWindowController.showSearchHere(_:)),
            #selector(MainWindowController.hideSelection(_:)),
            #selector(MainWindowController.toggleFolderViewRule(_:)),
            #selector(MainWindowController.toggleRuleIncludesSubfolders(_:)),
        ]
        // Only this Mac has a Trash that can be opened, so there is nothing to put back from
        let unsupported: [Selector] = [#selector(FileListViewController.putBackItems(_:))]
        return Dictionary(uniqueKeysWithValues: localOnly.map { ($0, Reason.localOnly) } + unsupported.map { ($0, Reason.unsupported) })
    }()

    /// Why the command cannot run in this folder, or nil when it can. A folder and its items are always in the same place,
    /// so on this Mac the answer comes without looking at the selection.
    static func reason(for action: Selector?, folder: FileLocation, isReachable: Bool, reasons: [Selector: Reason] = reasons,
                       selection: @autoclosure () -> [FileItem]) -> Reason? {
        guard folder.remote != nil, let action else { return nil }
        switch action {
        case #selector(FileListViewController.openSelected(_:)):
            // Folders open in the pane, wherever they are
            return openingRefusal(of: selection().filter { !$0.isDirectory }, isReachable: isReachable)
        case #selector(FileListViewController.openWithApp(_:)), #selector(FileListViewController.openWithOther(_:)):
            let items = selection()
            // A folder has no copy on this Mac that an app could open
            return items.contains(where: \.isDirectory) ? .localOnly : openingRefusal(of: items, isReachable: isReachable)
        case #selector(FileListViewController.toggleQuickLook(_:)) where SpaceKey.togglesSelection:
            return nil
        default:
            return reasons[action] ?? (!isReachable && needsServer.contains(action) ? .offline : nil)
        }
    }

    /// Why these files of a server cannot be opened now. One with unsent changes is on this Mac, so it needs no server: the panel opens it.
    static func openingRefusal(of files: [FileItem], isReachable: Bool) -> Reason? {
        guard !files.isEmpty else { return nil }
        if files.contains(where: \.isSymlink) { return .notYet }
        return isReachable ? nil : .offline
    }

    /// For `validateMenuItem`: true when there is a reason, and the entry then says it.
    /// An entry of the menu bar is validated again elsewhere, so a reason that no longer holds is taken off.
    static func disables(_ item: NSMenuItem, for reason: Reason?) -> Bool {
        if reason != nil || Reason.allCases.contains(where: { $0.text == item.toolTip }) { explain(item, reason) }
        return reason != nil
    }

    /// The tooltip shows on a disabled entry too, and VoiceOver reads the help text
    private static func explain(_ item: NSMenuItem, _ reason: Reason?) {
        item.toolTip = reason?.text
        item.setAccessibilityHelp(reason?.text)
    }

    /// Stands in for an entry with a submenu, or one whose target has no validation. Without an action it stays disabled.
    static func disabledEntry(_ titleKey: String, symbol: String? = nil, id: String, reason: Reason = .localOnly) -> NSMenuItem {
        let item = NSMenuItem(title: L10n.t(titleKey), action: nil, keyEquivalent: "")
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        item.isEnabled = false
        explain(item, reason)
        return FileContextMenuBuilder.tagged(item, id)
    }

    /// The items as files of this Mac. nil when one is not, so that no command runs on a part of the selection.
    static func localURLs(of items: [FileItem]) -> [URL]? {
        let urls = items.compactMap(\.location.localURL)
        return urls.count == items.count ? urls : nil
    }

    static func say(_ reason: Reason, in window: NSWindow?) { announce(reason, window) }

    /// Replaced in tests, which have no screen to look at
    static var announce: (Reason, NSWindow?) -> Void = { reason, window in
        NSSound.beep()
        guard let window else { return }
        Toast.show(reason.text, in: window)
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: reason.text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

/// What the three content views share so that no command meets an item it cannot handle
@MainActor
protocol LocationAwareView: NSViewController {
    var selectedItems: [FileItem] { get }
    var currentLocation: FileLocation { get }
    var coordinator: FileOpsCoordinator? { get }
    var model: DirectoryViewModel { get }
}

extension LocationAwareView {
    /// The selected items that are files of this Mac
    var selectedURLs: [URL] { selectedItems.compactMap(\.location.localURL) }

    /// Why this view cannot run the command now, or nil when it can
    func refusal(of action: Selector?) -> RemoteGate.Reason? {
        if let reason = RemoteGate.reason(for: action, folder: currentLocation, isReachable: model.isServerReachable, selection: selectedItems) { return reason }
        guard action == #selector(FileListViewController.copyToOtherPane(_:))
                || action == #selector(FileListViewController.moveToOtherPane(_:)) else { return nil }
        return coordinator?.grid?.nextPane?.activeTab.model.isServerReachable == false ? .offline : nil
    }

    /// For a command reached by a key, a click or a button, which no menu has validated: true, and the reason on screen, when it cannot run
    func refuses(_ action: Selector) -> Bool {
        guard let reason = refusal(of: action) else { return false }
        RemoteGate.say(reason, in: view.window)
        return true
    }

    /// Asked before the panel is built, which takes a while. A panel that is open can always be closed.
    var refusesQuickLook: Bool {
        let isOpen = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true
        return !isOpen && !selectedItems.isEmpty && refuses(#selector(FileListViewController.toggleQuickLook(_:)))
    }

    func withLocalSelection(_ action: Selector, _ body: ([URL]) -> Void) {
        guard !refuses(action) else { return }
        guard let urls = RemoteGate.localURLs(of: selectedItems) else {
            RemoteGate.say(.localOnly, in: view.window)
            return
        }
        body(urls)
    }

    /// For a command that works on a server too
    func withSelection(_ action: Selector, _ body: ([FileLocation]) -> Void) {
        guard !refuses(action) else { return }
        body(selectedItems.map(\.location))
    }

    func withFolder(_ action: Selector, _ body: (FileLocation) -> Void) {
        guard !refuses(action) else { return }
        body(currentLocation)
    }

    /// Where the server has no trash, the entry says that the items are deleted. The command asks before it does so.
    func nameTrash(_ item: NSMenuItem) {
        guard item.action == #selector(FileListViewController.moveToTrash(_:)) else { return }
        let isPermanent = model.serverCapabilities.map { !$0.supports(.trash) } ?? false
        let title = L10n.t(isPermanent ? "menu.deleteOnServer" : "menu.moveToTrash")
        if item.title != title { item.title = title }
    }

    /// Copy Path, which is Copy Address on a server. Without a selection it means the folder shown.
    func copyPathOrAddress(to pasteboard: NSPasteboard) {
        let items = selectedItems.map(\.location)
        let locations = items.isEmpty ? [currentLocation] : items
        if currentLocation.remote != nil {
            FileOpsCoordinator.copyAddresses(locations, to: pasteboard, in: view.window)
        } else {
            coordinator?.copyPaths(locations.compactMap(\.localURL), to: pasteboard)
        }
    }

    /// The entry says which of the two it copies
    func validateCopyPath(_ item: NSMenuItem) -> Bool {
        let isRemote = currentLocation.remote != nil
        let title = L10n.t(isRemote ? "menu.copyAddress" : "menu.copyPath")
        if item.title != title { item.title = title }
        return !isRemote || ConnectionDirectory.address(of: selectedItems.first?.location ?? currentLocation) != nil
    }

    func withLocalFolder(_ action: Selector, _ body: (URL) -> Void) {
        guard !refuses(action) else { return }
        guard let folder = currentLocation.localURL else {
            RemoteGate.say(.localOnly, in: view.window)
            return
        }
        body(folder)
    }
}

/// An item as a key of a set. A location hashes its standardized path, too slow for tens of thousands of selected rows,
/// and items of one listing are spelled alike, so on this Mac the URL is enough.
struct ItemKey: Hashable {
    let location: FileLocation

    init(_ item: FileItem) { location = item.location }
    init(_ location: FileLocation) { self.location = location }

    static func == (lhs: Self, rhs: Self) -> Bool {
        if let left = lhs.location.localURL, let right = rhs.location.localURL { return left == right }
        return lhs.location.remote == rhs.location.remote
    }

    func hash(into hasher: inout Hasher) {
        if let url = location.localURL { hasher.combine(url) } else { hasher.combine(location.remote) }
    }
}

extension Dictionary where Key == URL {
    /// What is kept by path for this item. Nothing is, for an item on a server.
    subscript(item: FileItem) -> Value? { item.location.localURL.flatMap { self[$0] } }
}

extension TrashLocation {
    /// A server has no Trash this app browses
    static func isInsideTrash(_ location: FileLocation) -> Bool { location.localURL.map(isInsideTrash) ?? false }
    static func trash(for location: FileLocation) -> URL { location.localURL.map(trash(for:)) ?? userTrash }
}
