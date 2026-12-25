import AppKit
import Connections
import NSpaceContracts

/// The saved connections: a list in folders, with add, edit, duplicate, delete and import from an SSH configuration.
/// Connect opens one in the active pane. For a kind no protocol in the app can open, it is off and the window says why.
@MainActor
final class ConnectionManagerWindowController: NSWindowController, NSOutlineViewDataSource, NSOutlineViewDelegate,
                                               NSMenuItemValidation, NSMenuDelegate {
    /// An outline row. The outline knows its items by identity, so a row keeps its object across reloads.
    final class Row {
        let id: UUID
        var folder: ConnectionFolder?
        var connection: SavedConnection?
        var children: [Row] = []
        init(id: UUID) { self.id = id }
        var name: String { folder?.name ?? connection?.name ?? "" }
    }

    private let center: ConnectionCenter
    private var library: ConnectionLibrary { center.library }
    private let sshConfig: URL
    /// Shows a place in the active pane
    var onOpen: ((FileLocation) -> Void)?
    private(set) var list = ConnectionList()
    private(set) var rows: [Row] = []
    private var rowsByID: [UUID: Row] = [:]
    private var sheet: ConnectionEditSheetController?
    private var isWorking = false

    private let outline = ConnectionOutlineView()
    private let status = ToolUI.label(color: .secondaryLabelColor)
    private(set) lazy var addButton = ToolUI.button(L10n.t("connections.add"), target: self, action: #selector(addConnection(_:)))
    private(set) lazy var editButton = ToolUI.button(L10n.t("connections.edit"), target: self, action: #selector(editSelected(_:)))
    private(set) lazy var deleteButton = ToolUI.button(L10n.t("connections.delete"), target: self, action: #selector(deleteSelected(_:)))
    private(set) lazy var connectButton = ToolUI.button(L10n.t("connections.connect"), target: self, action: #selector(connectSelected(_:)))
    /// Why Connect is off, or why the last try failed
    private let why = NSTextField(wrappingLabelWithString: " ")
    private var failure: (id: ConnectionID, text: String)?

    init(center: ConnectionCenter, sshConfig: URL) {
        self.center = center
        self.sshConfig = sshConfig
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = L10n.t("connections.title")
        window.contentMinSize = NSSize(width: 560, height: 280)
        window.center()
        super.init(window: window)
        buildUI()
        NotificationCenter.default.addObserver(self, selector: #selector(connectionsChanged(_:)), name: .nspaceConnectionsChanged, object: center)
    }

    @objc private func connectionsChanged(_ note: Notification) { updateButtons() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("UI is built in code; no xib") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(outline)
        Task { await reload() }
    }

    private func buildUI() {
        for (id, width) in [("name", 240), ("kind", 160), ("address", 240)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = L10n.t("connections.column.\(id)")
            column.width = CGFloat(width)
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.style = .plain
        outline.usesAlternatingRowBackgroundColors = true
        outline.rowHeight = 22
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(editSelected(_:))
        outline.setAccessibilityLabel(L10n.t("connections.title"))
        outline.onKey = { [weak self] in self?.handle($0) ?? false }
        let context = commandMenu()
        context.delegate = self
        outline.menu = context
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder

        let more = NSPopUpButton(frame: .zero, pullsDown: true)
        let moreMenu = commandMenu()
        // A pull-down button shows its first item as its face
        let face = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        face.image = NSImage.officialSymbol("ellipsis.circle", accessibility: L10n.t("connections.more"))
        moreMenu.insertItem(face, at: 0)
        more.menu = moreMenu
        more.toolTip = L10n.t("connections.more")
        more.setAccessibilityLabel(L10n.t("connections.more"))

        why.font = .systemFont(ofSize: 11)
        why.textColor = .secondaryLabelColor
        why.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [addButton, editButton, deleteButton, more, status, spacer, connectButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let root = NSView()
        for view in [scroll, buttons, why] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            ])
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            buttons.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            why.topAnchor.constraint(equalTo: buttons.bottomAnchor, constant: 8),
            why.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),
        ])
        window?.contentView = root
        updateButtons()
    }

    /// The same commands in the context menu and behind the More button
    private func commandMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ key: String, _ action: Selector, _ equivalent: String = "", _ modifiers: NSEvent.ModifierFlags = []) {
            let item = menu.addItem(withTitle: L10n.t(key), action: action, keyEquivalent: equivalent)
            item.keyEquivalentModifierMask = modifiers
            item.target = self
        }
        add("connections.connect", #selector(connectSelected(_:)), "\r", .command)
        add("connections.disconnect", #selector(disconnectSelected(_:)))
        add("menu.copyAddress", #selector(copyAddress(_:)))
        menu.addItem(.separator())
        add("connections.edit", #selector(editSelected(_:)))
        add("connections.duplicate", #selector(duplicateSelected(_:)))
        add("connections.delete", #selector(deleteSelected(_:)))
        menu.addItem(.separator())
        add("connections.moveUp", #selector(moveSelectedUp(_:)), "\u{F700}", .option)
        add("connections.moveDown", #selector(moveSelectedDown(_:)), "\u{F701}", .option)
        menu.addItem(.separator())
        add("connections.newFolder", #selector(newFolder(_:)))
        add("connections.importSSH", #selector(importSSHConfig(_:)))
        return menu
    }

    // MARK: List

    func reload(selecting id: UUID? = nil) async {
        let wanted = id ?? selected?.id
        do {
            list = try await library.list()
            if let problem = await library.takeProblem() { showProblem(L10n.t("alert.storeProblem.title"), ConnectionText.reason(problem)) }
        } catch {
            showProblem(L10n.t("alert.storeProblem.title"), ConnectionText.reason(error))
        }
        await center.refresh()      // Every change passes here. It reads the same list, so its failure was shown above.
        var known: [UUID: Row] = [:]
        func row(_ id: UUID) -> Row {
            let row = rowsByID[id] ?? Row(id: id)
            known[id] = row
            return row
        }
        func children(of folder: UUID?) -> [Row] {
            list.connections(in: folder).map {
                let row = row($0.id.value)
                row.connection = $0
                return row
            }
        }
        let folders = list.folders.map { folder in
            let row = row(folder.id)
            row.folder = folder
            row.children = children(of: folder.id)
            return row
        }
        let added = folders.filter { rowsByID[$0.id] == nil }
        rows = folders + children(of: nil)
        rowsByID = known
        outline.reloadData()
        added.forEach { outline.expandItem($0) }
        if let wanted, let row = known[wanted] { select(row) }
        status.stringValue = rows.isEmpty ? L10n.t("connections.empty") : ""
        updateButtons()
    }

    func select(_ row: Row) {
        if let folder = row.connection?.folderID, let parent = rowsByID[folder] { outline.expandItem(parent) }
        let index = outline.row(forItem: row)
        guard index >= 0 else { return }
        outline.selectRowIndexes([index], byExtendingSelection: false)
        outline.scrollRowToVisible(index)
    }

    var selected: Row? { outline.item(atRow: outline.selectedRow) as? Row }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Row)?.children.count ?? (item == nil ? rows.count : 0)
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Row)?.children[index] ?? rows[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Row)?.folder != nil }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? Row else { return nil }
        switch tableColumn?.identifier.rawValue {
        case "name": return nameCell(row)
        case "kind":
            guard let connection = row.connection else { return textCell("") }
            guard !connection.isEncrypted else { return textCell(ConnectionText.kind(connection.kind)) }
            let text = ConnectionText.kind(connection.kind) + ", " + L10n.t("connections.notEncrypted")
            let cell = textCell(text, color: Theme.cautionInk)
            cell.toolTip = text
            return cell
        default: return textCell(row.connection.map(ConnectionText.address) ?? "")
        }
    }

    /// Centred on the same line as the name
    private func textCell(_ text: String, color: NSColor = .secondaryLabelColor) -> NSView {
        let label = ToolUI.label(text, color: color)
        let cell = NSTableCellView()
        cell.textField = label
        label.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
        ])
        return cell
    }

    private func nameCell(_ row: Row) -> NSView {
        let label = ToolUI.label(row.name, size: 12, color: .labelColor)
        let isFolder = row.folder != nil
        let icon = NSImageView()
        // The folder's name alone would read like a connection's in VoiceOver
        icon.image = isFolder ? NSImage.officialSymbol("folder", accessibility: L10n.t("connections.field.folder"))
            : NSImage.officialSymbol("network", accessibility: "")
        icon.contentTintColor = .secondaryLabelColor
        if !isFolder { icon.makeDecorative() }
        let cell = NSTableCellView()
        cell.textField = label
        cell.imageView = icon
        for view in [icon, label] {
            view.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(view)
            view.centerYAnchor.constraint(equalTo: cell.centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor),
        ])
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        failure = nil
        updateButtons()
    }

    private func updateButtons() {
        editButton.isEnabled = selected != nil && !isWorking
        deleteButton.isEnabled = selected != nil && !isWorking
        addButton.isEnabled = !isWorking
        updateConnect()
    }

    /// While a connection opens, the same button stops it
    private func updateConnect() {
        let connection = selected?.connection
        let isOpening = connection.map { center.isOpening($0.id) } ?? false
        let refusal = connection.flatMap { center.providers.refusal(of: $0.kind) }
        connectButton.title = L10n.t(isOpening ? "common.cancel" : "connections.connect")
        connectButton.isEnabled = connection != nil && refusal == nil && !isWorking
        let help = connection == nil ? L10n.t("connections.connect.selectFirst") : refusal
        connectButton.toolTip = help
        connectButton.setAccessibilityHelp(help)
        let failed = failure.flatMap { $0.id == connection?.id && !isOpening ? $0.text : nil }
        // Never empty, so that the window keeps its height
        why.stringValue = isOpening ? L10n.f("connections.connecting", connection?.name ?? "") : failed ?? refusal ?? " "
        why.textColor = failed == nil ? .secondaryLabelColor : Theme.troubleInk
    }

    /// For tests: the line under the list
    var statusText: String { why.stringValue }

    /// A right click acts on the row under the pointer
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard outline.clickedRow >= 0, outline.clickedRow != outline.selectedRow else { return }
        outline.selectRowIndexes([outline.clickedRow], byExtendingSelection: false)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard !isWorking else { return false }
        switch item.action {
        case #selector(newFolder(_:)), #selector(importSSHConfig(_:)): return true
        case #selector(duplicateSelected(_:)): return selected?.connection != nil
        case #selector(connectSelected(_:)):
            let refusal = selected?.connection.flatMap { center.providers.refusal(of: $0.kind) }
            item.toolTip = refusal
            item.setAccessibilityHelp(refusal)
            return selected?.connection.map { refusal == nil && !center.isOpening($0.id) } ?? false
        case #selector(disconnectSelected(_:)): return selected?.connection.map { center.isInUse($0.id) } ?? false
        case #selector(copyAddress(_:)): return selectedRoot.flatMap(ConnectionDirectory.address) != nil
        case #selector(moveSelectedUp(_:)): return canMove(by: -1)
        case #selector(moveSelectedDown(_:)): return canMove(by: 1)
        default: return selected != nil
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (event.keyCode, modifiers) {
        case (36, []), (76, []): editSelected(nil)              // Return, Enter
        case (36, .command), (76, .command): connectSelected(nil)
        case (51, []), (117, []): deleteSelected(nil)           // Delete, Forward Delete
        case (126, .option): moveSelectedUp(nil)
        case (125, .option): moveSelectedDown(nil)
        default: return false
        }
        return true
    }

    // MARK: Connecting

    private var selectedRoot: FileLocation? {
        (selected?.connection).map { .remote(RemoteLocation(connection: $0.id)) }
    }

    @objc func connectSelected(_ sender: Any?) {
        guard canPresent, let connection = selected?.connection, center.providers.refusal(of: connection.kind) == nil else { return }
        Task {
            if center.isOpening(connection.id) { await center.disconnect(connection.id) } else { await connect(connection) }
        }
    }

    func connect(_ connection: SavedConnection) async {
        failure = nil
        do {
            let folder = try await center.openFolder(connection.id)
            onOpen?(folder)
        } catch is CancellationError {
        } catch {
            let text = RemoteErrorText.message(for: error)
            failure = (connection.id, text)
            updateButtons()
            NSAccessibility.post(element: connectButton, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    @objc func disconnectSelected(_ sender: Any?) {
        guard let connection = selected?.connection else { return }
        Task { await center.disconnect(connection.id) }
    }

    @objc func copyAddress(_ sender: Any?) {
        guard let root = selectedRoot else { return }
        FileOpsCoordinator.copyAddresses([root], to: .general, in: window)
    }

    /// Opens the settings of one connection, from elsewhere in the app
    func edit(_ id: ConnectionID) async {
        super.showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        await reload(selecting: id.value)
        if selected?.connection?.id == id { editSelected(nil) }
    }

    /// The sheet for a connection that is not saved yet, which opens as soon as it is
    func addAndConnect(_ connection: SavedConnection, password: Secret?) async {
        super.showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        await reload()
        guard canPresent else { return NSSound.beep() }
        var form = ConnectionForm(connection)
        if let password { form.secrets[.password] = String(decoding: password.reveal(), as: UTF8.self) }
        present(form, isNew: true, savedSecrets: [], thenConnect: true)
    }

    // MARK: Actions

    /// Runs one change at a time: the Keychain can keep it waiting. A failure is shown, and the list is read again either way.
    @discardableResult
    private func perform(_ failureTitle: String, selecting id: UUID? = nil, _ change: () async throws -> UUID?) async -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        updateButtons()
        var target = id
        var failure: (any Error)?
        do { target = try await change() ?? id } catch { failure = error }
        isWorking = false
        await reload(selecting: target)
        if let failure { showProblem(failureTitle, ConnectionText.reason(failure)) }
        return failure == nil
    }

    private var canPresent: Bool { window?.attachedSheet == nil && !isWorking }

    @objc func addConnection(_ sender: Any?) {
        guard canPresent else { return }
        let folder = selected?.folder?.id ?? selected?.connection?.folderID
        present(ConnectionForm(folderID: folder), isNew: true, savedSecrets: [])
    }

    @objc func editSelected(_ sender: Any?) {
        guard canPresent, let row = selected else { return }
        if let folder = row.folder { return editFolder(folder) }
        guard let connection = row.connection else { return }
        isWorking = true
        Task {
            var saved: Set<CredentialKind> = []
            var failure: (any Error)?
            do { saved = try await library.savedSecrets(of: connection.id) } catch { failure = error }
            var trusted: [TrustedServer] = []
            var consent: ClearTextConsent?
            var lost: (any Error)?
            do {
                consent = try await center.trust.clearTextConsent(of: connection)
                trusted = try await center.trustedServers(of: connection)
            } catch { lost = error }
            isWorking = false
            updateButtons()
            // Without knowing which secrets are saved, the sheet would claim there are none
            if let failure { return showProblem(L10n.f("connections.failed.edit", connection.name), ConnectionText.reason(failure)) }
            present(ConnectionForm(connection), isNew: false, savedSecrets: saved, trusted: trusted, consent: consent)
            guard let lost else { return }
            showProblem(L10n.t("alert.storeProblem.title"), ConnectionText.reason(lost))
            _ = await center.trust.takeProblem()        // Shown just now
        }
    }

    private func present(_ form: ConnectionForm, isNew: Bool, savedSecrets: Set<CredentialKind>, trusted: [TrustedServer] = [],
                         consent: ClearTextConsent? = nil, thenConnect: Bool = false) {
        guard let window, window.attachedSheet == nil else { return }
        let sheet = makeSheet(form, isNew: isNew, savedSecrets: savedSecrets, trusted: trusted, consent: consent, thenConnect: thenConnect)
        self.sheet = sheet
        sheet.present(in: window)
    }

    func makeSheet(_ form: ConnectionForm, isNew: Bool, savedSecrets: Set<CredentialKind>, trusted: [TrustedServer] = [],
                   consent: ClearTextConsent? = nil, thenConnect: Bool = false) -> ConnectionEditSheetController {
        let others = list.connections.filter { $0.id != form.id }
        return ConnectionEditSheetController(form: form, isNew: isNew, folders: list.folders, savedSecrets: savedSecrets, others: others,
                                             trusted: trusted, forget: { [center] server in
            try await center.trust.forget(server)
            await center.disconnect(form.id)        // It was opened with an identity that no longer counts
        }, consent: consent, forgetConsent: { [center] in
            try await center.forgetClearText(of: form.id)
        }, save: { [weak self, library] form in
            do {
                try await library.save(form.connection, secrets: form.secretChanges)
            } catch {
                await self?.reload(selecting: form.id.value)      // The connection may be there without its secrets
                throw error
            }
            await self?.reload(selecting: form.id.value)
            if thenConnect { Task { await self?.connect(form.connection) } }
        }, onClose: { [weak self] in self?.sheet = nil })
    }

    @objc func duplicateSelected(_ sender: Any?) {
        guard canPresent, let connection = selected?.connection else { return }
        Task { await duplicate(connection) }
    }

    /// Without its secrets when the Keychain refuses them, but only if the user agrees
    func duplicate(_ connection: SavedConnection, includingSecrets: Bool = true) async {
        guard !isWorking else { return }
        isWorking = true
        updateButtons()
        var copyID: ConnectionID?
        var failure: (any Error)?
        do {
            copyID = try await library.duplicate(connection.id, named: L10n.f("connections.copyName", connection.name), includingSecrets: includingSecrets).id
        } catch { failure = error }
        isWorking = false
        await reload(selecting: (copyID ?? connection.id).value)
        guard let failure else { return }
        let title = L10n.f("connections.failed.duplicate", connection.name)
        guard let error = failure as? ConnectionError, !error.connectionWasSaved,
              [.keychainDenied, .keychainLocked, .keychainFailed].contains(error.reason) else {
            return showProblem(title, ConnectionText.reason(failure))
        }
        let answer = await ask(title, ConnectionText.reason(failure), action: L10n.t("connections.duplicateWithoutSecrets"))
        if answer { await duplicate(connection, includingSecrets: false) }
    }

    @objc func deleteSelected(_ sender: Any?) {
        guard canPresent, let row = selected else { return }
        let name = row.name, isFolder = row.folder != nil, id = row.id
        var message = L10n.t(isFolder ? "connections.delete.folder" : "connections.delete.message")
        // They stay on this Mac, and can no longer be sent
        if !isFolder, let unsent = RemoteEditing.current?.unsent(on: id), !unsent.isEmpty {
            message += "\n\n" + L10n.f("connections.delete.unsent", unsent.compactMap(\.location.displayName).joined(separator: ", "))
        }
        Task { [message] in
            guard await ask(L10n.f("connections.delete.title", name), message,
                            action: L10n.t("connections.delete.confirm")) else { return }
            await delete(id, isFolder: isFolder, name: name)
        }
    }

    func delete(_ id: UUID, isFolder: Bool, name: String) async {
        await perform(L10n.f("connections.failed.delete", name)) {
            if isFolder { try await library.deleteFolder(id) } else { try await library.delete(ConnectionID(id)) }
            return nil
        }
    }

    @objc func moveSelectedUp(_ sender: Any?) { moveSelected(by: -1) }
    @objc func moveSelectedDown(_ sender: Any?) { moveSelected(by: 1) }

    private func canMove(by step: Int) -> Bool {
        guard let row = selected else { return false }
        if row.folder != nil {
            return list.folders.firstIndex { $0.id == row.id }.map { list.folders.indices.contains($0 + step) } ?? false
        }
        let siblings = list.connections(in: row.connection?.folderID)
        return siblings.firstIndex { $0.id.value == row.id }.map { siblings.indices.contains($0 + step) } ?? false
    }

    private func moveSelected(by step: Int) {
        guard canPresent, canMove(by: step), let row = selected else { return }
        let id = row.id, isFolder = row.folder != nil
        Task {
            await perform(L10n.t("connections.failed.save"), selecting: id) {
                if isFolder { try await library.moveFolder(id, by: step) } else { try await library.moveConnection(ConnectionID(id), by: step) }
                return nil
            }
        }
    }

    // MARK: Folders

    @objc func newFolder(_ sender: Any?) {
        guard canPresent else { return }
        editFolder(ConnectionFolder(name: ""))
    }

    private func editFolder(_ folder: ConnectionFolder) {
        let field = NSTextField(string: folder.name)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        field.placeholderString = L10n.t("connections.folder.name")
        field.setAccessibilityLabel(L10n.t("connections.folder.name"))
        Task {
            guard await ask(L10n.t(folder.name.isEmpty ? "connections.folder.new" : "connections.folder.rename"), "",
                            action: L10n.t("connections.save"), field: field, isDestructive: false) else { return }
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return showProblem(L10n.t("connections.failed.save"), L10n.t("connections.problem.nameMissing")) }
            await perform(L10n.t("connections.failed.save"), selecting: folder.id) {
                try await library.save(ConnectionFolder(id: folder.id, name: name))
                return folder.id
            }
        }
    }

    // MARK: SSH configuration

    @objc func importSSHConfig(_ sender: Any?) {
        guard canPresent else { return }
        Task {
            guard let plan = await planImport() else { return }
            let left = Self.leftOut(plan)
            guard !plan.new.isEmpty else {
                return showProblem(L10n.t("connections.import.nothing"), left, style: .informational)
            }
            let names = plan.new.prefix(12).map { "\($0.name) (\(ConnectionText.address($0)))" }.joined(separator: "\n")
                + (plan.new.count > 12 ? "\n…" : "")
            let message = [names, left, L10n.t("connections.import.scope")].filter { !$0.isEmpty }.joined(separator: "\n\n")
            guard await ask(L10n.f("connections.import.title", plan.new.count), message,
                            action: L10n.t("connections.import.confirm"), isDestructive: false) else { return }
            await add(plan)
        }
    }

    /// nil when the file could not be read, which was then shown
    func planImport() async -> SSHImportPlan? {
        let url = sshConfig
        do {
            let config = try await Task.detached { try SSHConfig.read(from: url) }.value
            return SSHImportPlan(config, existing: list.connections, localUser: NSUserName())
        } catch {
            let missing = (error as? ConnectionError)?.reason == .notFound
            showProblem(L10n.t("connections.failed.import"), missing ? L10n.f("connections.import.noFile", url.path) : ConnectionText.reason(error))
            return nil
        }
    }

    func add(_ plan: SSHImportPlan) async {
        await perform(L10n.t("connections.failed.import"), selecting: plan.new.first?.id.value) {
            try await library.add(plan.new)
            return nil
        }
    }

    static func leftOut(_ plan: SSHImportPlan) -> String {
        var lines: [String] = []
        if plan.known > 0 { lines.append(L10n.f("connections.import.known", plan.known)) }
        if plan.unusable > 0 { lines.append(L10n.f("connections.import.unusable", plan.unusable)) }
        if plan.isPartial { lines.append(L10n.t("connections.import.partial")) }
        return lines.joined(separator: "\n")
    }

    // MARK: Dialogs

    /// Told apart from a sheet the user opened, so tests can read it
    private(set) var lastProblem: (title: String, message: String)?

    private func showProblem(_ title: String, _ message: String, style: NSAlert.Style = .warning) {
        lastProblem = (title, message)
        guard let window, window.isVisible else { return }
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        // On top of an open sheet when there is one: a sheet queued behind it would come too late
        alert.beginSheetModal(for: window.attachedSheet ?? window)
    }

    /// Cancel comes first when the action destroys something, so Return never does
    private func ask(_ title: String, _ message: String, action: String, field: NSTextField? = nil, isDestructive: Bool = true) async -> Bool {
        guard let window, window.isVisible else { return false }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let titles = isDestructive ? [L10n.t("common.cancel"), action] : [action, L10n.t("common.cancel")]
        titles.forEach { alert.addButton(withTitle: $0) }
        if let field {
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
        }
        let answer = await withCheckedContinuation { done in
            alert.beginSheetModal(for: window) { done.resume(returning: $0) }
        }
        return answer == (isDestructive ? .alertSecondButtonReturn : .alertFirstButtonReturn)
    }
}

/// Hands key presses to the window first, for Return, Delete and moving
private final class ConnectionOutlineView: NSOutlineView {
    var onKey: ((NSEvent) -> Bool)?
    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }
}

extension AppDelegate {
    /// Each run of the UI test gets an empty set of secrets, never the Keychain
    static func makeConnectionCenter() -> ConnectionCenter {
        let credentials: any CredentialStore = TestIsolation.isActive ? MemoryCredentialStore() : KeychainCredentialStore()
        return ConnectionCenter(library: ConnectionLibrary(directory: supportDirectory, credentials: credentials),
                                trust: TrustStore(directory: supportDirectory))
    }

    func makeConnectionManager() -> ConnectionManagerWindowController {
        let manager = ConnectionManagerWindowController(
            center: connectionCenter,
            sshConfig: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config"))
        manager.onOpen = { [weak self] location in self?.showRemote(location) }
        return manager
    }

    /// Before the session is restored, whose tabs may be on a server
    func startConnections() async {
        ConnectionCenter.current = connectionCenter
        connectionCenter.onEdit = { [weak self] id in Task { await self?.connectionManager.edit(id) } }
        connectionCenter.onNew = { [weak self] connection, password in
            Task { await self?.connectionManager.addAndConnect(connection, password: password) }
        }
        // A list that cannot be read is told again, with its reason, by the first tab that needs it
        ProblemAlert.show(await connectionCenter.refresh() as? ConnectionError)
        ProblemAlert.show(await connectionCenter.library.takeProblem())
    }

    private func showRemote(_ location: FileLocation) {
        let wc = activeMainWindowController() ?? openWindow(at: FileManager.default.homeDirectoryForCurrentUser)
        wc.window?.makeKeyAndOrderFront(nil)
        wc.grid.activePane.navigate(to: location)
    }

    @objc func showConnections(_ sender: Any?) { connectionManager.showWindow(sender) }
}
