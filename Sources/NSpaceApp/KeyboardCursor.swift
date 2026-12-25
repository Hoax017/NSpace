import AppKit
import KeyboardSelection
import QuickLookUI

/// Decides what a press of Space means, from the event being handled
@MainActor
enum SpaceKey {
    static var togglesSelection: Bool {
        let event = NSApp.currentEvent
        let preview = QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true
        return SpaceRole.role(settingOn: Preferences.spaceSelects,
                              isSpaceKeyPress: event?.type == .keyDown && event?.keyCode == 49,
                              hasModifiers: !(event?.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty ?? true),
                              previewShowing: preview) == .toggleSelection
    }
}

/// The outline around the item Space will toggle. The selection cannot show this: the item may well be unselected.
/// Takes no clicks, and draws only while keyboard selection is under way.
final class KeyboardCursorView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.cornerRadius = 2
        layer?.zPosition = 10
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("UI is built in code; no xib") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
        layer?.borderWidth = DisplayNeeds.increasesContrast ? 2 : 1
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// The cursor is no selection, so VoiceOver does not follow it by itself
    static func announce(_ name: String?, isSelected: Bool, from view: NSView) {
        guard let name else { return }
        Announcer.say(L10n.f(isSelected ? "cursor.selected" : "cursor.notSelected", name), from: view, urgent: true)
    }

    func show(around rect: NSRect?, in host: NSView) {
        guard let rect else {
            isHidden = true
            return
        }
        if superview !== host { host.addSubview(self) }
        frame = rect
        isHidden = false
        needsDisplay = true
    }
}

/// Keyboard selection in the table views of the list and column modes
extension FocusReportingTableView {
    /// Space: toggles the item at the cursor and moves on
    func toggleSelectionAtCursor() {
        let isItem = { [self] (row: Int) in !(isGroupRowProvider?(row) ?? false) }
        let last = selectedRow >= 0 ? selectedRow : nil
        guard let step = KeyboardSelection.step(cursor: keyboardCursorRow, lastSelected: last,
                                                count: numberOfRows, isItem: isItem) else { return }
        isTogglingFromKeyboard = true
        if isRowSelected(step.toggle) {
            deselectRow(step.toggle)
        } else {
            selectRowIndexes([step.toggle], byExtendingSelection: true)
        }
        isTogglingFromKeyboard = false
        announce(row: step.toggle)
        keyboardCursorRow = step.next
        scrollRowToVisible(step.next)
    }

    /// ↑/↓ while the cursor shows: moves it and leaves the selection as built. Returns false to let the key through.
    func moveKeyboardCursor(with event: NSEvent) -> Bool {
        guard let cursor = keyboardCursorRow, event.keyCode == 125 || event.keyCode == 126,
              event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty else { return false }
        keyboardCursorRow = KeyboardSelection.move(cursor: cursor, by: event.keyCode == 125 ? 1 : -1, count: numberOfRows) {
            !(isGroupRowProvider?($0) ?? false)
        }
        if let row = keyboardCursorRow {
            scrollRowToVisible(row)
            announce(row: row)
        }
        return true
    }

    private func announce(row: Int) {
        let cell = view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView
        KeyboardCursorView.announce(cell?.textField?.stringValue, isSelected: isRowSelected(row), from: self)
    }

    /// Any other change to the selection ends keyboard selection
    func noteSelectionChanged() {
        if !isTogglingFromKeyboard { keyboardCursorRow = nil }
    }

    func placeKeyboardCursor() {
        guard let row = keyboardCursorRow, row < numberOfRows else {
            keyboardCursorView.show(around: nil, in: self)
            return
        }
        keyboardCursorView.show(around: rect(ofRow: row).insetBy(dx: 1, dy: 0.5), in: self)
    }
}
