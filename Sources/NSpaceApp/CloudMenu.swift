import AppKit
import CloudStatus
import NSpaceContracts

/// Download Now, Remove Download and Stop Download. In the File menu they are always there, and say why when they are gray.
/// The context menu has them for items of a cloud folder. They have no target: MainWindowController knows the active pane in
/// any view mode.
@MainActor
enum CloudMenu {
    private static let entries: [(id: String, command: CloudCenter.Command, action: Selector, symbol: String)] = [
        ("cloudDownload", .download, #selector(MainWindowController.downloadFromCloud(_:)), "icloud.and.arrow.down"),
        ("cloudRemoveDownload", .removeDownload, #selector(MainWindowController.removeCloudDownload(_:)), "xmark.icloud"),
        ("cloudStopDownload", .stopDownload, #selector(MainWindowController.stopCloudDownload(_:)), "stop.circle"),
    ]

    static func addItems(to menu: NSMenu) {
        for entry in entries { KeyBindings.apply(entry.id, to: add(entry.id, entry.action, entry.symbol, to: menu)) }
    }

    static func addItemEntries(to menu: NSMenu, selection: [FileItem]) {
        guard let urls = RemoteGate.localURLs(of: selection), CloudCenter.current.concerns(urls) else { return }
        for entry in entries { FileContextMenuBuilder.tagged(add(entry.id, entry.action, entry.symbol, to: menu), entry.id) }
        menu.addItem(.separator())
    }

    private static func add(_ id: String, _ action: Selector, _ symbol: String, to menu: NSMenu) -> NSMenuItem {
        let item = menu.addItem(withTitle: L10n.t("menu.\(id)"), action: action, keyEquivalent: "")
        item.image = NSImage.officialSymbol(symbol)
        return item
    }

    /// nil = not one of these, the caller decides. Items of a server are refused before this.
    static func validate(_ item: NSMenuItem, in window: MainWindowController) -> Bool? {
        guard let command = entries.first(where: { $0.action == item.action })?.command else { return nil }
        let urls = RemoteGate.localURLs(of: window.grid.activePane.toolSelection) ?? []
        let reason = urls.isEmpty ? L10n.t("cloud.reason.nothingSelected") : CloudCenter.current.refusal(of: command, for: urls)
        item.toolTip = reason
        item.setAccessibilityHelp(reason)
        return reason == nil
    }

    /// What the user reads after a command. nil when all went well and there is nothing to say.
    /// An item that was already as asked is not a problem, unless nothing else happened.
    static func problem(_ outcomes: [CloudOutcome]) -> String? {
        let harmless: Set<CloudRefusal> = [.alreadyDownloaded, .alreadyDownloading, .noLocalCopy]
        let failed = outcomes.filter { $0.error != nil }
        let accepted = outcomes.count - failed.count
        let serious = accepted == 0 ? failed : failed.filter { !($0.error?.refusal.map(harmless.contains) ?? false) }
        guard let first = serious.first, let error = first.error else { return nil }
        if outcomes.count == 1 { return error.localizedDescription }
        return L10n.f("cloud.problem.several", serious.count, outcomes.count, first.url.lastPathComponent, error.localizedDescription)
    }

    /// Replaced in tests, which have no screen to look at
    static var tellProblem: (String, NSWindow?) -> Void = { ToolUI.showError($0, in: $1) }
    static var tell: (String, NSWindow?) -> Void = { text, window in
        guard let window else { return }
        Toast.show(text, in: window)
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

extension MainWindowController {
    @objc func downloadFromCloud(_ sender: Any?) {
        runCloud(.download, #selector(downloadFromCloud(_:)), title: "menu.cloudDownload", done: "cloud.done.download") {
            try await CloudCenter.current.download($0, progress: $1)
        }
    }

    /// Frees the copy on this Mac. The item stays, here and in the cloud, so it is not asked about and has no undo: Download Now is its opposite.
    @objc func removeCloudDownload(_ sender: Any?) {
        runCloud(.removeDownload, #selector(removeCloudDownload(_:)), title: "menu.cloudRemoveDownload", done: "cloud.done.remove") {
            try await CloudCenter.current.removeDownload($0, progress: $1)
        }
    }

    @objc func stopCloudDownload(_ sender: Any?) {
        guard let urls = cloudSelection(.stopDownload, #selector(stopCloudDownload(_:))) else { return }
        // macOS passes the wish on to the cloud's process, which decides
        let stopped = CloudCenter.current.stopDownload(urls)
        CloudMenu.tell(stopped > 0 ? L10n.f("cloud.done.stop", stopped) : L10n.t("cloud.reason.cannotStop"), window)
    }

    /// The selection, or nil with the reason on screen: a shortcut reaches a command without a menu that would be gray
    private func cloudSelection(_ command: CloudCenter.Command, _ action: Selector) -> [URL]? {
        guard let urls = localToolSelection(for: action) else { return nil }
        if let reason = CloudCenter.current.refusal(of: command, for: urls) {
            CloudMenu.tell(reason, window)
            return nil
        }
        return urls
    }

    private func runCloud(_ command: CloudCenter.Command, _ action: Selector, title: String, done: String,
                          _ work: @escaping @MainActor ([URL], @escaping @Sendable (Int) -> Void) async throws -> [CloudOutcome]) {
        guard let urls = cloudSelection(command, action) else { return }
        let window = window
        let sheet = BatchProgressSheet(title: L10n.t(title), total: urls.count)
        let task = Task { try await work(urls) { done in Task { @MainActor in sheet.update(done: done) } } }
        sheet.onCancel = { task.cancel() }
        // Only if it lasts: macOS mostly answers at once, but a large folder is searched before its copy goes
        let reveal = Task {
            try await Task.sleep(for: .milliseconds(400))
            sheet.show(in: window)
        }
        Task {
            let result = await task.result
            reveal.cancel()
            sheet.close()
            switch result {
            case .success(let outcomes):
                if let problem = CloudMenu.problem(outcomes) { return CloudMenu.tellProblem(problem, window) }
                CloudMenu.tell(L10n.f(done, outcomes.filter { $0.error == nil }.count), window)
            case .failure(is CancellationError): CloudMenu.tell(L10n.t("toast.transferStopped"), window)
            case .failure(let error): CloudMenu.tellProblem(error.localizedDescription, window)
            }
        }
    }
}
