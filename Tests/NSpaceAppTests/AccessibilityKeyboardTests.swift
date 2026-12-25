import AppKit
import NSpaceContracts
import Testing
@testable import NSpaceApp

/// The main window without a pointer. Full keyboard access is off here, as on most Macs, so what works here works for everyone.
@MainActor @Suite(.serialized) struct AccessibilityKeyboardTests {
    private func key(_ code: UInt16, _ characters: String = "", modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private func with(_ body: (AccessibilityBench) async throws -> Void) async throws {
        try await withAccessibilityBench { bench in
            bench.wc.window?.setContentSize(NSSize(width: 1100, height: 700))
            await bench.listed()
            bench.root.layoutSubtreeIfNeeded()
            bench.wc.window?.makeFirstResponder(bench.pane.focusTarget)
            try await body(bench)
        }
    }

    @Test func nextAreaGoesRoundTheWindowAndBack() async throws {
        try await with { bench in
            #expect(bench.wc.focusArea == .files)
            var seen: [MainWindowController.FocusArea] = []
            repeat {
                bench.wc.focusNextArea(nil)
                seen.append(try #require(bench.wc.focusArea))
            } while seen.last != .files && seen.count < 10
            #expect(Set(seen).isSuperset(of: [.sidebar, .toolbar, .path, .files]) && seen.count == Set(seen).count, "\(seen)")
            #expect(bench.wc.window?.firstResponder === bench.pane.focusTarget)
            var back: [MainWindowController.FocusArea] = []
            repeat {
                bench.wc.focusPreviousArea(nil)
                back.append(try #require(bench.wc.focusArea))
            } while back.last != .files && back.count < 10
            #expect(Array(back.dropLast().reversed()) == Array(seen.dropLast()))
        }
    }

    /// Whatever acts on a click in the toolbar, the path bar and the sidebar is on the way of Tab
    @Test func tabReachesEveryControlOutsideTheFiles() async throws {
        try await with { bench in
            let window = try #require(bench.wc.window)
            bench.wc.focusNextArea(nil)
            while bench.wc.focusArea != .sidebar { bench.wc.focusNextArea(nil) }
            var reached: [NSView] = []
            for _ in 0..<200 {
                guard let view = window.firstResponder as? NSView, !reached.contains(view) else { break }
                reached.append(view)
                guard bench.wc.focusArea != .files else { break }
                #expect(bench.wc.moveFocus(backward: false))
            }
            #expect(bench.wc.focusArea == .files, "Tab ends at the files")
            for root in [bench.wc.deck as NSView, bench.pane.pathArea] {
                for control in AccessibilityAudit.all(NSControl.self, in: root)
                where control.isEnabled && !control.isHiddenOrHasHiddenAncestor && control.action != nil && !(control is NSTextField) {
                    #expect(reached.contains(control), "\(type(of: control)) \(AccessibilityAudit.name(of: control))")
                }
            }
            // And back the same way
            #expect(bench.wc.moveFocus(backward: true))
            #expect(window.firstResponder === reached.dropLast().last)
        }
    }

    @Test func escapeGoesBackToTheFiles() async throws {
        try await with { bench in
            #expect(!bench.wc.returnFocusToFiles(), "in the files Escape keeps its meaning")
            bench.wc.focusNextArea(nil)
            #expect(bench.wc.focusArea != .files)
            #expect(bench.wc.returnFocusToFiles())
            #expect(bench.wc.window?.firstResponder === bench.pane.focusTarget)
        }
    }

    @Test func tabKeepsItsMeaningInTheFilesAndInText() async throws {
        try await with { bench in
            #expect(!bench.wc.moveFocus(backward: false), "Tab goes to the next pane")
            #expect(bench.wc.moveFocus(backward: true))
            #expect(bench.wc.focusArea != .files)
        }
    }

    /// The buttons that work on the files find them from the button too
    @Test func toolbarButtonsFindTheFilesWhenTheyHaveTheKeyboard() async throws {
        try await with { bench in
            let window = try #require(bench.wc.window)
            var checked = 0
            for button in AccessibilityAudit.all(NSButton.self, in: bench.wc.deck) {
                guard let action = button.action, button.target == nil, button.isEnabled else { continue }
                window.makeFirstResponder(button)
                #expect(bench.wc.supplementalTarget(forAction: action, sender: button) != nil, "\(action)")
                checked += 1
            }
            #expect(checked > 0)
            // A menu command does not reach files the user is not in
            #expect(bench.wc.supplementalTarget(forAction: #selector(FileListViewController.copyItems(_:)), sender: NSMenuItem()) == nil)
        }
    }

    @Test func tabsAreSelectedWithTheArrowKeys() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 40), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let bar = TabBarView(frame: NSRect(x: 0, y: 0, width: 600, height: 40))
        window.contentView?.addSubview(bar)
        bar.update(titles: ["one", "two", "three"], active: 0)
        var selected: [Int] = [], closed: [Int] = []
        bar.onSelect = { selected.append($0) }
        bar.onClose = { closed.append($0) }
        window.makeFirstResponder(bar.testItem(0))
        bar.testItem(0).keyDown(with: try key(124))
        #expect(selected == [1] && window.firstResponder === bar.testItem(1))
        bar.testItem(1).keyDown(with: try key(123))
        #expect(selected == [1, 0])
        bar.testItem(0).keyDown(with: try key(123))
        #expect(selected == [1, 0], "the first tab has nothing before it")
        bar.testItem(2).keyDown(with: try key(51))
        #expect(closed == [2])
        #expect(bar.testItem(0).accessibilityRole() == .radioButton)
        #expect((bar.testItem(0).accessibilityValue() as? NSNumber)?.boolValue == true)
        #expect((bar.testItem(1).accessibilityValue() as? NSNumber)?.boolValue == false)
    }

    @Test func theSidePanelIsResizedWithTheArrowKeys() throws {
        let handle = PanelResizeHandle(frame: NSRect(x: 0, y: 0, width: 4, height: 100))
        var moved: CGFloat = 0, saved = 0
        handle.onDrag = { moved += $0 }
        handle.onDragEnd = { saved += 1 }
        handle.width = { 260 }
        handle.keyDown(with: try key(123))
        #expect(moved < 0 && saved == 1)
        handle.keyDown(with: try key(124))
        #expect(moved == 0 && saved == 2)
        #expect(handle.accessibilityValue() as? Int == 260)
        #expect(handle.acceptsFirstResponder)
    }

    /// The menu at the shelf holds what its bar shows under a pointer only
    @Test func everyActionOfTheShelfIsInItsMenu() async throws {
        try await with { bench in
            let shelf = try #require(AccessibilityAudit.all(StashShelfView.self, in: bench.root).first)
            shelf.attach(bench.wc.stashShelf)
            let titles = try #require(shelf.manageMenu()).items.map(\.title)
            for title in ["stash.copyHere", "stash.moveHere", "stash.airdrop", "stash.clear"] { #expect(titles.contains(L10n.t(title))) }
        }
    }

    @Test func theAreaCommandsHaveShortcutsOfTheirOwn() {
        let next = KeyBindings.registry.first { $0.id == "nextArea" }, previous = KeyBindings.registry.first { $0.id == "previousArea" }
        #expect(next != nil && previous != nil)
        for entry in [next, previous].compactMap({ $0 }) {
            #expect(KeyBindings.registry.filter { $0.defaultKey == entry.defaultKey && $0.defaultMods == entry.defaultMods }.count == 1)
        }
    }

    // MARK: Questions

    @Test func returnNeverDestroys() {
        let alert = NSAlert()
        alert.addDestructiveChoice("Delete")
        #expect(alert.buttons.map(\.title) == [L10n.t("common.cancel"), "Delete"])
        #expect(alert.buttons.map(\.keyEquivalent) == ["\r", ""])
        #expect(alert.buttons[1].hasDestructiveAction)
        #expect(NSAlert.destructiveChoice == .alertSecondButtonReturn)
    }

    @Test func theConflictPanelKeepsBothOnReturnAndCancelsOnEscape() throws {
        let conflict = FileConflict(source: URL(fileURLWithPath: "/a/x"), existing: URL(fileURLWithPath: "/b/x"), bothDirectories: false)
        let panel = try #require(ConflictSheet.uiTestPanel([conflict], host: NSWindow()))
        let keys = Dictionary(uniqueKeysWithValues: AccessibilityAudit.all(NSButton.self, in: try #require(panel.contentView)).map { ($0.title, $0.keyEquivalent) })
        #expect(keys[L10n.t("conflict.keepBoth")] == "\r")
        #expect(keys[L10n.t("conflict.cancel")] == "\u{1b}")
        #expect(keys[L10n.t("conflict.replace")] == "")
    }
}
