import AppKit
import NSpaceContracts
import RemoteEdits

/// Files of servers that are open on this Mac: what is on its way, what was not sent, and what the user has to decide (V6b).
/// Comes up by itself for a download that takes a moment, a conflict, a failure, and changes from an earlier run.
@MainActor
final class RemoteEditsPanelController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    enum Row: Equatable {
        case download(RemoteEditing.Download)
        case edit(RemoteEdit)

        var id: UUID {
            switch self {
            case .download(let download): download.id
            case .edit(let edit): edit.id
            }
        }

        @MainActor var location: FileLocation {
            switch self {
            case .download(let download): download.location
            case .edit(let edit): edit.location
            }
        }

        static func == (a: Self, b: Self) -> Bool {
            switch (a, b) {
            case (.download(let a), .download(let b)): a === b
            case (.edit(let a), .edit(let b)): a == b
            default: false
            }
        }
    }

    /// What the first button does with the selected row
    enum Primary: String {
        case cancel = "common.cancel"
        case retry = "edits.retry"
        case upload = "edits.uploadNow"
        case resolve = "edits.resolve"
        case open = "edits.open"
    }

    private let editing: RemoteEditing
    /// Shows a file of this Mac in a pane
    var onShow: ((URL) -> Void)?
    private(set) var rows: [Row] = []
    private var pendingShow: Task<Void, Never>?
    /// Shown for a download only, so it goes with it
    private var isPassing = false

    private let table: NSTableView
    private let detail = NSTextField(wrappingLabelWithString: " ")
    private(set) lazy var primaryButton = ToolUI.button(L10n.t(Primary.upload.rawValue), target: self, action: #selector(primary(_:)))
    private(set) lazy var showButton = ToolUI.button(L10n.t("edits.showCopy"), target: self, action: #selector(showCopy(_:)))
    private(set) lazy var removeButton = ToolUI.button(L10n.t("edits.discard"), target: self, action: #selector(remove(_:)))

    init(_ editing: RemoteEditing) {
        self.editing = editing
        table = EditsTableView()
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 280),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
        panel.title = L10n.t("edits.title")
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.contentMinSize = NSSize(width: 480, height: 200)
        super.init(window: panel)
        buildUI(panel)
        editing.onChange = { [weak self] in self?.refresh() }
        editing.onAttention = { [weak self] in self?.callUser() }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("UI is built in code; no xib") }

    private func buildUI(_ panel: NSPanel) {
        for (id, width) in [("file", 180), ("server", 120), ("state", 280)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = L10n.t("edits.column.\(id)")
            column.width = CGFloat(width)
            table.addTableColumn(column)
        }
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 20
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openCopy(_:))
        table.setAccessibilityLabel(L10n.t("edits.title"))
        (table as? EditsTableView)?.onKey = { [weak self] in self?.handle($0) ?? false }
        let menu = NSMenu()
        for (key, action) in [("edits.open", #selector(openCopy(_:))), ("edits.uploadNow", #selector(uploadNow(_:))), ("edits.showCopy", #selector(showCopy(_:))),
                              ("edits.discard", #selector(remove(_:)))] {
            menu.addItem(withTitle: L10n.t(key), action: action, keyEquivalent: "").target = self
        }
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 3
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let buttons = ToolUI.buttonRow(leading: removeButton, [showButton, primaryButton])

        let root = NSView()
        for view in [scroll, detail, buttons] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
                view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            ])
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            detail.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 8),
            detail.heightAnchor.constraint(equalToConstant: 44),
            buttons.topAnchor.constraint(equalTo: detail.bottomAnchor, constant: 8),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
        ])
        panel.contentView = root
    }

    // MARK: Showing

    override func showWindow(_ sender: Any?) {
        isPassing = false
        if window?.isVisible != true { window?.center() }
        window?.makeKeyAndOrderFront(sender)
        window?.makeFirstResponder(table)
    }

    /// The user can be in another app. The panel takes no keys from it.
    private func callUser() {
        isPassing = false
        refresh()
        if table.selectedRow < 0 || !needsUser(rows[table.selectedRow]), let index = rows.firstIndex(where: needsUser) {
            table.selectRowIndexes([index], byExtendingSelection: false)
            table.scrollRowToVisible(index)
        }
        if window?.isVisible != true { window?.center() }
        window?.orderFront(nil)
        if let title = window?.title { Announcer.say(title, from: window, urgent: true) }
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }

    private func needsUser(_ row: Row) -> Bool {
        switch row {
        case .download(let download): download.failure != nil
        case .edit(let edit): edit.hasUnsentChanges && !editing.isTransferring(edit.id)
        }
    }

    private func refresh() {
        let selected = table.selectedRow >= 0 && table.selectedRow < rows.count ? rows[table.selectedRow].id : nil
        let old = rows.map(\.id)
        rows = editing.downloads.map(Row.download) + editing.list.filter(\.hasUnsentChanges).map(Row.edit)
            + editing.list.filter { !$0.hasUnsentChanges }.map(Row.edit)
        if rows.map(\.id) == old {
            table.reloadData(forRowIndexes: IndexSet(rows.indices), columnIndexes: IndexSet(table.tableColumns.indices))
        } else {
            table.reloadData()
            if let index = rows.firstIndex(where: { $0.id == selected }) ?? (rows.isEmpty ? nil : 0) {
                table.selectRowIndexes([index], byExtendingSelection: false)
            }
        }
        updateButtons()
        followDownloads()
    }

    /// Up after half a second of downloading, as the task list, and away when there is nothing else to tell
    private func followDownloads() {
        if !editing.downloads.isEmpty {
            guard window?.isVisible != true, pendingShow == nil else { return }
            pendingShow = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                pendingShow = nil
                guard !editing.downloads.isEmpty, window?.isVisible != true else { return }
                isPassing = true
                window?.center()
                window?.orderFront(nil)
            }
        } else if isPassing {
            isPassing = false
            window?.orderOut(nil)
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let item = rows[row]
        switch tableColumn?.identifier.rawValue {
        case "file": return ToolUI.cell(in: tableView, text: item.location.displayName ?? "")
        case "server": return ToolUI.cell(in: tableView, text: Self.server(of: item.location), color: .secondaryLabelColor)
        default:
            let state = state(of: item)
            let cell = ToolUI.cell(in: tableView, text: state.text, color: state.isTrouble ? Theme.troubleInk : .secondaryLabelColor)
            cell.toolTip = state.text
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    static func server(of location: FileLocation) -> String {
        ConnectionDirectory.connection(of: location)?.name ?? L10n.t("edits.server.removed")
    }

    func state(of row: Row) -> (text: String, isTrouble: Bool) {
        switch row {
        case .download(let download):
            if let failure = download.failure { return (failure, true) }
            return (L10n.f("edits.state.downloading", Self.amount(download.progress)), false)
        case .edit(let edit):
            if editing.isTransferring(edit.id) {
                return (L10n.f(edit.state == .uploading ? "edits.state.uploading" : "edits.state.downloading", Self.amount(editing.progress[edit.id])), false)
            }
            if let problem = editing.problems[edit.id] { return (problem, true) }
            if editing.held.contains(edit.id) { return (L10n.t("edits.state.empty"), true) }
            return Self.text(edit)
        }
    }

    static func text(_ edit: RemoteEdit) -> (text: String, isTrouble: Bool) {
        switch edit.state {
        case .clean: return (L10n.t("edits.state.clean"), false)
        case .dirty: return (L10n.t("edits.state.dirty"), true)
        case .uploading: return (L10n.f("edits.state.uploading", ""), false)
        case .conflict(let conflict): return (L10n.t("edits.conflict.\(conflict.kind.rawValue)"), true)
        case .failed(let failure):
            if edit.location.remote.map({ ConnectionDirectory.entries[$0.connection] == nil }) == true { return (L10n.t("edits.state.noConnection"), true) }
            // The message of a file system is English, for logs
            var text = failure.code.map { RemoteErrorText.message(for: FileSystemError($0, at: edit.location), quoting: false) } ?? failure.message
            if failure.mayHaveArrived { text += " " + L10n.t("edits.state.mayHaveArrived") }
            if failure.mayHaveLeftovers { text += " " + L10n.t("edits.state.leftovers") }
            return (L10n.f("edits.state.failed", text), true)
        }
    }

    /// "12 %" where the size is known, else what came so far
    static func amount(_ progress: (done: Int64, total: Int64?)?) -> String {
        guard let (done, total) = progress else { return "" }
        guard let total, total > 0 else { return done == 0 ? "" : ByteCountFormatter.string(fromByteCount: done, countStyle: .file) }
        return (Double(min(done, total)) / Double(total)).formatted(.percent.precision(.fractionLength(0)))
    }

    // MARK: Commands

    var selected: Row? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }

    func select(_ id: UUID) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        table.selectRowIndexes([index], byExtendingSelection: false)
    }

    func primary(of row: Row) -> Primary {
        switch row {
        case .download(let download): return download.failure == nil ? .cancel : .retry
        case .edit(let edit):
            if editing.isTransferring(edit.id) { return .cancel }
            switch edit.state {
            case .clean: return .open
            case .dirty, .uploading: return .upload
            case .conflict: return .resolve
            // A copy that is gone is downloaded again
            case .failed: return RemoteEditing.isMissing(edit) ? .open : .retry
            }
        }
    }

    private func updateButtons() {
        let row = selected
        primaryButton.isEnabled = row != nil
        if let row { primaryButton.title = L10n.t(primary(of: row).rawValue) }
        var edit: RemoteEdit?
        if case .edit(let found) = row { edit = found }
        showButton.isEnabled = edit != nil
        removeButton.isEnabled = edit != nil || primary == .retry
        removeButton.title = L10n.t(edit?.hasUnsentChanges == true ? "edits.discard" : "edits.remove")
        // Never empty, so that the panel keeps its lines
        detail.stringValue = row.map { state(of: $0).text } ?? L10n.t(rows.isEmpty ? "edits.empty" : "edits.selectFirst")
    }

    private var primary: Primary? { selected.map(primary(of:)) }

    private func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty, selected != nil else { return false }
        switch event.keyCode {
        case 36, 76: primary(nil)           // Return, Enter
        case 51, 117: remove(nil)           // Delete, Forward Delete
        default: return false
        }
        return true
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if table.clickedRow >= 0, table.clickedRow != table.selectedRow { table.selectRowIndexes([table.clickedRow], byExtendingSelection: false) }
        guard case .edit(let edit) = selected else { return false }
        switch item.action {
        case #selector(uploadNow(_:)):
            if case .conflict = edit.state { return false }
            return edit.hasUnsentChanges && !editing.isTransferring(edit.id)
        case #selector(remove(_:)):
            item.title = removeButton.title
            return true
        default: return true
        }
    }

    @objc func primary(_ sender: Any?) {
        guard let row = selected else { return }
        switch (row, primary(of: row)) {
        case (.download(let download), .cancel): editing.cancel(download)
        case (.download(let download), _): editing.retry(download)
        case (.edit(let edit), .cancel): editing.cancel(edit.id)
        case (.edit(let edit), .resolve): Task { await resolve(edit) }
        case (.edit(let edit), .open): editing.open(edit)
        case (.edit(let edit), _): editing.send(edit.id)
        }
    }

    @objc func uploadNow(_ sender: Any?) {
        if case .edit(let edit) = selected { editing.send(edit.id) }
    }

    @objc func openCopy(_ sender: Any?) {
        if case .edit(let edit) = selected { editing.open(edit) }
    }

    @objc func showCopy(_ sender: Any?) {
        guard case .edit(let edit) = selected else { return }
        // The folder, when the copy itself is gone
        onShow?(RemoteEditing.isMissing(edit) ? edit.folderToWatch : edit.fileURL)
    }

    @objc func remove(_ sender: Any?) {
        switch selected {
        case .download(let download): editing.cancel(download)
        case .edit(let edit) where !edit.hasUnsentChanges: Task { await editing.close(edit.id) }
        case .edit(let edit):
            Task {
                let others = (try? await editing.edits.otherFiles(edit.id)) ?? []      // Only for the text of the question
                guard await ask(Self.discardAlert(edit, others: others)) == .alertSecondButtonReturn else { return }
                await editing.discard(edit.id)
            }
        case nil: break
        }
    }

    // MARK: Questions. Cancel is the first button of each, so neither Return nor Escape loses anything.

    static func discardAlert(_ edit: RemoteEdit, others: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = L10n.f("edits.discard.title", edit.location.displayName ?? "")
        alert.informativeText = L10n.t("edits.discard.message")
        if !others.isEmpty { alert.informativeText += "\n\n" + L10n.f("edits.discard.others", others.map(UntrustedText.display).joined(separator: ", ")) }
        alert.addButton(withTitle: L10n.t("common.cancel"))
        alert.addButton(withTitle: L10n.t("edits.discard.confirm"))
        alert.buttons[1].hasDestructiveAction = true
        return alert
    }

    enum Resolution { case later, copy, server, mine }

    /// The buttons after Cancel, and what each of them means
    static func conflictAlert(_ edit: RemoteEdit, _ conflict: RemoteEditConflict) -> (alert: NSAlert, answers: [Resolution]) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.f("edits.conflict.title.\(conflict.kind.rawValue)", edit.location.displayName ?? "")
        var lines = [L10n.t("edits.conflict.message.\(conflict.kind == .removed ? "removed" : "changed")")]
        if conflict.kind != .removed, let modified = conflict.modified {
            let size = conflict.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "—"
            lines.append(L10n.f("edits.conflict.server", modified.formatted(date: .abbreviated, time: .standard), size))
        }
        alert.informativeText = lines.joined(separator: "\n\n")
        let answers: [Resolution] = conflict.kind == .removed ? [.later, .copy, .mine] : [.later, .copy, .server, .mine]
        for answer in answers {
            switch answer {
            case .later: alert.addButton(withTitle: L10n.t("common.cancel"))
            case .copy: alert.addButton(withTitle: L10n.t("edits.conflict.copy"))
            case .server: alert.addButton(withTitle: L10n.t("edits.conflict.takeServer")).hasDestructiveAction = true
            case .mine:
                let button = alert.addButton(withTitle: L10n.t(conflict.kind == .removed ? "edits.conflict.putBack" : "edits.conflict.overwrite"))
                button.hasDestructiveAction = conflict.kind != .removed
            }
        }
        return (alert, answers)
    }

    private func resolve(_ edit: RemoteEdit) async {
        guard case .conflict(let conflict) = edit.state else { return }
        let (alert, answers) = Self.conflictAlert(edit, conflict)
        let index = await ask(alert).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        // The conflict the user saw, and no other
        guard answers.indices.contains(index), editing.list.first(where: { $0.id == edit.id })?.state == edit.state else { return }
        switch answers[index] {
        case .later: break
        case .mine: editing.send(edit.id, .overwrite)
        case .server: editing.send(edit.id, .takeServerVersion)
        case .copy: if let name = await askName(for: edit) { editing.send(edit.id, .copy(name)) }
        }
    }

    /// A free name is not known before the server is asked. A taken one is refused there, and nothing is replaced.
    static func suggestedName(for name: RemoteName) -> String {
        let text = name.value as NSString
        let stem = L10n.f("edits.copyName", text.deletingPathExtension)
        return text.pathExtension.isEmpty ? stem : "\(stem).\(text.pathExtension)"
    }

    private func askName(for edit: RemoteEdit) async -> RemoteName? {
        guard let old = edit.location.remote?.name else { return nil }
        let field = NSTextField(string: Self.suggestedName(for: old))
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        field.setAccessibilityLabel(L10n.t("edits.copyName.label"))
        while true {
            let alert = NSAlert()
            alert.messageText = L10n.t("edits.copyName.title")
            alert.informativeText = L10n.t("edits.copyName.message")
            alert.accessoryView = field
            alert.addButton(withTitle: L10n.t("edits.copyName.confirm"))
            alert.addButton(withTitle: L10n.t("common.cancel"))
            alert.window.initialFirstResponder = field
            guard await ask(alert) == .alertFirstButtonReturn else { return nil }
            if let name = RemoteName(field.stringValue) { return name }
            NSSound.beep()
        }
    }

    private func ask(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard let window, window.attachedSheet == nil else { return .cancel }
        if !window.isVisible { showWindow(nil) }
        return await alert.beginSheetModal(for: window)
    }

    // MARK: Quitting

    static func quitAlert(_ unsent: [RemoteEdit]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = unsent.count == 1 ? L10n.f("edits.quit.titleOne", unsent[0].location.displayName ?? "") : L10n.f("edits.quit.title", unsent.count)
        alert.informativeText = L10n.t("edits.quit.message")
        alert.addButton(withTitle: L10n.t("common.cancel"))
        alert.addButton(withTitle: L10n.t("edits.quit.upload"))
        alert.addButton(withTitle: L10n.t("edits.quit.keep"))
        return alert
    }

    static func quitAnswer(_ response: NSApplication.ModalResponse) -> RemoteEditing.QuitAnswer {
        switch response {
        case .alertSecondButtonReturn: .upload
        case .alertThirdButtonReturn: .keep
        default: .stay
        }
    }

    /// A window of its own: any other can be closed or hold a sheet. Run from the run loop, because a modal window inside a task
    /// would hold up every other task of the main actor, the transfers included.
    static func askAtQuit(_ unsent: [RemoteEdit]) async -> RemoteEditing.QuitAnswer {
        await withCheckedContinuation { answer in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    NSApp.activate()
                    answer.resume(returning: quitAnswer(quitAlert(unsent).runModal()))
                }
            }
        }
    }
}

/// Hands key presses to the panel first, for Return and Delete
private final class EditsTableView: NSTableView {
    var onKey: ((NSEvent) -> Bool)?
    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }
}

extension AppDelegate {
    static func makeRemoteEditing() -> RemoteEditing {
        RemoteEditing(directory: supportDirectory.appendingPathComponent("RemoteEdits", isDirectory: true))
    }

    func makeRemoteEditsPanel() -> RemoteEditsPanelController {
        let panel = RemoteEditsPanelController(remoteEditing)
        panel.onShow = { [weak self] file in self?.showLocalCopy(file) }
        return panel
    }

    /// Once the windows are back, so that a message has a place to show
    func startRemoteEditing() {
        RemoteEditing.current = remoteEditing
        remoteEditing.onProblem = { ProblemAlert.show($0) }
        remoteEditing.onSent = { [weak self] edit in
            Toast.show(L10n.f("toast.edits.sent", edit.location.displayName ?? ""), in: self?.activeMainWindowController()?.window)
        }
        _ = remoteEditsPanel
        Task { await remoteEditing.start() }
    }

    private func showLocalCopy(_ file: URL) {
        let wc = activeMainWindowController() ?? openWindow(at: file.deletingLastPathComponent())
        wc.window?.makeKeyAndOrderFront(nil)
        wc.grid.activePane.navigate(to: FileLocation(onThisMac: file.deletingLastPathComponent()))
        wc.grid.activePane.reveal(file)
    }

    @objc func showRemoteEdits(_ sender: Any?) { remoteEditsPanel.showWindow(sender) }

    /// Changes that are not on their server yet. The answer comes later, because the copies are read first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let commands = CommandConsoleController.running
        guard remoteEditing.hasQuestionsAtQuit || !commands.isEmpty else { return .terminateNow }
        // Asked to quit again while the question is open
        guard !isAskingToQuit else { return .terminateCancel }
        isAskingToQuit = true
        Task {
            var mayQuit = await CommandConsoleController.mayQuit(commands, ask: CommandConsoleController.askAtQuit)
            if mayQuit { mayQuit = await remoteEditing.mayQuit(ask: RemoteEditsPanelController.askAtQuit) }
            // Not before the last answer: a no to the second question leaves the commands running
            if mayQuit { await CommandConsoleController.stopAll(CommandConsoleController.running) }
            isAskingToQuit = false
            NSApp.reply(toApplicationShouldTerminate: mayQuit)
        }
        return .terminateLater
    }

    /// For saves whose event did not come
    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await remoteEditing.checkAll() }
    }
}
