import AppKit
import Connections
import NSpaceContracts

/// Adds or edits one connection. Problems show in the sheet, which stays open until the connection is saved.
@MainActor
final class ConnectionEditSheetController: NSObject, NSTextFieldDelegate {
    typealias Save = @MainActor (ConnectionForm) async throws -> Void
    typealias Forget = @MainActor (TrustedServer) async throws -> Void

    private(set) var form: ConnectionForm
    private let folders: [ConnectionFolder]
    private let savedSecrets: Set<CredentialKind>
    private let others: [SavedConnection]
    private(set) var trusted: [TrustedServer]
    private let forget: Forget
    /// That the connection may go without encryption
    private(set) var consent: ClearTextConsent?
    private let forgetConsent: @MainActor () async throws -> Void
    private let save: Save
    private let onClose: @MainActor () -> Void
    let panel = ToolUI.panel(width: 480, height: 400)

    private let gridHolder = NSStackView()
    /// What was accepted for this server, each with a way to take it back
    private let trustHolder = NSStackView()
    private let cautionLabel = NSTextField(wrappingLabelWithString: "")
    private let problemLabel = NSTextField(wrappingLabelWithString: "")
    private lazy var saveButton = ToolUI.button(L10n.t("connections.save"), target: self, action: #selector(saveTapped))
    private lazy var cancelButton = ToolUI.button(L10n.t("common.cancel"), target: self, action: #selector(cancelTapped))
    private var texts: [(field: NSTextField, path: WritableKeyPath<ConnectionForm, String>)] = []
    private var checks: [(button: NSButton, path: WritableKeyPath<ConnectionForm, Bool>)] = []
    private var secretFields: [(field: NSTextField, kind: CredentialKind)] = []
    private var forgetButtons: [(button: NSButton, kind: CredentialKind)] = []
    private var isSaving = false

    init(form: ConnectionForm, isNew: Bool, folders: [ConnectionFolder], savedSecrets: Set<CredentialKind>, others: [SavedConnection] = [],
         trusted: [TrustedServer] = [], forget: @escaping Forget = { _ in }, consent: ClearTextConsent? = nil,
         forgetConsent: @escaping @MainActor () async throws -> Void = {}, save: @escaping Save,
         onClose: @escaping @MainActor () -> Void = {}) {
        self.form = form
        self.folders = folders
        self.savedSecrets = savedSecrets
        self.others = others
        self.trusted = trusted
        self.forget = forget
        self.consent = consent
        self.forgetConsent = forgetConsent
        self.save = save
        self.onClose = onClose
        super.init()
        gridHolder.orientation = .vertical
        gridHolder.alignment = .leading
        trustHolder.orientation = .vertical
        trustHolder.alignment = .leading
        trustHolder.spacing = 4
        cautionLabel.font = .systemFont(ofSize: 11)
        cautionLabel.textColor = .labelColor
        cautionLabel.preferredMaxLayoutWidth = 440
        problemLabel.font = .systemFont(ofSize: 11)
        problemLabel.textColor = Theme.troubleInk
        problemLabel.isHidden = true
        problemLabel.preferredMaxLayoutWidth = 440
        let note = NSTextField(wrappingLabelWithString: L10n.t("connections.secretsNote"))
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 440
        saveButton.keyEquivalent = "\r"
        cancelButton.keyEquivalent = "\u{1b}"
        let title = L10n.t(isNew ? "connections.add.title" : "connections.edit.title")
        panel.title = title
        ToolUI.fill(panel, with: [ToolUI.title(title), gridHolder, trustHolder, cautionLabel, note, problemLabel, ToolUI.buttonRow([cancelButton, saveButton])])
        rebuildTrust()
        rebuild()
    }

    func present(in host: NSWindow) {
        host.beginSheet(panel) { _ in }
        panel.makeFirstResponder(field(for: form.host.isEmpty ? .hostMissing : .nameMissing))
    }

    // MARK: Form

    /// The rows depend on the kind and on how it signs in
    private func rebuild() {
        texts = []
        checks = []
        secretFields = []
        forgetButtons = []
        gridHolder.views.forEach { $0.removeFromSuperview() }

        var rows: [[NSView]] = [
            popupRow("connections.field.kind", ConnectionKind.allCases.map(ConnectionText.kind),
                     selected: ConnectionKind.allCases.firstIndex(of: form.kind)!, #selector(kindChanged(_:))),
            textRow("connections.field.name", \.name, placeholder: L10n.t("connections.placeholder.name")),
        ]
        if !folders.isEmpty {
            rows.append(popupRow("connections.field.folder", [L10n.t("connections.noFolder")] + folders.map(\.name),
                                 selected: folders.firstIndex { $0.id == form.folderID }.map { $0 + 1 } ?? 0, #selector(folderChanged(_:))))
        }
        rows += [
            textRow("connections.field.host", \.host, placeholder: L10n.t(form.kind == .s3 ? "connections.placeholder.s3Host" : "connections.placeholder.host")),
            textRow("connections.field.port", \.port, placeholder: String(form.options.defaultPort)),
        ]
        rows.append(textRow(form.kind == .s3 ? "connections.field.accessKeyID" : "connections.field.user", \.user,
                            placeholder: form.kind == .sftp ? "" : L10n.t(form.kind == .smb ? "connections.placeholder.macOSAsks" : "connections.placeholder.guest")))
        switch form.kind {
        case .sftp:
            rows.append(popupRow("connections.field.authentication", SFTPOptions.Authentication.allCases.map { L10n.t("connections.auth.\($0.rawValue)") },
                                 selected: SFTPOptions.Authentication.allCases.firstIndex(of: form.sftp.authentication)!, #selector(sftpAuthenticationChanged(_:))))
            if form.sftp.authentication == .key { rows.append(identityRow()) }
        case .ftp: break
        case .ftps:
            rows.append(popupRow("connections.field.encryption", ["explicit", "implicit"].map { L10n.t("connections.encryption.\($0)") },
                                 selected: form.ftps.implicit ? 1 : 0, #selector(encryptionChanged(_:))))
        case .webdav:
            rows.append(checkRow("connections.option.https", \.webdav.usesTLS))
            rows.append(popupRow("connections.field.authentication", WebDAVOptions.Authentication.allCases.map { L10n.t("connections.auth.\($0.rawValue)") },
                                 selected: WebDAVOptions.Authentication.allCases.firstIndex(of: form.webdav.authentication)!, #selector(webdavAuthenticationChanged(_:))))
        case .smb:
            rows.append(checkRow("connections.option.guest", \.smb.guest))
            rows.append(textRow("connections.field.share", \.smb.share, placeholder: L10n.t("connections.placeholder.share")))
            rows.append(textRow("connections.field.domain", \.smb.domain, placeholder: L10n.t("connections.placeholder.optional")))
        case .s3:
            rows.append(textRow("connections.field.region", \.s3.region, placeholder: "us-east-1"))
            rows.append(textRow("connections.field.bucket", \.s3.bucket, placeholder: L10n.t("connections.placeholder.optional")))
            rows.append(checkRow("connections.option.https", \.s3.usesTLS))
            rows.append(checkRow("connections.option.pathStyle", \.s3.pathStyle))
        }
        rows += form.options.secretKinds.map(secretRow)
        rows.append(textRow("connections.field.path", \.initialPath, placeholder: L10n.t("connections.placeholder.path")))

        let grid = NSGridView(views: rows)
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 128
        grid.column(at: 1).width = 304
        gridHolder.addArrangedSubview(grid)
        updateCaution()
        fit()
        panel.recalculateKeyViewLoop()
    }

    private func fit() {
        panel.layoutIfNeeded()
        if let size = panel.contentView?.fittingSize { panel.setContentSize(NSSize(width: 480, height: size.height)) }
    }

    // MARK: Cautions

    /// Neither keeps the connection from being saved
    var cautionText: String { cautionLabel.isHidden ? "" : cautionLabel.stringValue }

    private func updateCaution() {
        let connection = form.connection
        var lines: [String] = []
        if !connection.isEncrypted { lines.append(L10n.t("connections.caution.clearText")) }
        if connection.kind == .smb { lines.append(L10n.t("connections.caution.smb")) }
        if !connection.host.isEmpty || connection.kind == .s3, let twin = others.first(where: { $0.sharesAccount(with: connection) }) {
            lines.append(L10n.f("connections.caution.twin", twin.name))
        }
        let text = lines.joined(separator: "\n")
        guard text != cautionLabel.stringValue || cautionLabel.isHidden != text.isEmpty else { return }
        cautionLabel.stringValue = text
        cautionLabel.isHidden = text.isEmpty
        fit()
    }

    // MARK: Trusted identities

    private func rebuildTrust() {
        trustHolder.views.forEach { $0.removeFromSuperview() }
        trustHolder.isHidden = trusted.isEmpty && consent == nil
        if let consent {
            let server = ConnectionText.endpoint(host: consent.host, port: consent.port)
            let label = NSTextField(wrappingLabelWithString: L10n.f("connections.consent.clearText", server, Self.day.string(from: consent.added)))
            label.font = .systemFont(ofSize: 11)
            label.preferredMaxLayoutWidth = 320
            let remove = removeButton("connections.consent.clearText.remove", #selector(removeConsentTapped), about: server)
            trustHolder.addArrangedSubview(row(label, remove))
        }
        guard !trusted.isEmpty else { return }
        trustHolder.addArrangedSubview(ToolUI.label(L10n.t("connections.trusted")))
        for (index, server) in trusted.enumerated() {
            let name = ToolUI.label(UntrustedText.display("\(server.identity.label.prefix(80)), \(server.identity.host):\(server.identity.port)"), color: .labelColor)
            let fingerprint = NSTextField(wrappingLabelWithString: server.identity.fingerprint)
            fingerprint.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            fingerprint.lineBreakMode = .byCharWrapping
            fingerprint.preferredMaxLayoutWidth = 320
            fingerprint.setAccessibilityLabel(L10n.t("connections.ask.fingerprint"))
            let texts = NSStackView(views: [name, fingerprint])
            texts.orientation = .vertical
            texts.alignment = .leading
            texts.spacing = 0
            let remove = removeButton("connections.trusted.remove", #selector(removeTrust(_:)), about: name.stringValue)
            remove.tag = index
            trustHolder.addArrangedSubview(row(texts, remove))
        }
    }

    private static let day: DateFormatter = {
        let format = DateFormatter()
        format.dateStyle = .medium
        return format
    }()

    private func removeButton(_ key: String, _ action: Selector, about name: String) -> NSButton {
        let button = ToolUI.button(L10n.t(key), target: self, action: action)
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
        button.setAccessibilityLabel(L10n.t(key) + ", " + name)
        return button
    }

    private func row(_ text: NSView, _ button: NSButton) -> NSView {
        text.widthAnchor.constraint(equalToConstant: 328).isActive = true
        let row = NSStackView(views: [text, button])
        row.orientation = .horizontal
        row.spacing = 8
        return row
    }

    @objc private func removeConsentTapped() { Task { await removeConsent() } }

    /// At once and without a question: it only makes the connection safer
    func removeConsent() async {
        do {
            try await forgetConsent()
            consent = nil
            rebuildTrust()
            fit()
        } catch {
            show(ConnectionText.reason(error))
        }
    }

    @objc private func removeTrust(_ sender: NSButton) {
        guard trusted.indices.contains(sender.tag) else { return }
        let server = trusted[sender.tag]
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.t("connections.trusted.remove.title")
        alert.informativeText = L10n.t("connections.trusted.remove.message")
        // Cancel first, so Return never lowers the protection
        [L10n.t("common.cancel"), L10n.t("connections.trusted.remove")].forEach { alert.addButton(withTitle: $0) }
        alert.beginSheetModal(for: panel) { [weak self] answer in
            guard answer == .alertSecondButtonReturn else { return }
            Task { await self?.removeTrust(in: server) }
        }
    }

    /// At once, not with Save: it is not a part of the connection
    func removeTrust(in server: TrustedServer) async {
        do {
            try await forget(server)
            trusted.removeAll { $0 == server }
            rebuildTrust()
            fit()
        } catch {
            show(ConnectionText.reason(error))
        }
    }

    private func caption(_ key: String) -> NSTextField { ToolUI.label(L10n.t(key)) }

    private func textRow(_ key: String, _ path: WritableKeyPath<ConnectionForm, String>, placeholder: String = "") -> [NSView] {
        let field = ToolUI.field(form[keyPath: path], placeholder: placeholder, delegate: self)
        field.setAccessibilityLabel(L10n.t(key))
        field.widthAnchor.constraint(equalToConstant: path == \ConnectionForm.port ? 80 : 304).isActive = true
        texts.append((field, path))
        return [caption(key), field]
    }

    private func checkRow(_ key: String, _ path: WritableKeyPath<ConnectionForm, Bool>) -> [NSView] {
        let check = ToolUI.check(L10n.t(key), target: self, action: #selector(checkChanged(_:)))
        check.state = form[keyPath: path] ? .on : .off
        checks.append((check, path))
        return [NSGridCell.emptyContentView, check]
    }

    private func popupRow(_ key: String, _ titles: [String], selected: Int, _ action: Selector) -> [NSView] {
        let popup = ToolUI.popup([], label: L10n.t(key), target: self, action: action)
        // Through the menu: addItems(withTitles:) would merge two folders with the same name
        for title in titles { popup.menu?.addItem(withTitle: title, action: nil, keyEquivalent: "") }
        popup.selectItem(at: selected)
        return [caption(key), popup]
    }

    private func identityRow() -> [NSView] {
        let row = textRow("connections.field.identity", \.sftp.identityPath, placeholder: "~/.ssh/id_ed25519")
        let choose = ToolUI.button(L10n.t("connections.chooseKey"), target: self, action: #selector(chooseKey))
        choose.controlSize = .small
        choose.font = .systemFont(ofSize: 11)
        let field = row[1]
        field.constraints.filter { $0.firstAttribute == .width }.forEach { $0.isActive = false }
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        return [row[0], Self.pair(field, choose)]
    }

    private func secretRow(_ kind: CredentialKind) -> [NSView] {
        let key = ConnectionText.secretKey(kind, for: form.kind)
        let field = NSSecureTextField()
        field.stringValue = form.secrets[kind] ?? ""
        field.controlSize = .small
        field.font = .systemFont(ofSize: 11)
        field.delegate = self
        field.setAccessibilityLabel(L10n.t(key))
        secretFields.append((field, kind))
        guard savedSecrets.contains(kind) else {
            field.widthAnchor.constraint(equalToConstant: 304).isActive = true
            return [caption(key), field]
        }
        field.placeholderString = L10n.t("connections.secret.saved")
        field.setAccessibilityHelp(L10n.t("connections.secret.saved"))
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        let forget = ToolUI.check(L10n.t("connections.secret.forget"), target: self, action: #selector(forgetChanged(_:)))
        forget.setAccessibilityLabel(L10n.t("connections.secret.forget") + ", " + L10n.t(key))
        forget.state = form.forgotten.contains(kind) ? .on : .off
        forgetButtons.append((forget, kind))
        return [caption(key), Self.pair(field, forget)]
    }

    private static func pair(_ field: NSView, _ trailing: NSView) -> NSView {
        let stack = NSStackView(views: [field, trailing])
        stack.orientation = .horizontal
        stack.alignment = .firstBaseline
        stack.spacing = 8
        stack.widthAnchor.constraint(equalToConstant: 304).isActive = true
        return stack
    }

    // MARK: Changes

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if let text = texts.first(where: { $0.field === field }) { form[keyPath: text.path] = field.stringValue }
        if let secret = secretFields.first(where: { $0.field === field }) { form.secrets[secret.kind] = field.stringValue }
        updateCaution()
        show(nil)
    }

    @objc private func kindChanged(_ sender: NSPopUpButton) {
        form.kind = ConnectionKind.allCases[sender.indexOfSelectedItem]
        rebuildKeepingFocus(on: "connections.field.kind")
    }

    @objc private func folderChanged(_ sender: NSPopUpButton) {
        form.folderID = sender.indexOfSelectedItem > 0 ? folders[sender.indexOfSelectedItem - 1].id : nil
    }

    @objc private func sftpAuthenticationChanged(_ sender: NSPopUpButton) {
        form.sftp.authentication = SFTPOptions.Authentication.allCases[sender.indexOfSelectedItem]
        rebuildKeepingFocus(on: "connections.field.authentication")
    }

    @objc private func webdavAuthenticationChanged(_ sender: NSPopUpButton) {
        form.webdav.authentication = WebDAVOptions.Authentication.allCases[sender.indexOfSelectedItem]
        rebuildKeepingFocus(on: "connections.field.authentication")
    }

    /// The usual port differs too, so the row above has to follow
    @objc private func encryptionChanged(_ sender: NSPopUpButton) {
        form.ftps.implicit = sender.indexOfSelectedItem == 1
        rebuildKeepingFocus(on: "connections.field.encryption")
    }

    /// The popup the user just used is replaced by the rebuild, and the keyboard must not lose its place
    private func rebuildKeepingFocus(on key: String) {
        show(nil)
        rebuild()
        let grid = gridHolder.views.first as? NSGridView
        let popups = grid?.subviews.compactMap { $0 as? NSPopUpButton } ?? []
        if let popup = popups.first(where: { $0.accessibilityLabel() == L10n.t(key) }) { panel.makeFirstResponder(popup) }
    }

    @objc private func checkChanged(_ sender: NSButton) {
        guard let check = checks.first(where: { $0.button === sender }) else { return }
        form[keyPath: check.path] = sender.state == .on
        if check.path == \ConnectionForm.smb.guest {        // A guest has no password
            rebuild()
            if let button = checks.first(where: { $0.path == check.path })?.button { panel.makeFirstResponder(button) }
        }
        // The usual port follows TLS
        texts.first { $0.path == \ConnectionForm.port }?.field.placeholderString = String(form.options.defaultPort)
        updateCaution()
    }

    @objc private func forgetChanged(_ sender: NSButton) {
        guard let kind = forgetButtons.first(where: { $0.button === sender })?.kind else { return }
        if sender.state == .on { form.forgotten.insert(kind) } else { form.forgotten.remove(kind) }
    }

    /// Takes the path only: the key itself is never opened
    @objc private func chooseKey() {
        let open = NSOpenPanel()
        open.showsHiddenFiles = true
        open.canChooseDirectories = false
        open.message = L10n.t("connections.chooseKey.message")
        open.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
        open.beginSheetModal(for: panel) { [self] response in
            guard response == .OK, let url = open.url else { return }
            form.sftp.identityPath = (url.path as NSString).abbreviatingWithTildeInPath
            texts.first { $0.path == \ConnectionForm.sftp.identityPath }?.field.stringValue = form.sftp.identityPath
            show(nil)
        }
    }

    // MARK: Saving

    var problemText: String { problemLabel.isHidden ? "" : problemLabel.stringValue }

    @objc private func saveTapped() { Task { await submit() } }

    /// True when the connection was saved and the sheet closed
    @discardableResult
    func submit() async -> Bool {
        guard !isSaving else { return false }
        let problems = form.problems
        guard problems.isEmpty else {
            show(problems.map(ConnectionText.problem).joined(separator: "\n"))
            panel.makeFirstResponder(field(for: problems[0]))
            return false
        }
        setSaving(true)     // The Keychain can keep it waiting for the user
        defer { setSaving(false) }
        do {
            try await save(form)
        } catch {
            show(ConnectionText.reason(error))
            return false
        }
        close()
        return true
    }

    private func setSaving(_ saving: Bool) {
        isSaving = saving
        saveButton.isEnabled = !saving
        cancelButton.isEnabled = !saving
    }

    @objc private func cancelTapped() { close() }

    private func close() {
        // Nothing typed outlives the sheet
        form.secrets = [:]
        secretFields.forEach { $0.field.stringValue = "" }
        panel.sheetParent?.endSheet(panel)
        onClose()
    }

    private func show(_ problem: String?) {
        guard (problem ?? "") != problemText else { return }
        problemLabel.stringValue = problem ?? ""
        problemLabel.isHidden = problem == nil
        fit()
        if let problem {
            NSAccessibility.post(element: panel, notification: .announcementRequested,
                                 userInfo: [.announcement: problem, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    private func field(for problem: ConnectionProblem) -> NSTextField? {
        let path: WritableKeyPath<ConnectionForm, String> = switch problem {
        case .nameMissing, .nameInvalid: \.name
        case .hostMissing, .hostInvalid: \.host
        case .portInvalid: \.port
        case .userMissing, .userInvalid: \.user
        case .pathInvalid: \.initialPath
        case .identityMissing, .identityInvalid: \.sftp.identityPath
        case .shareInvalid: \.smb.share
        case .domainInvalid: \.smb.domain
        case .regionMissing, .regionInvalid: \.s3.region
        case .bucketInvalid: \.s3.bucket
        }
        return texts.first { $0.path == path }?.field
    }
}
