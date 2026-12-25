import AppKit

/// A view of the app that takes the keyboard though it is no system control
@MainActor protocol KeyboardStop: NSView {}

extension NSView {
    /// While a mouse button goes down. A view that says no then can be clicked without taking the keyboard.
    var isClick: Bool {
        guard let event = NSApp.currentEvent else { return false }
        return [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type)
    }
}

/// What Tab stops at in a part of the main window. The app finds it by itself: AppKit's own order leaves out all buttons
/// unless "Keyboard navigation" is on in System Settings, and knows nothing of panes.
@MainActor
enum KeyboardStops {
    /// From top to bottom, and from the leading edge in each row
    static func inside(_ root: NSView) -> [NSView] {
        var found: [NSView] = []
        collect(root, into: &found)
        let rightToLeft = root.userInterfaceLayoutDirection == .rightToLeft
        let placed = found.map { view -> (view: NSView, row: CGFloat, x: CGFloat) in
            let frame = view.convert(view.bounds, to: nil)
            return (view, frame.midY, rightToLeft ? -frame.maxX : frame.minX)
        }
        // Controls of one row are not always centred to the point, so a row takes in what is close to its highest one
        var rows: [(top: CGFloat, stops: [(view: NSView, row: CGFloat, x: CGFloat)])] = []
        for stop in placed.sorted(by: { $0.row > $1.row }) {
            if let last = rows.last, last.top - stop.row <= 8 {
                rows[rows.count - 1].stops.append(stop)
            } else {
                rows.append((stop.row, [stop]))
            }
        }
        return rows.flatMap { $0.stops.sorted { $0.x < $1.x }.map(\.view) }
    }

    private static func collect(_ view: NSView, into found: inout [NSView]) {
        guard !view.isHidden else { return }
        if isStop(view) {
            found.append(view)
            return
        }
        view.subviews.forEach { collect($0, into: &found) }
    }

    static func isStop(_ view: NSView) -> Bool {
        switch view {
        case is KeyboardStop: view.bounds.width > 0
        case let field as NSTextField: field.isEditable && field.isEnabled
        case let text as NSTextView: text.isEditable || text.isSelectable
        case let table as NSTableView: !table.refusesFirstResponder
        case is NSCollectionView: true
        case let control as NSControl: control.isEnabled && !control.refusesFirstResponder && control.acceptsFirstResponder
        default: false
        }
    }
}

/// The main window from the keyboard. Files keep Tab for the next pane, as ever. Next Area and Previous Area go to the other parts,
/// where Tab and Shift Tab go from control to control, on into the next part, and Escape goes back to the files.
extension MainWindowController {
    enum FocusArea: Int, CaseIterable {
        case sidebar, toolbar, path, files, status, panel

        var titleKey: String { "area.\(self)" }
    }

    private func roots(of area: FocusArea) -> [NSView] {
        switch area {
        case .sidebar: [sidebarWrap]
        case .toolbar: [deck]
        case .path: [grid.activePane.pathArea]
        case .files: [grid.activePane.contentArea]
        case .status: grid.activePane.statusArea
        case .panel: [detail.view]
        }
    }

    /// Where the keyboard is now. nil when nothing has it.
    var focusArea: FocusArea? {
        guard let view = focusedView else { return nil }
        return FocusArea.allCases.first { roots(of: $0).contains { view.isDescendant(of: $0) } }
    }

    /// The control, not the editor that a text field puts on top of itself
    private var focusedView: NSView? {
        guard let view = window?.firstResponder as? NSView else { return nil }
        guard let editor = view as? NSTextView, editor.isFieldEditor else { return view }
        return editor.delegate as? NSView ?? view
    }

    private func stops(in area: FocusArea) -> [NSView] {
        if area == .files { return [grid.activePane.focusTarget] }
        return roots(of: area).filter { $0.bounds.width > 1 && !$0.isHiddenOrHasHiddenAncestor }.flatMap(KeyboardStops.inside)
    }

    /// Where the keyboard lands in an area: the list of places in the sidebar, the first control elsewhere
    private func entry(to area: FocusArea) -> NSView? {
        let stops = stops(in: area)
        return area == .sidebar ? stops.first { $0 is NSOutlineView } ?? stops.first : stops.first
    }

    @objc func focusNextArea(_ sender: Any?) { moveArea(by: 1) }
    @objc func focusPreviousArea(_ sender: Any?) { moveArea(by: -1) }

    private func moveArea(by step: Int) {
        let areas = FocusArea.allCases
        let start = (focusArea ?? .files).rawValue
        for offset in 1...areas.count {
            let area = areas[(start + step * offset + areas.count * areas.count) % areas.count]
            guard let target = entry(to: area), window?.makeFirstResponder(target) == true else { continue }
            Announcer.say(L10n.t(area.titleKey), from: window, urgent: true)
            return
        }
    }

    /// Tab and Shift Tab outside the files. False when the key keeps its usual meaning: in the files, and in text being typed.
    func moveFocus(backward: Bool) -> Bool {
        guard let area = focusArea, let current = focusedView else { return false }
        if area == .files, !backward { return false }
        let order = FocusArea.allCases.flatMap { stops(in: $0) }
        guard let index = order.firstIndex(where: { current.isDescendant(of: $0) }) else { return false }
        let next = order[(index + (backward ? order.count - 1 : 1)) % order.count]
        guard window?.makeFirstResponder(next) == true else { return false }
        next.scrollToVisible(next.bounds)
        return true
    }

    /// AirDrop and Terminal act on the files and look for them from where the keyboard is, which is the button itself when it was
    /// reached with Tab. Only for the buttons of the toolbar: a menu command must not reach files the user is not in.
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        if let button = sender as? NSButton, button.isDescendant(of: deck) {
            var responder: NSResponder? = grid.activePane.focusTarget
            while let current = responder, current !== window {
                if current.responds(to: action) { return current }
                responder = current.nextResponder
            }
        }
        return super.supplementalTarget(forAction: action, sender: sender)
    }

    /// Escape on a control of the toolbar, the path, the sidebar or the side panel. Text being typed handles Escape itself.
    func returnFocusToFiles() -> Bool {
        guard let area = focusArea, area != .files, !(window?.firstResponder is NSTextView) else { return false }
        return window?.makeFirstResponder(grid.activePane.focusTarget) == true
    }
}
