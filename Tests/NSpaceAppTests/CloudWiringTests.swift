import AppKit
import CloudStatus
import NSpaceContracts
import NSpaceTestSupport
import SidePanel
import Testing
@testable import NSpaceApp

/// A cloud in memory: the files are real, in a temporary folder, and only this says that they are in a cloud
private final class FakeCloud: CloudSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: CloudFacts] = [:]
    private var log: [String] = []
    private var watching: [String: @Sendable (CloudProgress?) -> Void] = [:]

    /// By name: the temporary folder has two spellings, with and without /private
    subscript(url: URL) -> CloudFacts? {
        get { lock.withLock { items[url.lastPathComponent] } }
        set { lock.withLock { items[url.lastPathComponent] = newValue } }
    }
    var changes: [String] { lock.withLock { log.filter { !$0.hasPrefix("read") } } }
    func reads(of url: URL) -> Int { lock.withLock { log.filter { $0 == "read \(url.lastPathComponent)" }.count } }
    func isWatched(_ url: URL) -> Bool { lock.withLock { watching[url.path] != nil } }
    func publish(_ value: CloudProgress?, for url: URL) { lock.withLock { watching[url.path] }?(value) }

    func facts(of url: URL) throws -> CloudFacts? {
        #expect(!Thread.isMainThread)
        return lock.withLock { log.append("read \(url.lastPathComponent)"); return items[url.lastPathComponent] }
    }
    func contents(of folder: URL) throws -> [URL] { [] }
    func startDownload(of url: URL) throws { lock.withLock { log.append("download \(url.lastPathComponent)") } }
    func evict(_ url: URL) throws { lock.withLock { log.append("evict \(url.lastPathComponent)") } }
    func watch(_ url: URL, changed: @escaping @Sendable (CloudProgress?) -> Void) -> any CloudProgressWatch {
        lock.withLock { watching[url.path] = changed }
        return Watch(cloud: self, url: url)
    }

    private final class Watch: CloudProgressWatch {
        let cloud: FakeCloud, url: URL
        init(cloud: FakeCloud, url: URL) { self.cloud = cloud; self.url = url }
        func cancelTransfer() -> Bool { cloud.lock.withLock { cloud.log.append("cancel \(url.lastPathComponent)") }; return true }
        func stop() { cloud.lock.withLock { cloud.watching[url.path] = nil } }
    }
}

/// Serialized: the center is one for the app
@MainActor @Suite(.serialized) struct CloudWiringTests {
    private let cloud = FakeCloud()
    private let time = ManualTime()

    private func center(onScreen: @escaping (NSView) -> Bool = { _ in true }) -> CloudCenter {
        CloudCenter(cloud: CloudStatus(system: cloud), isOnScreen: onScreen, pause: { [time] in try await time.sleep($0) })
    }

    private func withCenter(_ center: CloudCenter, _ body: () async throws -> Void) async rethrows {
        let before = CloudCenter.current
        CloudCenter.current = center
        defer { CloudCenter.current = before }
        try await body()
    }

    private func window(_ content: NSView? = nil) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        if let content { window.contentView = content }
        return window
    }

    private func file(_ name: String) -> URL { URL(fileURLWithPath: "/nowhere/\(name)") }

    private func badges(in view: NSView) -> [CloudBadgeView] {
        (view as? CloudBadgeView).map { [$0] } ?? view.subviews.flatMap(badges)
    }

    // MARK: Look

    @Test func everyStateHasItsOwnSymbolAndText() {
        let all: [CloudFacts] = [CloudFacts(copy: .none), CloudFacts(copy: .none, isDownloading: true), CloudFacts(copy: .current, isUploading: true),
                                 CloudFacts(copy: .current, isUploaded: false), CloudFacts(copy: .current), CloudFacts(copy: .none, downloadProblem: "x")]
        #expect(Set(all.map { CloudLook.symbol($0.state) }).count == all.count)
        #expect(Set(all.map { CloudLook.text($0) }).count == all.count)
        for facts in all { #expect(NSImage(systemSymbolName: CloudLook.symbol(facts.state), accessibilityDescription: nil) != nil) }
        #expect(CloudLook.text(CloudFacts(isFolder: true, copy: .current)) != CloudLook.text(CloudFacts(copy: .current)),
                "a folder that is here does not say that its items are")
        #expect(CloudLook.percent(CloudProgress(fraction: nil, canCancel: false)) == nil)
    }

    @Test func aBadgeIsReadToVoiceOverAndIsNothingOutsideACloud() {
        let badge = CloudBadgeView()
        #expect(!badge.isAccessibilityElement())
        #expect(badge.fittingSize.width == 0)
        let facts = CloudFacts(copy: .none, isDownloading: true)
        let progress = CloudProgress(fraction: 0.429, canCancel: true)
        badge.show(facts, progress)
        #expect(badge.isAccessibilityElement())
        #expect(badge.accessibilityLabel() == CloudLook.text(facts, progress))
        #expect(badge.testPercent == CloudLook.percent(progress))
        #expect(badge.fittingSize.width > 0)
        badge.show(CloudFacts(copy: .current), progress)
        #expect(badge.testPercent == nil)
        badge.show(nil, nil)
        #expect(!badge.isAccessibilityElement())
        #expect(badge.fittingSize.width == 0)
    }

    // MARK: Following

    @Test func aBadgeFollowsItsItemOnlyWhileInAWindow() async {
        let a = file("a"), b = file("b"), center = center()
        cloud[a] = CloudFacts(copy: .none)
        cloud[b] = CloudFacts(copy: .current)
        await withCenter(center) {
            let badge = CloudBadgeView()
            badge.follow(a)
            #expect(!center.isFollowed(a))
            let window = window()
            window.contentView?.addSubview(badge)
            #expect(await eventually { badge.shownSymbol == CloudLook.symbol(.inCloud) })
            badge.follow(b)
            #expect(badge.shownSymbol == nil, "a reused row never shows the state of the item before")
            #expect(await eventually { badge.shownSymbol == CloudLook.symbol(.downloaded) })
            #expect(!center.isFollowed(a) && center.isFollowed(b))
            badge.removeFromSuperview()
            #expect(!center.isFollowed(b))
        }
    }

    @Test func nothingRunsWhileNothingMovesAndMovingItemsAreReadLessAndLess() async {
        let a = file("a"), center = center()
        cloud[a] = CloudFacts(copy: .current)
        let badge = CloudBadgeView()
        let window = window()
        window.contentView?.addSubview(badge)
        center.follow(a, badge)
        #expect(await eventually { center.facts(of: a) != nil })
        #expect(!center.isRechecking)

        cloud[a] = CloudFacts(copy: .current, isUploading: true)
        center.follow(a, badge)
        #expect(await eventually { time.sleeping == [.seconds(2)] })
        #expect(await eventually { cloud.isWatched(a) })
        time.advance(by: .seconds(2))
        #expect(await eventually { time.sleeping == [.seconds(4)] })
        cloud[a] = CloudFacts(copy: .current)
        time.advance(by: .seconds(4))
        #expect(await eventually { center.facts(of: a)?.state == .downloaded })
        #expect(await eventually { !center.isRechecking && !cloud.isWatched(a) })
    }

    @Test func aWindowNobodySeesIsNotReadAgain() async {
        let a = file("a"), center = center(onScreen: { _ in false })
        cloud[a] = CloudFacts(copy: .none, isDownloading: true)
        let badge = CloudBadgeView()
        center.follow(a, badge)
        #expect(await eventually { center.facts(of: a) != nil })
        for _ in 0..<20 { await Task.yield() }
        #expect(!center.isRechecking)
    }

    @Test func progressShowsAndItsEndReadsTheStateAgain() async {
        let a = file("a"), center = center()
        cloud[a] = CloudFacts(copy: .none, isDownloading: true)
        let badge = CloudBadgeView()
        center.follow(a, badge)
        #expect(await eventually { cloud.isWatched(a) })
        #expect(center.refusal(of: .stopDownload, for: [a]) == L10n.t("cloud.reason.cannotStop"))
        cloud.publish(CloudProgress(fraction: 0.5, canCancel: true), for: a)
        #expect(await eventually { badge.testPercent == CloudLook.percent(CloudProgress(fraction: 0.5, canCancel: true)) })
        #expect(center.refusal(of: .stopDownload, for: [a]) == nil)
        #expect(center.stopDownload([a]) == 1)
        #expect(cloud.changes == ["cancel a"])
        cloud[a] = CloudFacts(copy: .current)
        cloud.publish(nil, for: a)
        #expect(await eventually { badge.shownSymbol == CloudLook.symbol(.downloaded) && badge.testPercent == nil })
    }

    // MARK: Commands

    @Test func aCommandIsRefusedWithTheReasonThatFits() async {
        let away = file("away"), here = file("here"), new = file("new"), plain = file("plain"), unseen = file("unseen")
        cloud[away] = CloudFacts(copy: .none)
        cloud[here] = CloudFacts(copy: .current)
        cloud[new] = CloudFacts(copy: .current, isUploaded: false)
        let center = center()
        let badges = [away, here, new, plain].map { url in
            let badge = CloudBadgeView()
            center.follow(url, badge)
            return badge
        }
        #expect(await eventually { center.facts(of: new) != nil })
        withExtendedLifetime(badges) {
            #expect(center.refusal(of: .download, for: [away]) == nil)
            #expect(center.refusal(of: .download, for: [here]) == CloudRefusal.alreadyDownloaded.text)
            #expect(center.refusal(of: .download, for: [here, away]) == nil, "one item is enough")
            #expect(center.refusal(of: .download, for: [plain]) == CloudRefusal.notInCloud.text)
            #expect(center.refusal(of: .removeDownload, for: [here]) == nil)
            #expect(center.refusal(of: .removeDownload, for: [away]) == CloudRefusal.noLocalCopy.text)
            #expect(center.refusal(of: .removeDownload, for: [plain, new]) == CloudRefusal.notUploaded.text)
            #expect(center.refusal(of: .stopDownload, for: [here]) == L10n.t("cloud.reason.notDownloading"))
            #expect(center.refusal(of: .download, for: [unseen]) == nil, "not known: the command asks macOS")
            #expect(center.refusal(of: .download, for: [plain, unseen]) == CloudRefusal.notInCloud.text)
            #expect(center.refusal(of: .download, for: [here, unseen]) == nil)
            #expect(center.concerns([plain, here]) && center.concerns([unseen]))
            #expect(!center.concerns([plain]) && !center.concerns([]))
        }
    }

    @Test func afterADownloadIsAcceptedTheStateIsFollowed() async throws {
        let a = file("a"), center = center()
        cloud[a] = CloudFacts(copy: .none)
        let badge = CloudBadgeView()
        center.follow(a, badge)
        #expect(await eventually { center.facts(of: a) != nil })
        let outcomes = try await center.download([a])
        #expect(outcomes.allSatisfy { $0.error == nil })
        #expect(cloud.changes == ["download a"])
        // macOS has not begun yet, and the item is looked at again all the same
        #expect(await eventually { time.sleeping == [.seconds(2)] })
        cloud[a] = CloudFacts(copy: .current)
        time.advance(by: .seconds(2))
        #expect(await eventually { badge.shownSymbol == CloudLook.symbol(.downloaded) })
    }

    @Test func onlyWhatWentWrongIsReported() async throws {
        let away = file("away"), here = file("here"), new = file("new")
        cloud[away] = CloudFacts(copy: .none)
        cloud[here] = CloudFacts(copy: .current)
        cloud[new] = CloudFacts(copy: .current, isUploaded: false)
        let center = center()
        #expect(CloudMenu.problem(try await center.download([away, here])) == nil, "one was here already, which is what was asked")
        #expect(CloudMenu.problem(try await center.download([here])) == CloudRefusal.alreadyDownloaded.text)
        #expect(CloudMenu.problem(try await center.removeDownload([here, new])) != nil)
        #expect(cloud.changes == ["download away", "evict here"])
    }

    // MARK: The three views

    enum Kind: CaseIterable { case list, icons, columns }

    @Test(arguments: Kind.allCases) func eachViewShowsTheStateOfVisibleRowsOnly(_ kind: Kind) async throws {
        let dir = try FaultFixture.tempDir("nspace-cloudview").resolvingSymlinksInPath()
        defer { FaultFixture.remove(dir) }
        for i in 0..<400 { try FaultFixture.write(to: dir.appendingPathComponent(String(format: "f%03d.txt", i))) }
        let first = dir.appendingPathComponent("f000.txt"), last = dir.appendingPathComponent("f399.txt")
        cloud[first] = CloudFacts(copy: .none)
        let center = center()
        try await withCenter(center) {
            let model = DirectoryViewModel(directory: dir)
            defer { model.stopWatching() }
            let view: NSViewController
            switch kind {
            case .list: view = FileListViewController(model: model)
            case .icons: view = FileIconGridViewController(model: model)
            case .columns: view = FileColumnViewController(model: model)
            }
            let window = window(view.view)
            defer { window.contentView = nil }
            if let columns = view as? FileColumnViewController { columns.showDirectory(FileLocation(onThisMac: dir)) } else { model.reload() }
            #expect(await eventually {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                return badges(in: view.view).contains { $0.shownSymbol == CloudLook.symbol(.inCloud) }
            })
            if kind == .icons {
                #expect(badges(in: view.view).contains { $0.superview?.accessibilityLabel() == "f000.txt, \(CloudLook.text(CloudFacts(copy: .none)))" },
                        "an icon is one element, which has to say it")
            }
            #expect(cloud.reads(of: last) == 0, "a row that is not visible is not read")
            #expect(cloud.changes.isEmpty, "looking downloads nothing")
        }
    }

    // MARK: Around the views

    @Test func thePreviewOfAnItemOnlyInTheCloudWaitsForADownload() {
        let section = PreviewSectionView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        section.drawsPreview = false
        var isAway = true
        section.isOnlyInCloud = { _ in isAway }
        let subject = PreviewSubject.item(url: file("a.png"), name: "a.png")
        section.show(subject)
        #expect(section.testMessage == L10n.t("panel.preview.onlyInCloud"))
        #expect(section.testName == "a.png")
        isAway = false
        section.show(subject)
        #expect(section.testMessage.isEmpty, "the same item, which is here now")
    }

    @Test func theFileMenuHasTheCommands() {
        NSApplication.shared.mainMenu = MainMenu.build()
        for action in [#selector(MainWindowController.downloadFromCloud(_:)), #selector(MainWindowController.removeCloudDownload(_:)),
                       #selector(MainWindowController.stopCloudDownload(_:))] {
            #expect(MainMenu.uiTestMenuItem(for: action)?.ownerTitle == L10n.t("menu.file"))
            #expect(RemoteGate.reasons[action] == .localOnly)
        }
    }
}
