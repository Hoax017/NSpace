import AppKit
import Connections
import NSpaceContracts
import NSpaceWeb

/// What NSpace asks while it opens a connection. No text of one holds a secret.
enum ConnectionQuestion: Hashable, Sendable {
    /// `rejected`: the server refused the last answer. `isSaved`: that answer came from the Keychain.
    /// `prompt`: the server's own words.
    case secret(CredentialKind, SavedConnection, rejected: Bool, isSaved: Bool, prompt: ServerPrompt?)
    /// A server never seen, or a certificate macOS does not trust
    case newIdentity(ServerIdentity, SavedConnection)
    /// Only informs. "Yes" opens the settings, and nothing here can accept the new identity.
    case changedIdentity(ServerIdentity, trusted: [ServerIdentity], SavedConnection)
    /// Only informs: the user's own known_hosts has another key, and NSpace does not touch that file
    case hostKeyConflict(HostKeyConflict, SavedConnection)
    case trustFailed(String, SavedConnection)
    case clearText(SavedConnection)
    /// A share did not go. "Yes" disconnects it whatever is open. `app` has the file open, when that is known.
    case forceShare(name: String, app: String?, isSilent: Bool)
    case shareStays(String, name: String)
    /// An address was typed with a password in it
    case movePassword(SavedConnection)
}

enum ConnectionAnswer: Sendable {
    case no, yes
    case secret(Secret, isKept: Bool)
}

/// Puts one question at a time, and the same question once, however many panes wait for the answer. A caller that is cancelled
/// gets its no at once, and the dialog goes away with the last of them.
@MainActor
final class QuestionDesk {
    /// Returns `.no` soon after its task is cancelled
    typealias Present = @MainActor (ConnectionQuestion) async -> ConnectionAnswer

    private final class Pending {
        var waiting: [UUID: CheckedContinuation<ConnectionAnswer, Never>] = [:]
        var task: Task<Void, Never>?
    }

    /// Several panes of one connection ask one after the other. A no to the first is a no to those right behind it.
    private static let quietAfterNo: Duration = .seconds(2)

    private let present: Present
    private let now: () -> ContinuousClock.Instant
    private var pending: [ConnectionQuestion: Pending] = [:]
    private var last: Task<Void, Never>?
    private var refused: [ConnectionQuestion: ContinuousClock.Instant] = [:]

    init(present: @escaping Present = ConnectionDialog.present, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
        self.present = present
    }

    func ask(_ question: ConnectionQuestion) async -> ConnectionAnswer {
        refused = refused.filter { now() - $0.value < Self.quietAfterNo }
        guard refused[question] == nil else { return .no }
        let key = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                if let open = pending[question] {
                    open.waiting[key] = answer
                } else {
                    let fresh = Pending()
                    fresh.waiting[key] = answer
                    pending[question] = fresh
                    start(question, fresh)
                }
            }
        } onCancel: {
            Task { @MainActor in self.leave(question, key) }
        }
    }

    private func start(_ question: ConnectionQuestion, _ entry: Pending) {
        let task = Task { [last, present] in
            await last?.value
            let answer = Task.isCancelled ? .no : await present(question)
            // Whoever was cancelled left already, and a question asked anew has its own entry
            guard pending[question] === entry else { return }
            pending[question] = nil
            if case .no = answer { refused[question] = now() }
            entry.waiting.values.forEach { $0.resume(returning: answer) }
        }
        entry.task = task
        last = task
    }

    private func leave(_ question: ConnectionQuestion, _ key: UUID) {
        guard let entry = pending[question], let answer = entry.waiting.removeValue(forKey: key) else { return }
        answer.resume(returning: .no)
        guard entry.waiting.isEmpty else { return }
        pending[question] = nil
        entry.task?.cancel()
    }
}

/// One question as a sheet, or as a window of its own when no window is open. Escape always means no. Return does too where
/// a yes would lower the user's protection.
@MainActor
final class ConnectionDialog: NSObject, NSTextFieldDelegate {
    /// What a question looks like
    struct Content {
        var title: String
        var message: String
        /// In red, above the message
        var warning: String?
        /// Label and value. The values can be selected and copied.
        var facts: [(label: String, value: String)] = []
        /// Label of the field for a secret
        var secretLabel: String?
        /// nil = it cannot be saved
        var keepsSecret: Bool?
        var no: String
        /// nil = there is only one way out
        var yes: String?
        var returnMeansYes = false
    }

    private final class Panel: NSPanel {
        var onEscape: (() -> Void)?
        override func cancelOperation(_ sender: Any?) { onEscape?() }
    }

    let content: Content
    private let panel: Panel
    private let field = NSSecureTextField()
    private(set) lazy var keep = ToolUI.check(L10n.t("connections.ask.keep"), target: nil, action: nil)
    private(set) lazy var noButton = ToolUI.button(content.no, target: self, action: #selector(noTapped))
    private(set) lazy var yesButton = ToolUI.button(content.yes ?? "", target: self, action: #selector(yesTapped))
    private var answer: CheckedContinuation<ConnectionAnswer, Never>?
    private var isOver = false

    static func present(_ question: ConnectionQuestion) async -> ConnectionAnswer {
        await ConnectionDialog(Self.content(of: question)).run(in: hostWindow)
    }

    /// The window in use, with whatever sheet it already shows
    private static var hostWindow: NSWindow? {
        let candidates = [NSApp.keyWindow, NSApp.mainWindow] + NSApp.orderedWindows
        var window = candidates.compactMap { $0?.sheetParent ?? $0 }.first {
            $0.isVisible && !$0.isMiniaturized && ($0.windowController is MainWindowController || $0.windowController is ConnectionManagerWindowController)
        }
        while let sheet = window?.attachedSheet { window = sheet }
        return window
    }

    init(_ content: Content) {
        self.content = content
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        panel.title = content.title
        panel.isReleasedWhenClosed = false
        panel.preventsApplicationTerminationWhenModal = false
        panel.onEscape = { [weak self] in self?.finish(.no) }

        var views: [NSView] = [ToolUI.title(content.title)]
        (views[0] as? NSTextField)?.lineBreakMode = .byTruncatingMiddle
        views[0].setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let warning = content.warning { views.append(text(warning, color: Theme.troubleInk)) }
        views.append(text(content.message, color: .labelColor))
        if !content.facts.isEmpty { views.append(grid(content.facts)) }
        if let label = content.secretLabel {
            field.placeholderString = label
            field.setAccessibilityLabel(label)
            field.delegate = self
            views.append(field)
            if let keepsSecret = content.keepsSecret {
                keep.state = keepsSecret ? .on : .off
                views.append(keep)
            }
            yesButton.isEnabled = false
        }
        // Return is for the answer that cannot hurt
        (content.returnMeansYes ? yesButton : noButton).keyEquivalent = "\r"
        if content.returnMeansYes { noButton.keyEquivalent = "\u{1b}" }
        views.append(ToolUI.buttonRow([noButton] + (content.yes == nil ? [] : [yesButton])))
        ToolUI.fill(panel, with: views)
        panel.contentView?.widthAnchor.constraint(equalToConstant: 440).isActive = true
        panel.layoutIfNeeded()
        if let size = panel.contentView?.fittingSize { panel.setContentSize(NSSize(width: 440, height: size.height)) }
        panel.initialFirstResponder = content.secretLabel == nil ? (content.returnMeansYes ? yesButton : noButton) : field
        panel.recalculateKeyViewLoop()
    }

    private func text(_ string: String, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: string)
        label.font = .systemFont(ofSize: 12)
        label.textColor = color
        label.isSelectable = false
        label.preferredMaxLayoutWidth = 400
        return label
    }

    private func grid(_ facts: [(label: String, value: String)]) -> NSGridView {
        let rows: [[NSView]] = facts.map { fact in
            let value = NSTextField(wrappingLabelWithString: fact.value)
            value.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            value.lineBreakMode = .byCharWrapping
            value.preferredMaxLayoutWidth = 272
            value.setAccessibilityLabel(fact.label)
            return [ToolUI.label(fact.label), value]
        }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 4
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 120
        grid.column(at: 1).width = 272
        return grid
    }

    // MARK: Showing it

    /// `isShown` is false in tests, which press the buttons without a screen
    func run(in host: NSWindow?, isShown: Bool = true) async -> ConnectionAnswer {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !isOver, !Task.isCancelled else { return continuation.resume(returning: .no) }
                answer = continuation
                guard isShown else { return }
                if let host {
                    host.beginSheet(panel) { _ in }
                } else {
                    panel.center()
                    panel.makeKeyAndOrderFront(nil)
                }
                // The title is read by itself when the panel opens
                NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
                    .announcement: [content.warning, content.message].compactMap { $0 }.joined(separator: " "),
                    .priority: NSAccessibilityPriorityLevel.high.rawValue])
            }
        } onCancel: {
            Task { @MainActor in self.finish(.no) }
        }
    }

    func controlTextDidChange(_ notification: Notification) { yesButton.isEnabled = !field.stringValue.isEmpty }

    @objc private func noTapped() { finish(.no) }

    @objc private func yesTapped() {
        guard content.secretLabel != nil else { return finish(.yes) }
        guard !field.stringValue.isEmpty else { return }
        finish(.secret(Secret(field.stringValue), isKept: content.keepsSecret != nil && keep.state == .on))
    }

    private func finish(_ result: ConnectionAnswer) {
        guard !isOver else { return }
        isOver = true
        field.stringValue = ""      // Nothing typed outlives the dialog
        if let host = panel.sheetParent { host.endSheet(panel) }
        panel.orderOut(nil)
        answer?.resume(returning: result)
        answer = nil
    }

    /// For tests: what the user would see and type
    var testView: NSView? { panel.contentView }
    func testType(_ text: String) {
        field.stringValue = text
        controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
    func testPressEscape() { panel.cancelOperation(nil) }
    var testSecretText: String { field.stringValue }

    // MARK: Texts

    static func content(of question: ConnectionQuestion) -> Content {
        switch question {
        case .secret(let kind, let connection, let rejected, let isSaved, let prompt):
            let label = L10n.t(ConnectionText.secretKey(kind, for: connection.kind))
            return Content(title: L10n.f("connections.ask.secret.title", label, connection.name),
                           message: L10n.f("connections.ask.secret.message", ConnectionText.kind(connection.kind), ConnectionText.address(connection)),
                           warning: rejected ? L10n.t(isSaved ? "connections.ask.secret.savedRejected" : "connections.ask.secret.rejected") : nil,
                           facts: prompt.map { [(L10n.t("connections.ask.prompt"), $0.text)] } ?? [],
                           secretLabel: label, keepsSecret: CredentialKind.savable.contains(kind) ? isSaved : nil,
                           no: L10n.t("common.cancel"), yes: L10n.t("connections.connect"), returnMeansYes: true)
        case .newIdentity(let identity, let connection):
            let kind = identity.kind.rawValue
            // Only an address says that by itself. Where a name leads is not known here.
            let isElsewhere = identity.kind == .tlsCertificate && !LocalNetwork.isLocalAddress(identity.host)
            return Content(title: L10n.f("connections.ask.identity.title", connection.name),
                           message: L10n.t("connections.ask.identity.\(kind)"),
                           warning: isElsewhere ? L10n.t("connections.ask.identity.elsewhere") : nil,
                           facts: facts(identity) + [(L10n.t("connections.ask.fingerprint"), identity.fingerprint)],
                           no: L10n.t("connections.ask.identity.no"), yes: L10n.t("connections.ask.identity.yes"))
        case .changedIdentity(let identity, let trusted, let connection):
            return Content(title: L10n.f("connections.ask.changed.title", connection.name),
                           message: L10n.t("connections.ask.changed.message"),
                           warning: L10n.t("connections.ask.changed.warning"),
                           facts: facts(identity) + trusted.map { (L10n.t("connections.ask.fingerprint.trusted"), trustedText($0, now: identity)) }
                               + [(L10n.t("connections.ask.fingerprint.now"), identity.fingerprint)],
                           no: L10n.t("common.close"), yes: L10n.t("connections.ask.changed.settings"))
        case .hostKeyConflict(let conflict, let connection):
            let records = conflict.records.map { record in
                (L10n.t("connections.ask.conflict.record"),
                 UntrustedText.display([record.type, record.line.map { "\(record.file):\($0)" } ?? record.file].compactMap { $0 }.joined(separator: ", ")))
            }
            return Content(title: L10n.f("connections.ask.changed.title", connection.name),
                           message: L10n.t("connections.ask.conflict.message"),
                           warning: L10n.t("connections.ask.changed.warning"),
                           facts: facts(conflict.identity) + [(L10n.t("connections.ask.fingerprint.now"), conflict.identity.fingerprint)]
                               + records + [(L10n.t("connections.ask.conflict.host"), UntrustedText.display(String(conflict.recordedHost.prefix(300))))],
                           no: L10n.t("common.close"), yes: nil)
        case .trustFailed(let reason, let connection):
            return Content(title: L10n.f("connections.ask.trustFailed.title", connection.name),
                           message: reason, no: L10n.t("common.close"), yes: nil)
        case .clearText(let connection):
            return Content(title: L10n.f("connections.ask.clearText.title", connection.name),
                           message: L10n.t("connections.ask.clearText.why"),
                           warning: L10n.t("connections.ask.clearText.message"),
                           facts: [(L10n.t("connections.field.host"), ConnectionText.address(connection))],
                           no: L10n.t("common.cancel"), yes: L10n.t("connections.ask.clearText.yes"))
        case .forceShare(let name, let app, let isSilent):
            let why = isSilent ? L10n.t("shares.force.silent")
                : app.map { L10n.f("shares.force.app", UntrustedText.display($0)) } ?? L10n.t("shares.force.busy")
            return Content(title: L10n.f("shares.force.title", UntrustedText.display(name)), message: why, warning: L10n.t("shares.force.warning"),
                           no: L10n.t("common.cancel"), yes: L10n.t("shares.force.yes"))
        case .shareStays(let reason, let name):
            return Content(title: L10n.f("shares.stays.title", UntrustedText.display(name)), message: reason, no: L10n.t("common.close"), yes: nil)
        case .movePassword(let connection):
            return Content(title: L10n.t("connections.ask.movePassword.title"),
                           message: L10n.f("connections.ask.movePassword.message", connection.name),
                           no: L10n.t("common.cancel"), yes: L10n.t("connections.ask.movePassword.yes"), returnMeansYes: true)
        }
    }

    /// With the key type when that is what changed
    private static func trustedText(_ trusted: ServerIdentity, now: ServerIdentity) -> String {
        guard trusted.label != now.label else { return trusted.fingerprint }
        return UntrustedText.display(String(trusted.label.prefix(200))) + "\n" + trusted.fingerprint
    }

    /// The label comes from the server
    private static func facts(_ identity: ServerIdentity) -> [(label: String, value: String)] {
        let host = identity.host.contains(":") ? "[\(identity.host)]" : identity.host
        return [(L10n.t("connections.field.host"), UntrustedText.display("\(host):\(identity.port)")),
                (L10n.t("connections.ask.label.\(identity.kind.rawValue)"), UntrustedText.display(String(identity.label.prefix(200))))]
    }
}
