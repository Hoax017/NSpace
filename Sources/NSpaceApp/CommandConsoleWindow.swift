import AppKit
import Connections
import NSpaceContracts
import RemoteCommands

/// The window of one console: the command, what it writes, and how it ended (P6).
/// Everything that comes from the server is plain text here: no link, no color and no escape sequence of it does anything.
@MainActor
final class CommandConsoleController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    /// Every console with a window
    private(set) static var open: [CommandConsoleController] = []

    let console: CommandConsole
    let field = CommandField()
    let outputView: NSTextView = {
        // The older layout works on long text that is cut at its beginning without measuring all of it again
        let view = NSTextView(usingTextLayoutManager: false)
        view.layoutManager?.allowsNonContiguousLayout = true
        return view
    }()
    private(set) lazy var runButton = ToolUI.button(L10n.t("command.run"), target: self, action: #selector(runClicked(_:)))
    private(set) lazy var stopButton = ToolUI.button(L10n.t("command.stop"), target: self, action: #selector(stopClicked(_:)))
    private lazy var recentButton = NSButton(image: .officialSymbol("clock.arrow.circlepath", accessibility: L10n.t("command.recent")) ?? NSImage(), target: self, action: #selector(showRecent(_:)))
    private lazy var itemsCheck = ToolUI.check("", target: self, action: #selector(itemsToggled(_:)))
    private lazy var copyButton = ToolUI.button(L10n.t("command.copyOutput"), target: self, action: #selector(copyOutput(_:)))
    private lazy var clearButton = ToolUI.button(L10n.t("command.clear"), target: self, action: #selector(clearOutput(_:)))
    /// What would run, or why it cannot
    let hint = NSTextField(wrappingLabelWithString: " ")
    let status = NSTextField(wrappingLabelWithString: " ")

    /// Text that was cleared here and that the output still counts as shown
    private var cleared = 0
    private var isCut = false
    private var isWaitingToShow = false
    /// A long text takes a while to show. Then it is shown less often, and clicks are not kept waiting.
    private var pause: Duration = .milliseconds(100)

    init(_ console: CommandConsole) {
        self.console = console
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 460), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        // The system would write the command to disk to bring the window back
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 480, height: 320)
        window.title = L10n.f("command.title", console.connection.name)
        super.init(window: window)
        window.delegate = self
        buildUI(window)
        console.onChange = { [weak self] in self?.stateChanged() }
        console.onStart = { [weak self] in self?.emptyOutput(cleared: 0) }
        console.onOutput = { [weak self] in self?.outputCame() }
        update()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("UI is built in code; no xib") }

    static func show(_ console: CommandConsole, over host: NSWindow?) {
        let controller = CommandConsoleController(console)
        open.append(controller)
        guard let window = controller.window else { return }
        if let host { window.setFrameTopLeftPoint(NSPoint(x: host.frame.minX + 40, y: host.frame.maxY - 80)) } else { window.center() }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(controller.field)
    }

    private func buildUI(_ window: NSWindow) {
        let place = ToolUI.label(CommandText.place(console))
        place.isSelectable = true
        place.toolTip = place.stringValue

        field.placeholderString = L10n.t("command.placeholder")
        field.setAccessibilityLabel(L10n.t("command.placeholder"))
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.delegate = self
        field.usesSingleLineMode = true
        field.setContentHuggingPriority(.init(1), for: .horizontal)
        stopButton.keyEquivalent = "."
        stopButton.keyEquivalentModifierMask = .command
        recentButton.isBordered = false
        recentButton.toolTip = L10n.t("command.recent")
        recentButton.contentTintColor = .secondaryLabelColor
        let line = NSStackView(views: [field, recentButton, runButton, stopButton])
        line.spacing = 8

        itemsCheck.title = CommandText.items(console.items)
        itemsCheck.lineBreakMode = .byTruncatingTail
        itemsCheck.toolTip = L10n.t("command.items.help")
        itemsCheck.setAccessibilityHelp(L10n.t("command.items.help"))
        itemsCheck.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        itemsCheck.state = console.passesItems ? .on : .off
        itemsCheck.isHidden = console.items.isEmpty
        for label in [hint, status] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.isSelectable = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        hint.maximumNumberOfLines = 2
        status.maximumNumberOfLines = 4

        outputView.isEditable = false
        outputView.isSelectable = true
        outputView.isRichText = false
        outputView.importsGraphics = false
        outputView.isAutomaticLinkDetectionEnabled = false
        outputView.isAutomaticDataDetectionEnabled = false
        outputView.usesFindBar = true
        outputView.backgroundColor = .textBackgroundColor
        outputView.isVerticallyResizable = true
        outputView.autoresizingMask = [.width]
        outputView.textContainerInset = NSSize(width: 4, height: 4)
        outputView.setAccessibilityLabel(L10n.t("command.output"))
        let scroll = NSScrollView()
        scroll.documentView = outputView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.setContentHuggingPriority(.init(1), for: .vertical)

        let buttons = ToolUI.buttonRow(leading: nil, [clearButton, copyButton])
        let stack = NSStackView(views: [place, line, itemsCheck, hint, scroll, status, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
        window.contentView = stack
        window.initialFirstResponder = field
    }

    // MARK: The command

    func controlTextDidChange(_ notification: Notification) {
        console.text = field.stringValue
        update()
    }

    @objc private func itemsToggled(_ sender: NSButton) {
        console.passesItems = sender.state == .on
        update()
    }

    @objc func runClicked(_ sender: Any?) {
        console.text = field.stringValue
        console.run()
    }

    /// Return starts a new command. The same one again takes a click on the button, since it may do its work twice.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        console.text = field.stringValue
        if console.isRepeat || !runButton.isEnabled { NSSound.beep() } else { console.run() }
        return true
    }

    @objc func stopClicked(_ sender: Any?) { console.stop() }

    /// The entries only fill in the field
    func recentMenu() -> NSMenu {
        let menu = NSMenu()
        for text in console.recent {
            let entry = menu.addItem(withTitle: text.count > 80 ? text.prefix(80) + "…" : text, action: #selector(fillIn(_:)), keyEquivalent: "")
            entry.representedObject = text
            entry.target = self
        }
        if menu.items.isEmpty {
            menu.addItem(withTitle: L10n.t("command.recent.empty"), action: nil, keyEquivalent: "").isEnabled = false
        } else {
            menu.addItem(.separator())
            menu.addItem(withTitle: L10n.t("command.recent.forget"), action: #selector(forgetRecent(_:)), keyEquivalent: "").target = self
        }
        return menu
    }

    @objc private func showRecent(_ sender: NSButton) {
        recentMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func fillIn(_ sender: NSMenuItem) {
        field.stringValue = sender.representedObject as? String ?? ""
        console.text = field.stringValue
        update()
        window?.makeFirstResponder(field)
    }

    @objc private func forgetRecent(_ sender: Any?) { console.forgetRecent() }

    // MARK: Showing

    private func stateChanged() {
        update()
        if !console.state.isActive {
            showOutput()
            update()        // The last words may tell why
            if let window {
                // The field was off meanwhile, and lost the keyboard
                if window.firstResponder === window { window.makeFirstResponder(field) }
                NSAccessibility.post(element: window, notification: .announcementRequested,
                                     userInfo: [.announcement: status.stringValue, .priority: NSAccessibilityPriorityLevel.high.rawValue])
            }
        }
    }

    private func update() {
        let isActive = console.state.isActive
        var text = " ", isProblem = false, canRun = false
        do throws(RemoteCommand.Problem) {
            let command = try console.command()
            canRun = true
            if !command.items.isEmpty { text = L10n.f("command.preview", command.preview) }
        } catch {
            if error != .empty { (text, isProblem) = (CommandText.problem(error), true) }
        }
        hint.stringValue = text
        hint.textColor = isProblem ? Theme.troubleInk : .secondaryLabelColor
        runButton.title = L10n.t(console.isRepeat ? "command.runAgain" : "command.run")
        runButton.isEnabled = canRun && !isActive
        stopButton.isEnabled = isActive
        field.isEnabled = !isActive
        itemsCheck.isEnabled = !isActive
        recentButton.isEnabled = !isActive

        var state = CommandText.status(console)
        if isCut { state.text += "\n" + L10n.t("command.output.cut") }
        status.stringValue = state.text
        status.textColor = state.isTrouble ? Theme.troubleInk : .secondaryLabelColor
        let hasOutput = outputView.textStorage?.length ?? 0 > 0
        copyButton.isEnabled = hasOutput
        clearButton.isEnabled = hasOutput
    }

    private func outputCame() {
        guard !isWaitingToShow else { return }
        isWaitingToShow = true
        Task { [weak self, pause] in
            try? await Task.sleep(for: pause)
            guard let self else { return }
            isWaitingToShow = false
            showOutput()
        }
    }

    func showOutput() {
        let news = console.takeOutput()
        guard !news.isEmpty, let storage = outputView.textStorage else { return }
        let start = ContinuousClock.now
        let scroll = outputView.enclosingScrollView
        let isAtEnd = scroll.map { $0.contentView.bounds.maxY >= outputView.frame.maxY - 20 } ?? true
        let wasEmpty = storage.length == 0
        storage.beginEditing()
        // What was cleared here is dropped there first
        let known = min(cleared, news.dropped)
        cleared -= known
        storage.deleteCharacters(in: NSRange(location: 0, length: min(news.dropped - known, storage.length)))
        for piece in news.added { storage.append(NSAttributedString(string: piece.text, attributes: Self.attributes(piece.stream))) }
        storage.endEditing()
        if isAtEnd { outputView.scrollToEndOfDocument(nil) }
        // At most a fifth of the time goes into showing
        pause = max(.milliseconds(100), (ContinuousClock.now - start) * 4)
        if wasEmpty || news.isCut != isCut {
            isCut = news.isCut
            update()
        }
    }

    /// Error output is lighter, not red: many programs write their progress there
    private static func attributes(_ stream: CommandOutput.Stream) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: stream == .output ? NSColor.labelColor : NSColor.secondaryLabelColor]
    }

    private func emptyOutput(cleared: Int) {
        self.cleared = cleared
        isCut = false
        outputView.textStorage?.setAttributedString(NSAttributedString())
        update()
    }

    @objc func clearOutput(_ sender: Any?) { emptyOutput(cleared: cleared + (outputView.textStorage?.length ?? 0)) }

    @objc func copyOutput(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(outputView.string, forType: .string)
    }

    // MARK: Closing and quitting. Cancel is the first button, so neither Return nor Escape stops anything.

    static func stopAlert(_ running: [CommandConsole], isQuitting: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = running.count == 1 ? L10n.f("command.ask.titleOne", running[0].connection.name) : L10n.f("command.ask.title", running.count)
        alert.informativeText = L10n.t("command.ask.message")
        alert.addButton(withTitle: L10n.t("common.cancel"))
        alert.addButton(withTitle: L10n.t(isQuitting ? "command.ask.quit" : "command.ask.close")).hasDestructiveAction = true
        return alert
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard console.state.isActive else { return true }
        guard sender.attachedSheet == nil else { return false }
        Self.stopAlert([console], isQuitting: false).beginSheetModal(for: sender) { [weak self] answer in
            guard answer == .alertSecondButtonReturn else { return }
            self?.console.stop()
            self?.close()
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        console.stop()
        Self.open.removeAll { $0 === self }
    }

    static var running: [CommandConsole] { open.map(\.console).filter(\.state.isActive) }

    /// Whether the app may quit as far as running commands go. A command that ends while the question is open no longer matters.
    static func mayQuit(_ running: [CommandConsole], ask: ([CommandConsole]) async -> Bool) async -> Bool {
        guard !running.isEmpty else { return true }
        return await ask(running)
    }

    static func askAtQuit(_ running: [CommandConsole]) async -> Bool {
        // From the run loop, as in RemoteEditsPanelController.askAtQuit
        await withCheckedContinuation { answer in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    NSApp.activate()
                    answer.resume(returning: stopAlert(running, isQuitting: true).runModal() == .alertSecondButtonReturn)
                }
            }
        }
    }

    /// An ssh that is left alone waits for its command, so quitting waits for each to end: two seconds at most
    static func stopAll(_ running: [CommandConsole]) async {
        await withTaskGroup(of: Void.self) { group in
            for console in running { group.addTask { await console.stopAndWait() } }
        }
    }
}

/// Takes what is typed as it is: no curly quotes, no dashes, no corrections, no predictions
final class CommandField: NSTextField {
    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        guard let editor = currentEditor() as? NSTextView else { return true }
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.inlinePredictionType = .no
        editor.writingToolsBehavior = .none
        return true
    }
}

// MARK: - Run Command…

extension MainWindowController {
    /// Why no command can run where the active pane is, or nil when one can. Only a connection over SSH has a shell.
    func commandRefusal() -> RemoteGate.Reason? {
        let folder = grid.activePane.contentLocation
        guard folder.remote != nil, coordinator.connections != nil else { return .unsupported }
        return ConnectionDirectory.connection(of: folder)?.kind == .sftp ? nil : .unsupported
    }

    /// Opens a console for the folder, with the selected items when there are any. It does not run anything.
    @objc func showRunCommand(_ sender: Any?) {
        if let reason = commandRefusal() { return RemoteGate.say(reason, in: window) }
        let pane = grid.activePane, folder = pane.contentLocation
        guard let center = coordinator.connections, let connection = ConnectionDirectory.connection(of: folder) else { return }
        // The entry of a folder's own menu leaves the selection alone
        let isForFolder = (sender as? NSMenuItem)?.tag == RunCommandMenu.folderTag
        let items = isForFolder ? [] : pane.toolSelection.map(\.location)
        CommandConsoleController.show(CommandConsole(folder: folder, items: items, connection: connection, center: center), over: window)
    }
}

@MainActor
enum RunCommandMenu {
    static let folderTag = 1

    /// For the context menus. Only on a server: on this Mac there is Terminal.
    static func add(to menu: NSMenu, folder: FileLocation, forItems: Bool) {
        guard folder.remote != nil else { return }
        let item = menu.addItem(withTitle: L10n.t("menu.runCommand"), action: #selector(MainWindowController.showRunCommand(_:)), keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        item.tag = forItems ? 0 : folderTag
        FileContextMenuBuilder.tagged(item, "runCommand")
    }

    static func validate(_ item: NSMenuItem, in controller: MainWindowController) -> Bool? {
        guard item.action == #selector(MainWindowController.showRunCommand(_:)) else { return nil }
        return !RemoteGate.disables(item, for: controller.commandRefusal())
    }
}
