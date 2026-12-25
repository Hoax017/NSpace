import AppKit
import CloudStatus
import NetworkShares

/// Knows where the contents of the items on screen are. A badge follows its item while it is in a window, so only rows that
/// have a view are ever read. Reads run off the main thread, one batch at a time, and start no download.
///
/// Nothing runs while nothing moves. While an item on screen is being transferred, it is read again now and then, less often
/// the longer nothing changes, because macOS has no notification for this without an iCloud entitlement.
@MainActor
final class CloudCenter {
    /// Replaced in tests
    static var current = CloudCenter()

    private struct Follower { weak var badge: CloudBadgeView? }
    /// nil facts: read, and not in a cloud folder
    private struct Known { let facts: CloudFacts? }

    let cloud: any CloudStatusReporting
    private let isOnScreen: (NSView) -> Bool
    private let pause: @Sendable (Duration) async throws -> Void

    private var followers: [URL: [ObjectIdentifier: Follower]] = [:]
    private var known: [URL: Known] = [:]
    private var progress: [URL: CloudProgress] = [:]
    private var watches: [URL: any CloudProgressWatch] = [:]
    /// Asked of macOS a moment ago, with the reads left in which the state may still turn
    private var expected: [URL: Int] = [:]
    private var wanted: Set<URL> = []
    private var reader: Task<Void, Never>?
    private var recheck: Task<Void, Never>?
    private var delay = shortest
    private static let shortest = Duration.seconds(2)
    private static let longest = Duration.seconds(60)
    /// What is remembered of items no longer on screen, for the menus
    private static let memory = 4096

    init(cloud: any CloudStatusReporting = CloudStatus(),
         isOnScreen: @escaping (NSView) -> Bool = { $0.window?.occlusionState.contains(.visible) == true },
         pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.cloud = cloud
        self.isOnScreen = isOnScreen
        self.pause = pause
        // The center lives as long as the app
        NotificationCenter.default.addObserver(self, selector: #selector(windowVisibilityChanged(_:)),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: nil)
    }

    // MARK: Badges

    func follow(_ url: URL, _ badge: CloudBadgeView) {
        followers[url, default: [:]][ObjectIdentifier(badge)] = Follower(badge: badge)
        badge.show(known[url]?.facts, progress[url])
        read([url])
    }

    func unfollow(_ url: URL, _ badge: CloudBadgeView) {
        followers[url]?[ObjectIdentifier(badge)] = nil
        guard followers[url]?.isEmpty == true else { return }
        followers[url] = nil
        watches.removeValue(forKey: url)?.stop()
        progress[url] = nil
        expected[url] = nil
    }

    /// What is known without asking macOS. For tests and menus.
    func facts(of url: URL) -> CloudFacts? { known[url]?.facts }
    func isFollowed(_ url: URL) -> Bool { followers[url] != nil }
    var isRechecking: Bool { recheck != nil }

    @objc private func windowVisibilityChanged(_ note: Notification) {
        guard let window = note.object as? NSWindow, window.occlusionState.contains(.visible) else { return }
        delay = Self.shortest
        read(followers.filter { $0.value.values.contains { $0.badge?.window === window } }.map(\.key))
    }

    // MARK: Reading

    private func read(_ urls: some Sequence<URL>) {
        wanted.formUnion(urls)
        guard reader == nil, !wanted.isEmpty else { return }
        reader = Task {
            // Rows are built one by one: this lets a screenful become one batch
            await Task.yield()
            while !wanted.isEmpty {
                let mounts = Mount.all()
                // Rows that have scrolled away since are not read. A share is no cloud, and its server may be gone.
                let batch = wanted.filter { followers[$0] != nil && Mount.network(at: $0.path, in: mounts) == nil }
                wanted.removeAll()
                guard !batch.isEmpty else { continue }
                take(await cloud.facts(of: Array(batch)), for: batch)
            }
            reader = nil
            scheduleRecheck()
        }
    }

    private func take(_ found: [URL: CloudFacts], for batch: Set<URL>) {
        if known.count > Self.memory { known = known.filter { followers[$0.key] != nil } }
        var changed: Set<URL> = []
        for url in batch {
            let before = known[url], now = found[url]
            known[url] = Known(facts: now)
            if let before, before.facts != now { changed.insert(url) }
            if before?.facts?.state != now?.state {
                expected[url] = nil
                // News: a look that is a minute away comes too late for it
                delay = Self.shortest
                recheck?.cancel()
                recheck = nil
            }
            watchProgress(of: url, now)
            show(url)
        }
        guard !changed.isEmpty else { return }
        NotificationCenter.default.post(name: .nspaceCloudStateChanged, object: self, userInfo: ["urls": changed])
    }

    private func show(_ url: URL) {
        followers[url]?.values.forEach { $0.badge?.show(known[url]?.facts, progress[url]) }
    }

    private func isMoving(_ url: URL) -> Bool { known[url]?.facts?.state.isMoving == true || expected[url] != nil }

    private func scheduleRecheck() {
        guard recheck == nil, reader == nil else { return }
        let moving = followers.filter { url, badges in isMoving(url) && badges.values.contains { $0.badge.map(isOnScreen) ?? false } }.map(\.key)
        guard !moving.isEmpty else { delay = Self.shortest; return }
        let wait = delay
        recheck = Task { [pause] in
            guard (try? await pause(wait)) != nil, !Task.isCancelled else { return }
            recheck = nil
            delay = min(delay * 2, Self.longest)
            for url in moving { if let left = expected[url] { expected[url] = left > 1 ? left - 1 : nil } }
            read(moving)
            // All of them have scrolled away: `read` did nothing that would look again
            if reader == nil { scheduleRecheck() }
        }
    }

    // MARK: Progress

    private func watchProgress(of url: URL, _ facts: CloudFacts?) {
        let isTransfer = facts?.state == .downloading || facts?.state == .uploading || expected[url] != nil
        guard isTransfer, followers[url] != nil else {
            watches.removeValue(forKey: url)?.stop()
            progress[url] = nil
            return
        }
        guard watches[url] == nil else { return }
        watches[url] = cloud.watch(url) { [weak self] value in
            // In order, which separate tasks would not promise
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.report(value, for: url) } }
        }
    }

    private func report(_ value: CloudProgress?, for url: URL) {
        guard watches[url] != nil else { return }
        let old = progress[url]
        progress[url] = value
        // A transfer began or ended, which the state has to follow
        if old == nil || value == nil { read([url]) }
        show(url)
    }

    // MARK: Commands

    enum Command: CaseIterable { case download, removeDownload, stopDownload }

    /// Why the command has nothing to do for these items, or nil when it may. From what is known already: a menu must not wait.
    /// The command itself asks macOS again.
    func refusal(of command: Command, for urls: [URL]) -> String? {
        if command == .stopDownload {
            if urls.contains(where: { progress[$0]?.canCancel == true }) { return nil }
            return L10n.t(urls.contains { known[$0]?.facts?.state == .downloading } ? "cloud.reason.cannotStop" : "cloud.reason.notDownloading")
        }
        var first: CloudRefusal?
        var isComplete = true
        var hasCloudItem = false
        for url in urls {
            guard let known = known[url] else { isComplete = false; continue }
            guard let facts = known.facts else { first = first ?? .notInCloud; continue }
            hasCloudItem = true
            guard let refusal = command == .download ? facts.downloadRefusal : facts.removalRefusal else { return nil }
            if first == nil || first == .notInCloud { first = refusal }
        }
        // Items never on screen are not known. Next to others that are in no cloud folder, they are not either.
        if !isComplete, first == nil || hasCloudItem { return nil }
        return first?.text
    }

    /// Whether the context menu has a reason to show the commands: something selected is in a cloud folder, or nothing is known yet
    func concerns(_ urls: [URL]) -> Bool {
        let read = urls.compactMap { known[$0] }
        return read.isEmpty ? !urls.isEmpty : read.contains { $0.facts != nil }
    }

    func download(_ urls: [URL], progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> [CloudOutcome] {
        try await settle(urls) { try await cloud.download(urls, progress: progress) }
    }

    func removeDownload(_ urls: [URL], progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> [CloudOutcome] {
        try await settle(urls) { try await cloud.removeDownload(urls, progress: progress) }
    }

    /// macOS accepts first and acts later, so the badges are read again for a while
    private func settle(_ urls: [URL], _ run: () async throws -> [CloudOutcome]) async throws -> [CloudOutcome] {
        defer { delay = Self.shortest; recheck?.cancel(); recheck = nil; read(urls) }
        let outcomes = try await run()
        for outcome in outcomes where outcome.error == nil && followers[outcome.url] != nil { expected[outcome.url] = 8 }
        return outcomes
    }

    /// The number of downloads that were told to stop
    func stopDownload(_ urls: [URL]) -> Int {
        let stopped = urls.filter { progress[$0]?.canCancel == true && watches[$0]?.cancelTransfer() == true }
        read(stopped)
        return stopped.count
    }
}

extension Notification.Name {
    /// The state of items on screen changed. `userInfo["urls"]` is a `Set<URL>`.
    static let nspaceCloudStateChanged = Notification.Name("nspaceCloudStateChanged")
}
