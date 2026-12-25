import AppKit
@testable import NSpaceApp

/// Walks a real view tree and reports what VoiceOver could not name. Hidden views count too: they show sooner or later.
/// A new window is held to the same rules by one line: `#expect(AccessibilityAudit.problems(in: window).isEmpty)`.
@MainActor
enum AccessibilityAudit {
    /// Views of the app that act on a click without being an element themselves. The reason says what else does the same.
    private static let clickOnly: [String: String] = [
        "TopDeckView": "drags the window, as a title bar does",
        "BreadcrumbBar": "a click on its empty part is Edit Path (⌘L)",
    ]

    static func problems(in window: NSWindow?) -> [String] {
        guard let content = window?.contentView else { return ["no window"] }
        return problems(in: content) + (window?.title.isEmpty == true && window?.styleMask.contains(.closable) == true ? ["window without a title"] : [])
    }

    static func problems(in root: NSView) -> [String] {
        var found: [String] = []
        walk(root) { view in
            if let problem = problem(of: view) { found.append("\(path(of: view, below: root)): \(problem)") }
        }
        return found
    }

    /// Every view below `root`, with the pages of a tab view that are not on show
    static func walk(_ root: NSView, _ visit: (NSView) -> Void) {
        visit(root)
        var below = root.subviews
        if let tabs = root as? NSTabView {
            below += tabs.tabViewItems.compactMap(\.view).filter { page in !below.contains { page.isDescendant(of: $0) } }
        }
        // The parts of a control are AppKit's own
        if isSystemControl(root) { below = below.filter(isOurs) }
        below.forEach { walk($0, visit) }
    }

    static func all<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        var found: [T] = []
        walk(root) { if let view = $0 as? T { found.append(view) } }
        return found
    }

    /// What VoiceOver says for the view: the label, or the text on it
    static func name(of view: NSView) -> String {
        // AppKit titles every new button "Button", also when only its picture shows
        let isPicture = (view as? NSButton)?.imagePosition == .imageOnly && !(view is NSPopUpButton)
        let own = [view.accessibilityLabel(), isPicture ? nil : view.accessibilityTitle()].map { $0 == "Button" && isPicture ? nil : $0 }
        let shown: String? = switch view {
        case let popup as NSPopUpButton: popup.pullsDown ? popup.itemTitle(at: 0) : nil
        case let button as NSButton: button.title.isEmpty || isPicture ? button.image?.accessibilityDescription : button.title
        default: nil
        }
        return (own + [shown]).compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
    }

    private static func problem(of view: NSView) -> String? {
        switch view {
        case is NSScroller:
            return nil
        case let popup as NSPopUpButton where !popup.pullsDown:
            // Its title is the value. Without a name one hears "Name, pop-up button" and not what it sets.
            let label = popup.accessibilityLabel() ?? ""
            return label.isEmpty || label == popup.titleOfSelectedItem ? "pop-up button without a name" : nil
        case let button as NSButton where button.identifier == NSOutlineView.disclosureButtonIdentifier:
            return nil      // The triangle of an outline, which AppKit names
        case let button as NSButton:
            return name(of: button).isEmpty ? "button without a name" : nil
        case is NSSegmentedControl where view.superview is NSTabView:
            return nil      // The tabs themselves, which AppKit names
        case let control as NSSegmentedControl:
            let nameless = (0..<control.segmentCount).filter { index in
                let text = control.label(forSegment: index) ?? ""
                return text.isEmpty && (control.image(forSegment: index)?.accessibilityDescription ?? "").isEmpty
            }
            if !nameless.isEmpty { return "segments \(nameless) without a name" }
            return name(of: control).isEmpty ? "segmented control without a name" : nil
        case let field as NSTextField:
            guard field.isEditable else { return nil }
            return name(of: field).isEmpty ? "text field without a name" : nil
        case let text as NSTextView:
            return text.isFieldEditor || !name(of: text).isEmpty ? nil : "text without a name"
        case is NSTableView, is NSCollectionView, is NSProgressIndicator, is NSSlider, is NSStepper, is NSColorWell, is NSLevelIndicator:
            return name(of: view).isEmpty ? "\(view.className) without a name" : nil
        case is NSScrollView:
            return nil
        case let image as NSImageView:
            guard image.cell?.isAccessibilityElement() == true, !isPart(ofElement: image) else { return nil }
            return name(of: image).isEmpty && (image.image?.accessibilityDescription ?? "").isEmpty && image.image != nil
                ? "picture without a name: name it, or take it out with makeDecorative()" : nil
        default:
            guard isOurs(view) else { return nil }
            if view.isAccessibilityElement() {
                if name(of: view).isEmpty { return "element without a name" }
                return view.accessibilityRole() == nil || view.accessibilityRole() == .unknown ? "element without a role" : nil
            }
            return actsOnClick(view) && clickOnly[shortName(view)] == nil ? "takes clicks, and is no element" : nil
        }
    }

    /// Below a view that stands for all that is in it
    private static func isPart(ofElement view: NSView) -> Bool {
        var above = view.superview
        while let parent = above {
            if isOurs(parent), parent.isAccessibilityElement(), parent.accessibilityRole() != .group { return true }
            above = parent.superview
        }
        return false
    }

    private static func isSystemControl(_ view: NSView) -> Bool { view is NSControl && !(view is NSTableView) }
    private static func isOurs(_ view: NSView) -> Bool { String(reflecting: type(of: view)).hasPrefix("NSpaceApp") }
    private static func shortName(_ view: NSView) -> String { String(describing: type(of: view)) }

    /// Whether the class, or one of the app's above it, has its own mouseDown
    private static func actsOnClick(_ view: NSView) -> Bool {
        let selector = #selector(NSResponder.mouseDown(with:))
        var kind: AnyClass? = type(of: view)
        while let current = kind, String(reflecting: current).hasPrefix("NSpaceApp") {
            if let above = class_getSuperclass(current),
               class_getMethodImplementation(current, selector) != class_getMethodImplementation(above, selector) { return true }
            kind = class_getSuperclass(current)
        }
        return false
    }

    private static func path(of view: NSView, below root: NSView) -> String {
        var names: [String] = []
        var current: NSView? = view
        while let here = current, here !== root.superview {
            if isOurs(here) || here === view {
                let text = (here as? NSControl)?.stringValue.prefix(24) ?? ""
                names.append(shortName(here) + (text.isEmpty ? "" : "(\(text))"))
            }
            current = here.superview
        }
        return names.reversed().joined(separator: " > ")
    }

    /// The window a sheet controller keeps to itself
    static func window(of controller: Any) -> NSWindow? {
        if let controller = controller as? NSWindowController { return controller.window }
        return Mirror(reflecting: controller).children.lazy.compactMap { child in
            child.label == "host" || child.label == "hostWindow" ? nil : child.value as? NSWindow
        }.first
    }
}
