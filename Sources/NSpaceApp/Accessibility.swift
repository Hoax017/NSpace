import AppKit

/// Says to VoiceOver what others see happen: a task that ended, a problem, a row reached while the keyboard stays elsewhere.
/// Silent when VoiceOver is off, so callers need not ask.
@MainActor
enum Announcer {
    /// The same words again within this time add nothing
    private static let quiet: Duration = .seconds(1)
    private static var last: (text: String, time: ContinuousClock.Instant)?
    /// Hears what is said, for tests
    static var observer: ((String) -> Void)?

    /// `urgent` interrupts what is being read, for a problem and for an answer to a key press. The rest waits its turn.
    static func say(_ text: String, from element: Any? = nil, urgent: Bool = false) {
        let now = ContinuousClock.now
        guard !text.isEmpty else { return }
        if let last, last.text == text, now - last.time < quiet { return }
        last = (text, now)
        observer?(text)
        guard let source = element ?? NSApp.mainWindow ?? NSApp else { return }
        let priority: NSAccessibilityPriorityLevel = urgent ? .high : .medium
        NSAccessibility.post(element: source, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: priority.rawValue])
    }

    private static var lastEmptyText: String?

    /// An empty folder is listed again at every change in it, and says so once
    static func sayEmpty(_ text: String?, in location: Any, from view: NSView) {
        let key = text.map { "\(location) \($0)" }
        defer { lastEmptyText = key }
        if let text, key != lastEmptyText, view.window?.firstResponder === view { say(text, from: view) }
    }

    /// Forgets the last words, so that a test starts from silence
    static func reset() { (last, lastEmptyText) = (nil, nil) }
}

/// What the user asked of the display in System Settings > Accessibility. System controls and materials follow it by themselves,
/// so this is only for what the app draws or moves on its own.
@MainActor
enum DisplayNeeds {
    struct Options: OptionSet {
        let rawValue: Int
        static let reduceMotion = Options(rawValue: 1)
        static let increaseContrast = Options(rawValue: 2)
        static let differentiateWithoutColor = Options(rawValue: 4)
    }

    /// Stands in for System Settings in tests
    static var override: Options?
    private static var observer: (any NSObjectProtocol)?

    private static var current: Options {
        if let override { return override }
        let workspace = NSWorkspace.shared
        var options: Options = []
        if workspace.accessibilityDisplayShouldReduceMotion { options.insert(.reduceMotion) }
        if workspace.accessibilityDisplayShouldIncreaseContrast { options.insert(.increaseContrast) }
        if workspace.accessibilityDisplayShouldDifferentiateWithoutColor { options.insert(.differentiateWithoutColor) }
        return options
    }

    static var reducesMotion: Bool { current.contains(.reduceMotion) }
    static var increasesContrast: Bool { current.contains(.increaseContrast) }
    /// A faint tint is not enough to tell two states apart: draw a line too
    static var needsOutlines: Bool { !current.isDisjoint(with: [.increaseContrast, .differentiateWithoutColor]) }

    /// Views that draw on their own refresh as after a change of theme
    static func follow() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Theme.broadcastChanged() }
        }
    }
}

extension NSImageView {
    /// A picture that repeats what the text next to it says. The cell is the element, not the view.
    func makeDecorative() {
        setAccessibilityElement(false)
        cell?.setAccessibilityElement(false)
    }
}

extension NSAlert {
    /// For a question whose yes destroys something: Cancel comes first and answers to Return.
    func addDestructiveChoice(_ action: String) {
        let cancel = addButton(withTitle: L10n.t("common.cancel"))
        cancel.keyEquivalent = "\r"
        let button = addButton(withTitle: action)
        button.hasDestructiveAction = true
        button.keyEquivalent = ""
    }

    /// What `addDestructiveChoice` answers with when the user went ahead
    static let destructiveChoice = NSApplication.ModalResponse.alertSecondButtonReturn
}
