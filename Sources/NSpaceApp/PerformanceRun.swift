#if DEBUG
import AppKit
import NSpaceContracts

/// Measures the real window with large folders, for `scripts/perf.sh`, which builds it optimized. Not a product path.
/// Every number has a budget. The budgets leave room for a slower Mac: they catch what got several times worse, not a few percent.
@MainActor
struct PerformanceRun {
    let window: MainWindowController
    /// Made by the script: `small`, `large`, `huge` and `other`, and nothing of the user
    let root: URL
    /// Makes an empty file there, or removes it. Writing test files is up to `UISelfTest`.
    let setFile: (URL, _ exists: Bool) -> Bool
    let record: (Bool, String) -> Void

    private var pane: PaneViewController { window.grid.activePane }

    func run() async {
        window.window?.setFrame(NSRect(x: 80, y: 80, width: 1280, height: 800), display: true)
        window.grid.apply(layout: .single)
        await open("small")
        check("Memory after launch", Self.footprint(), "MB", most: 200)
        for mode in [PaneViewMode.list, .icons, .columns] {
            pane.setViewMode(mode)
            await open("small")
            for (folder, most, freeze) in [("large", 800.0, 200.0), ("huge", 3500.0, 400.0)] {
                let stall = StallMeter()
                let time = await open(folder)
                await rest(0.3)
                check("\(mode): open \(folder)", time, "ms", most: most)
                check("\(mode): longest freeze, \(folder)", stall.stop(), "ms", most: freeze)
                if folder == "huge" { await scroll(mode) }
                await open("small")
            }
        }
        pane.setViewMode(.list)
        await change()
        await repeatedly()
        await idle()
    }

    // MARK: Scenarios

    /// Until the rows are there and drawn. In ms.
    @discardableResult private func open(_ folder: String) async -> Double {
        let url = root.appendingPathComponent(folder), count = Self.count(url)
        let start = ContinuousClock.now
        pane.navigate(to: url)
        guard await reach(count, in: url) else {
            record(false, "Folder \(folder) never showed its \(count) items (\(rows) rows)")
            return .infinity
        }
        return start.duration(to: .now) / .milliseconds(1)
    }

    private func reach(_ count: Int, in url: URL) async -> Bool {
        let end = ContinuousClock.now + .seconds(20)
        while pane.activeTab.browser.location.localURL?.lastPathComponent != url.lastPathComponent || rows != count {
            guard ContinuousClock.now < end else { return false }
            try? await Task.sleep(for: .milliseconds(1))
        }
        draw()
        return true
    }

    private func scroll(_ mode: PaneViewMode) async {
        guard let view = fileView, let scroll = view.enclosingScrollView else { return record(false, "\(mode): nothing to scroll") }
        let page = scroll.contentView.bounds.height
        func step(to y: CGFloat) async -> Double {
            let start = ContinuousClock.now
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(y, view.frame.height - page)))
            scroll.reflectScrolledClipView(scroll.contentView)
            draw()
            let time = start.duration(to: .now) / .milliseconds(1)
            await Task.yield()
            return time
        }
        // A fast flick: 120 points a frame is ten screens a second. A frame lasts 16.7 ms.
        var flick: [Double] = []
        for index in 1...150 { flick.append(await step(to: CGFloat(index) * 120)) }
        flick.sort()
        check("\(mode): one frame of a fast flick, average", flick.reduce(0, +) / Double(flick.count), "ms", most: 16)
        check("\(mode): one frame of a fast flick, 19 of 20", flick[flick.count * 19 / 20], "ms", most: 33)
        // The scroll bar, dragged: every item on screen is a new one
        var jumps: [Double] = []
        for index in 1...40 { jumps.append(await step(to: view.frame.height * CGFloat((index * 37) % 100) / 100)) }
        jumps.sort()
        check("\(mode): jump to another place, 19 of 20", jumps[jumps.count * 19 / 20], "ms", most: 80)
    }

    /// Another program adds a file to a large folder
    private func change() async {
        await open("large")
        await rest(1)
        let folder = root.appendingPathComponent("large"), file = folder.appendingPathComponent("added.txt")
        let count = Self.count(folder)
        let stall = StallMeter(), start = ContinuousClock.now
        guard setFile(file, true), await reach(count + 1, in: folder) else {
            return record(false, "A new file in a large folder never showed")
        }
        check("A new file in a large folder shows", start.duration(to: .now) / .milliseconds(1), "ms", most: 1500)
        check("Longest freeze, new file", stall.stop(), "ms", most: 200)
        _ = setFile(file, false)
        _ = await reach(count, in: folder)
    }

    /// What was opened and left must not stay in memory. The first rounds fill caches, so they do not count.
    private func repeatedly() async {
        func rounds() async {
            for _ in 1...10 {
                await open("huge")
                await open("small")
            }
            await rest(1)
        }
        await rounds()
        let before = Self.footprint()
        await rounds()
        let after = Self.footprint()
        check("Memory after 20 visits to 50,000 files", after, "MB", most: 500)
        check("Memory gained by the last 10 visits", after - before, "MB", most: 25)
    }

    private func idle() async {
        window.grid.apply(layout: .quad)
        for (pane, folder) in zip(window.grid.visiblePanes, ["large", "huge", "small", "other"]) {
            pane.navigate(to: root.appendingPathComponent(folder))
        }
        await rest(6)
        let before = Self.processorSeconds(), seconds = 20.0
        await rest(seconds)
        // 0.04 to 0.05 on the Mac this was written on, which Activity Monitor shows as 0.0
        check("Idle processor use, four panes", (Self.processorSeconds() - before) / seconds * 100, "%", most: 0.1, digits: 3)
        check("Memory with four panes", Self.footprint(), "MB", most: 500)
    }

    // MARK: Measuring

    private func check(_ name: String, _ value: Double, _ unit: String, most: Double, digits: Int = 1) {
        record(value <= most, "\(name): \(String(format: "%.\(digits)f", value)) \(unit) (at most \(String(format: "%g", most)))")
    }

    private func rest(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func draw() {
        window.window?.layoutIfNeeded()
        window.window?.displayIfNeeded()
        CATransaction.flush()
    }

    private var fileView: NSView? {
        let target = pane.focusTarget
        return target is NSTableView || target is NSCollectionView ? target : nil
    }

    private var rows: Int {
        switch fileView {
        case let table as NSTableView: table.numberOfRows
        case let grid as NSCollectionView: (0..<grid.numberOfSections).reduce(0) { $0 + grid.numberOfItems(inSection: $1) }
        default: -1
        }
    }

    private static func count(_ folder: URL) -> Int { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? -2 }

    /// What Activity Monitor shows as memory, in MB
    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : .infinity
    }

    private static func processorSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}

/// The longest time the main thread left a caller waiting, which is what a user feels as a freeze
private final class StallMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var longest = 0.0
    private var asked: ContinuousClock.Instant?
    private var isOver = false

    init() {
        Thread.detachNewThread { [self] in
            while !lock.withLock({ isOver }) {
                let answered = DispatchSemaphore(value: 0), start = ContinuousClock.now
                lock.withLock { asked = start }
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let time = start.duration(to: .now) / .milliseconds(1)
                lock.withLock {
                    asked = nil
                    if !isOver { longest = max(longest, time) }
                }
                usleep(2000)
            }
        }
    }

    /// In ms. Counts a freeze that is still going on.
    func stop() -> Double {
        lock.withLock {
            isOver = true
            return max(longest, asked.map { $0.duration(to: .now) / .milliseconds(1) } ?? 0)
        }
    }
}
#endif
