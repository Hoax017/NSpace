import AppKit
import NSpaceContracts
import NSpaceKernel
import NSpaceTestSupport
import Scheduler
import Testing
@testable import NSpaceApp

/// Contrast, the display options of System Settings, and what is said aloud
@MainActor @Suite(.serialized) struct AccessibilityDisplayTests {
    /// WCAG contrast of two opaque colours, or of a translucent ink on an opaque ground
    private func contrast(_ ink: NSColor, on ground: NSColor, _ name: NSAppearance.Name) throws -> Double {
        var parts: (NSColor, NSColor)?
        try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
            if let ink = ink.usingColorSpace(.sRGB), let ground = ground.usingColorSpace(.sRGB) { parts = (ink, ground) }
        }
        let (front, back) = try #require(parts)
        func channels(_ color: NSColor) -> [CGFloat] { [color.redComponent, color.greenComponent, color.blueComponent] }
        func luminance(_ values: [CGFloat]) -> Double {
            zip(values, [0.2126, 0.7152, 0.0722]).reduce(0) { sum, pair in
                let value = Double(pair.0)
                return sum + pair.1 * (value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4))
            }
        }
        let alpha = front.alphaComponent
        let seen = zip(channels(front), channels(back)).map { $0 * alpha + $1 * (1 - alpha) }
        let (a, b) = (luminance(seen), luminance(channels(back)))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func textAboutProblemsCanBeRead(_ appearance: NSAppearance.Name) throws {
        for (name, ink) in [("trouble", Theme.troubleInk), ("success", Theme.successInk), ("caution", Theme.cautionInk), ("label", .labelColor)] {
            for ground in [NSColor.windowBackgroundColor, .controlBackgroundColor, .textBackgroundColor] {
                let value = try contrast(ink, on: ground, appearance)
                #expect(value >= 4.5, "\(name) \(value)")
            }
        }
    }

    @Test func theCursorAndTheOutlinesAreThickerOnRequest() {
        defer { DisplayNeeds.override = nil }
        let cursor = KeyboardCursorView()
        for (options, width) in [([], 1), (.increaseContrast, 2)] as [(DisplayNeeds.Options, CGFloat)] {
            DisplayNeeds.override = options
            cursor.updateLayer()
            #expect(cursor.layer?.borderWidth == width)
        }
        DisplayNeeds.override = .differentiateWithoutColor
        #expect(DisplayNeeds.needsOutlines && !DisplayNeeds.increasesContrast)
        DisplayNeeds.override = .reduceMotion
        #expect(!DisplayNeeds.needsOutlines && DisplayNeeds.reducesMotion)
    }

    @Test func theActivePaneHasALineAndNotOnlyATint() async throws {
        defer { DisplayNeeds.override = nil }
        try await withAccessibilityBench { bench in
            bench.wc.grid.apply(layout: .single)
            for (options, width) in [([], 0), (.differentiateWithoutColor, 2)] as [(DisplayNeeds.Options, CGFloat)] {
                DisplayNeeds.override = options
                bench.pane.setActive(true)
                bench.pane.pathArea.updateLayer()
                #expect(bench.pane.pathArea.layer?.borderWidth == width)
            }
        }
    }

    @Test func nothingShakesUnderReduceMotion() async {
        defer { DisplayNeeds.override = nil }
        for (options, moves) in [([], true), (.reduceMotion, false)] as [(DisplayNeeds.Options, Bool)] {
            DisplayNeeds.override = options
            let field = PathEditorField()
            field.wantsLayer = true
            field.stringValue = "/no/such/folder"
            var shook: Bool?
            field.onInvalid = { [unowned field] _ in shook = !field.uiTestShakeValues.isEmpty }
            _ = field.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
            #expect(await eventually { shook != nil })
            #expect(shook == moves)
        }
    }

    // MARK: Announcements

    private func heard(_ body: () -> Void) -> [String] {
        var texts: [String] = []
        Announcer.reset()
        Announcer.observer = { texts.append($0) }
        body()
        Announcer.observer = nil
        return texts
    }

    @Test func theSameWordsAreSaidOnce() {
        #expect(heard { for text in ["a", "a", "", "b", "a"] { Announcer.say(text) } } == ["a", "b", "a"])
    }

    @Test func anEmptyFolderSaysSoOnceHoweverOftenItIsListed() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let table = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 50))
        window.contentView?.addSubview(table)
        let texts = heard {
            Announcer.sayEmpty("Empty", in: "/a", from: table)      // The keyboard is elsewhere
            #expect(window.makeFirstResponder(table) && window.firstResponder === table)
            Announcer.sayEmpty(nil, in: "/a", from: table)
            for text in ["Empty", "Empty", nil, "No access"] { Announcer.sayEmpty(text, in: "/b", from: table) }
        }
        #expect(texts == ["Empty", "No access"])
    }

    private func task(_ state: RunState, _ id: UUID = UUID()) -> OperationProjection {
        OperationProjection(id: id, kind: .copy, state: state, filesDone: 0, filesTotal: 1, bytesDone: 0, bytesTotal: 0, currentPath: nil)
    }

    @Test func aHundredTasksAreOnePieceOfNews() {
        var news = TaskNews()
        var said: [String] = []
        for index in 1...100 {
            let running = news.hear(task(.running), hasUnfinished: true)
            #expect(running == nil)
            if let text = news.hear(task(.completed), hasUnfinished: index < 100)?.text { said.append(text) }
        }
        #expect(said.count == 1)
    }

    @Test func aFailureIsSaidAtOnceAndOnce() throws {
        var news = TaskNews()
        let failed = task(.failed(message: "No space", errorClass: .transient))
        let answer = news.hear(failed, hasUnfinished: true)
        let first = try #require(answer)
        #expect(first.isUrgent)
        let again = news.hear(failed, hasUnfinished: false), cancelled = news.hear(task(.cancelled), hasUnfinished: false)
        #expect(again == nil)
        #expect(cancelled == nil, "the user did that")
    }

    @Test func theHighlightOfAQuickPanelIsSpoken() {
        #expect(QuickRow(id: "1", title: "Docs", subtitle: "/docs", symbol: "folder", trailing: "⌘1").spoken == "Docs, /docs, ⌘1")
    }

    @Test func keyboardSelectionSaysWhatItDid() {
        let texts = heard {
            KeyboardCursorView.announce("a.txt", isSelected: true, from: NSView())
            KeyboardCursorView.announce("b.txt", isSelected: false, from: NSView())
        }
        #expect(texts.count == 2)
    }
}
