import Foundation
import NSpaceContracts

/// Per-pane browsing state: current location plus back/forward history stacks (runtime form of the spec's session data contract)
@MainActor
final class BrowserState {
    private(set) var location: FileLocation
    private var backStack: [FileLocation] = []
    private var forwardStack: [FileLocation] = []

    init(location: FileLocation) {
        self.location = location
    }

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool { location.parent != nil }

    /// Back/forward history, most recent first, for the long-press navigation history menu (§3)
    var backHistory: [FileLocation] { backStack.reversed() }
    var forwardHistory: [FileLocation] { forwardStack.reversed() }

    /// Jump to back-history item `index` (0 = most recent): steps back index+1 times, pushing each path onto the forward stack (browser semantics)
    @discardableResult
    func jumpBack(to index: Int) -> FileLocation? {
        guard index >= 0, index < backStack.count else { return nil }
        var last: FileLocation?
        for _ in 0...index { last = goBack() }
        return last
    }

    /// Jump to forward-history item `index` (0 = most recent): steps forward index+1 times
    @discardableResult
    func jumpForward(to index: Int) -> FileLocation? {
        guard index >= 0, index < forwardStack.count else { return nil }
        var last: FileLocation?
        for _ in 0...index { last = goForward() }
        return last
    }

    /// New navigation: clears the forward stack (browser semantics)
    func navigate(to target: FileLocation) {
        // Different spellings of the same directory must not be pushed onto the back stack twice: `/a/b` vs `/a/b/`, or forms with `.`/`..`.
        // Otherwise the same directory would enter history and ⌘[ would seem to do nothing.
        // Pasting a trailing-slash path into the address bar is the easiest way to hit this.
        // Locations on this Mac compare by standardized path, which resolves no link of the target and needs no answer from a dead network volume.
        guard target != location else { return }
        backStack.append(location)
        forwardStack.removeAll()
        location = target
    }

    /// The same place under another name: a share, once it is mounted or gone. Not a step in the history.
    func replace(with same: FileLocation) { location = same }

    func goBack() -> FileLocation? {
        guard let prev = backStack.popLast() else { return nil }
        forwardStack.append(location)
        location = prev
        return prev
    }

    func goForward() -> FileLocation? {
        guard let next = forwardStack.popLast() else { return nil }
        backStack.append(location)
        location = next
        return next
    }

    func goUp() -> FileLocation? {
        guard let parent = location.parent else { return nil }
        navigate(to: parent)
        return parent
    }
}
