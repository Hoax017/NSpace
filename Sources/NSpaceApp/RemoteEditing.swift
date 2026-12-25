import AppKit
import DirectoryWatch
import NSpaceContracts
import RemoteEdits

/// Files of a server opened in an app on this Mac (V6b): downloads the copy, opens it, notices what is saved, and sends it.
/// The pod `RemoteEdits` keeps the copies and decides whether the server's file may be replaced. This class decides when to try.
///
/// - What is saved while NSpace runs is sent by itself, once per save. What an earlier run left is only shown.
/// - A conflict is never settled here: the user chooses in the panel.
/// - A copy that became empty is not sent by itself: that is what an app leaves when it stops in the middle of a save.
@MainActor
final class RemoteEditing {
    /// Set once at launch. nil in tests, which hand their own to what they test.
    static var current: RemoteEditing?

    struct Timing {
        /// No more changes for this long, and a save counts as finished
        var settle: Duration = .seconds(1)
        /// What an upload gets when the user quits with it, before the user is asked again
        var quitUpload: Duration = .seconds(20)
        /// How long quitting waits for transfers to stop, or for this Mac's disk
        var stop: Duration = .seconds(3)
        /// A copy without changes is removed at a launch this long after it was last used
        var keepClean: TimeInterval = 30 * 24 * 3600
    }

    /// A file on its way to this Mac, or one that did not arrive
    @MainActor
    final class Download: Identifiable {
        let id = UUID()
        let location: FileLocation
        let app: URL?
        fileprivate(set) var progress: (done: Int64, total: Int64?) = (0, nil)
        fileprivate(set) var failure: String?
        fileprivate var task: Task<Void, Never>?

        init(_ location: FileLocation, app: URL?) {
            self.location = location
            self.app = app
        }
    }

    enum Sending {
        /// The changes, if the server still has the file they were made on
        case changes
        /// In place of what the server has now
        case overwrite
        case copy(RemoteName)
        /// The other way: gives up the changes
        case takeServerVersion
    }

    enum QuitAnswer { case stay, upload, keep }

    /// Tells a save from other events in the folder, without reading the file
    private struct Stamp: Equatable {
        let number: Int?
        let size: Int64
        let modified: Date?
    }

    private static let maxDownloads = 3

    let edits: RemoteEdits
    private let timing: Timing
    private(set) var list: [RemoteEdit] = []
    private(set) var downloads: [Download] = []
    private(set) var progress: [UUID: (done: Int64, total: Int64?)] = [:]
    /// What went wrong on this Mac with an edit, which its state does not tell
    private(set) var problems: [UUID: String] = [:]
    /// Became empty, and waits for the user
    private(set) var held: Set<UUID> = []
    private var transfers: [UUID: Task<Void, Never>] = [:]
    private var settling: [UUID: Task<Void, Never>] = [:]
    private var watchers: [UUID: (watcher: DirectoryWatcher, task: Task<Void, Never>)] = [:]
    /// The copy as it was when it was last sent, or found at launch
    private var tried: [UUID: Stamp] = [:]
    /// The copy as it was when the pod last read it. A large one is not read again for nothing.
    private var read: [UUID: Stamp] = [:]
    private var starting: Task<Void, Never>?
    private var observing: Task<Void, Never>?
    private var readsBegun = 0, readShown = 0
    private(set) var isClosing = false

    /// Opens a file of this Mac, in the given app or the default one. Tests put in their own.
    var opener: @MainActor (URL, URL?) async throws -> Void = RemoteEditing.openInApp
    /// Something to draw again
    var onChange: (() -> Void)?
    /// Something the user has to see: a conflict, a failure, or changes from an earlier run
    var onAttention: (() -> Void)?
    /// The server has what was saved
    var onSent: ((RemoteEdit) -> Void)?
    /// What an earlier run left and cannot be shown
    var onProblem: ((any ClassifiedError) -> Void)?

    init(directory: URL, fileSystems: any FileSystemResolving = Engines.fileSystems, timing: Timing = Timing()) {
        edits = RemoteEdits(directory: directory, resolver: fileSystems)
        self.timing = timing
    }

    // MARK: From an earlier run

    /// Looks for what an earlier run left. Nothing is sent before the user says so.
    func start() async {
        let task = starting ?? Task { await load() }
        starting = task
        await task.value
    }

    private func load() async {
        do {
            list = try await edits.edits()
            for problem in try await edits.takeProblems() { onProblem?(problem) }
        } catch {
            // The next file that is opened tries again, and says it again
            if let error = error as? RemoteEditsError { onProblem?(error) }
            return
        }
        for edit in list {
            if Self.isMissing(edit) {
                // Nothing is left to send or to keep
                do { if Self.isAlone(edit), try await edits.otherFiles(edit.id).isEmpty { try await edits.discard(edit.id) } } catch { problems[edit.id] = Self.message(error) }
            } else if edit.hasUnsentChanges {
                tried[edit.id] = Self.stamp(edit.fileURL)
            } else if Self.lastUse(of: edit).timeIntervalSinceNow < -timing.keepClean, Self.isAlone(edit) {
                // Refused when there is anything the server does not have
                do { try await edits.close(edit.id) } catch { problems[edit.id] = Self.message(error) }
            }
        }
        await observe()
        await readList()
        if list.contains(where: \.hasUnsentChanges) { onAttention?() }
    }

    /// The copy was deleted, or an app gave it another name. There is nothing to send, and nothing quitting could lose.
    static func isMissing(_ edit: RemoteEdit) -> Bool { stamp(edit.fileURL) == nil }

    private static func lastUse(of edit: RemoteEdit) -> Date {
        let values = try? edit.fileURL.resourceValues(forKeys: [.contentAccessDateKey, .contentModificationDateKey])
        return [edit.openedAt, values?.contentAccessDate, values?.contentModificationDate].compactMap { $0 }.max() ?? edit.openedAt
    }

    /// Nothing next to the copy, hidden files included: the lock or recovery file of an app says that it still has the copy open
    private static func isAlone(_ edit: RemoteEdit) -> Bool {
        let names = try? FileManager.default.contentsOfDirectory(atPath: edit.folderToWatch.path)
        return names?.allSatisfy { $0 == ".DS_Store" || $0 == edit.fileURL.lastPathComponent } ?? false
    }

    /// Follows the list of the pod for as long as this lives
    private func observe() async {
        guard observing == nil else { return }
        guard let updates = try? await edits.updates(), observing == nil else { return }     // `edits()` has just reported the same failure
        observing = Task { [weak self] in
            for await _ in updates { await self?.readList() }
        }
    }

    /// Asked for each time: what an update carries can be older than what was read since
    private func readList() async {
        readsBegun += 1
        let turn = readsBegun
        guard let now = try? await edits.edits(), turn > readShown else { return }      // Fails only while nothing was ever read
        readShown = turn
        take(now)
    }

    private func take(_ edits: [RemoteEdit]) {
        list = edits
        let ids = Set(edits.map(\.id))
        for id in watchers.keys where !ids.contains(id) {
            watchers.removeValue(forKey: id)?.task.cancel()
            settling.removeValue(forKey: id)?.cancel()
            (tried[id], read[id], problems[id]) = (nil, nil, nil)
            held.remove(id)
        }
        // Copies without changes too: the app that has one open can save at any time
        edits.forEach(watch)
        onChange?()
    }

    private func watch(_ edit: RemoteEdit) {
        guard watchers[edit.id] == nil else { return }
        let watcher = DirectoryWatch().watch(edit.folderToWatch), id = edit.id, signals = watcher.signals
        watchers[id] = (watcher, Task { [weak self] in
            for await _ in signals { await self?.changed(id) }
        })
        if let error = watcher.startupError { problems[id] = error.localizedDescription }
    }

    // MARK: Opening

    /// Downloads the files and opens them. One that is here with unsent changes opens at once, also without the server.
    func open(_ files: [FileLocation], with app: URL? = nil) {
        for file in files where !downloads.contains(where: { $0.location == file && $0.failure == nil }) {
            downloads.removeAll { $0.location == file }
            downloads.append(Download(file, app: app))
        }
        startDownloads()
        onChange?()
    }

    private func startDownloads() {
        guard !isClosing else { return }
        let running = downloads.count { $0.task != nil }
        for download in downloads.filter({ $0.task == nil && $0.failure == nil }).prefix(max(0, Self.maxDownloads - running)) {
            download.task = Task { [weak self] in
                await self?.run(download)
                download.task = nil
                self?.startDownloads()
                self?.onChange?()
            }
        }
    }

    private func run(_ download: Download) async {
        await start()
        do {
            try Task.checkCancellation()
            let edit = try await edits.open(download.location) { [weak self] done, total in
                Task { @MainActor in
                    download.progress = (done, total)
                    self?.onChange?()
                }
            }
            await observe()
            // On the list, and watched, before the app can save
            await readList()
            if edit.hasUnsentChanges { onAttention?() }
            // Cancelled in the last moment: the copy stays in the panel
            try Task.checkCancellation()
            try await opener(edit.fileURL, download.app)
            downloads.removeAll { $0 === download }
        } catch is CancellationError {
            downloads.removeAll { $0 === download }
        } catch {
            // Taken off the list by the user, or stopped while quitting
            guard !Task.isCancelled else { return downloads.removeAll { $0 === download } }
            download.failure = Self.message(error)
            onAttention?()
        }
    }

    func cancel(_ download: Download) {
        download.task?.cancel()
        downloads.removeAll { $0 === download }
        onChange?()
    }

    func retry(_ download: Download) { open([download.location], with: download.app) }

    /// Opens the copy again. Goes through the pod, so that the copy has the mark of a download.
    func open(_ edit: RemoteEdit) { open([edit.location]) }

    private static func openInApp(_ file: URL, _ app: URL?) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        if let app {
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: configuration)
        } else {
            _ = try await NSWorkspace.shared.open(file, configuration: configuration)
        }
    }

    // MARK: Saves

    /// Something happened in the folder of a copy
    func changed(_ id: UUID) async {
        do {
            if let edit = list.first(where: { $0.id == id }) { read[id] = Self.stamp(edit.fileURL) }
            let edit = try await edits.noteChange(id)
            problems[id] = nil
            consider(edit)
        } catch let error as RemoteEditsError where error.kind == .unknownEdit {
            return
        } catch {
            problems[id] = Self.message(error)
            onAttention?()
        }
        onChange?()
    }

    /// For saves whose event did not come
    func checkAll() async { for edit in list where isUnread(edit) { await changed(edit.id) } }

    private func isUnread(_ edit: RemoteEdit) -> Bool {
        guard let stamp = Self.stamp(edit.fileURL) else { return true }
        return stamp != read[edit.id]
    }

    /// Sends a new save after a quiet moment. An app can take several steps for one, and take the file away in between.
    private func consider(_ edit: RemoteEdit) {
        let id = edit.id
        settling.removeValue(forKey: id)?.cancel()
        if edit.state == .clean { held.remove(id) }
        guard !isClosing, transfers[id] == nil else { return }
        switch edit.state {
        case .dirty, .failed: break
        case .clean, .uploading, .conflict: return
        }
        let stamp = Self.stamp(edit.fileURL)
        guard stamp == nil || stamp != tried[id] else { return }
        settling[id] = Task { [weak self, timing] in
            do { try await Task.sleep(for: timing.settle) } catch { return }
            guard let self, !Task.isCancelled else { return }
            settling[id] = nil
            guard Self.stamp(edit.fileURL) == stamp else { return await changed(id) }
            // Gone, and not for a moment only
            guard let stamp else { onAttention?(); return }
            if stamp.size == 0 {
                tried[id] = stamp
                held.insert(id)
                onChange?()
                onAttention?()
            } else {
                send(id)
            }
        }
    }

    private static func stamp(_ file: URL) -> Stamp? {
        guard let found = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
        return Stamp(number: (found[.systemFileNumber] as? NSNumber)?.intValue, size: (found[.size] as? NSNumber)?.int64Value ?? 0,
                     modified: found[.modificationDate] as? Date)
    }

    // MARK: Transfers

    func isTransferring(_ id: UUID) -> Bool { transfers[id] != nil }
    /// A save was noticed, and is sent after a quiet moment
    func isAboutToSend(_ id: UUID) -> Bool { settling[id] != nil }

    /// Starts a transfer, or returns the one that runs. How it ended is in the state of the edit.
    @discardableResult
    func send(_ id: UUID, _ what: Sending = .changes) -> Task<Void, Never> {
        if let running = transfers[id] { return running }
        settling.removeValue(forKey: id)?.cancel()
        held.remove(id)
        problems[id] = nil
        // Before the pod reads the copy, so that a save during the transfer counts as a new one
        if let edit = list.first(where: { $0.id == id }) { tried[id] = Self.stamp(edit.fileURL) }
        let task = Task { [weak self] in
            guard let self else { return }
            var needsUser = false
            do {
                let result = try await transfer(id, what)
                switch result.state {
                case .clean: if case .takeServerVersion = what {} else { onSent?(result) }
                case .conflict, .failed: needsUser = true
                case .dirty, .uploading: break
                }
            } catch is CancellationError {
            } catch {
                problems[id] = Self.message(error)
                needsUser = true
            }
            // The list follows on its own, a moment later. Until then a finished transfer would be shown with its old state.
            await readList()
            transfers[id] = nil
            progress[id] = nil
            if !isClosing, let edit = try? await edits.noteChange(id) { consider(edit) }     // Saved again meanwhile
            onChange?()
            if needsUser { onAttention?() }
        }
        transfers[id] = task
        onChange?()
        return task
    }

    private func transfer(_ id: UUID, _ what: Sending) async throws -> RemoteEdit {
        let report: RemoteEditProgress = { [weak self] done, total in
            Task { @MainActor in
                guard let self, self.transfers[id] != nil else { return }
                self.progress[id] = (done, total)
                self.onChange?()
            }
        }
        switch what {
        case .changes: return try await edits.upload(id, progress: report)
        case .overwrite: return try await edits.overwrite(id, progress: report)
        case .copy(let name): return try await edits.uploadCopy(id, named: name, progress: report)
        case .takeServerVersion: return try await edits.takeServerVersion(id, progress: report)
        }
    }

    /// Stops a transfer. The changes stay here.
    func cancel(_ id: UUID) { transfers[id]?.cancel() }

    // MARK: Letting go

    /// Removes a copy that has nothing the server lacks, and says so when it has
    func close(_ id: UUID) async {
        do { try await edits.close(id) } catch { problems[id] = Self.message(error) }
        onChange?()
    }

    /// Gives up the changes for good. The caller has asked.
    func discard(_ id: UUID) async {
        settling.removeValue(forKey: id)?.cancel()
        if let transfer = transfers[id] {
            transfer.cancel()
            _ = await Self.within(timing.stop) { await transfer.value }
        }
        do { try await edits.discard(id) } catch { problems[id] = Self.message(error) }
        onChange?()
    }

    /// Whether a connection has changes that can only be sent through it
    func unsent(on connection: UUID) -> [RemoteEdit] {
        list.filter { $0.hasUnsentChanges && $0.location.remote?.connection.value == connection }
    }

    // MARK: Quitting

    /// Without copies there is nothing to look at, and nothing to wait for
    var hasQuestionsAtQuit: Bool { !list.isEmpty || !downloads.isEmpty }

    /// Whether the app may quit now. No answer loses anything: what is not sent stays on this Mac and is shown at the next launch.
    /// It never waits for a server longer than `timing` says.
    func mayQuit(ask: ([RemoteEdit]) async -> QuitAnswer) async -> Bool {
        while true {
            let unsent = await lookAtAll()
            guard !unsent.isEmpty else { break }
            switch await ask(unsent) {
            case .stay:
                onAttention?()
                return false
            case .keep:
                await stopAll()
                return true
            case .upload:
                // What waits for a decision comes back in the next question
                let running = unsent.filter { if case .conflict = $0.state { false } else { true } }.map { send($0.id) }
                _ = await Self.within(timing.quitUpload) { for task in running { await task.value } }
            }
        }
        await stopAll()
        return true
    }

    /// A save of a moment ago has not been noticed yet, so the copies are read now
    private func lookAtAll() async -> [RemoteEdit] {
        var unread = Set(list.filter(isUnread).map(\.id)), now = list
        _ = await Self.within(timing.stop) { [edits, ids = unread] in
            for id in ids where (try? await edits.noteChange(id)) != nil { unread.remove(id) }
            if let edits = try? await edits.edits() { now = edits }
        }
        // What could not be read counts as unsent
        return now.filter { !Self.isMissing($0) && ($0.hasUnsentChanges || unread.contains($0.id)) }
    }

    private func stopAll() async {
        isClosing = true
        settling.values.forEach { $0.cancel() }
        let running = Array(transfers.values) + downloads.compactMap(\.task)
        running.forEach { $0.cancel() }
        // The server is told to forget what it got. One that does not answer must not hold the app.
        _ = await Self.within(timing.stop) { for task in running { await task.value } }
    }

    /// False when the work took longer. It then goes on by itself.
    private static func within(_ limit: Duration, _ work: @escaping @MainActor () async -> Void) async -> Bool {
        await withCheckedContinuation { (answer: CheckedContinuation<Bool, Never>) in
            var waiting: CheckedContinuation<Bool, Never>? = answer
            let end: @MainActor (Bool) -> Void = { inTime in
                waiting?.resume(returning: inTime)
                waiting = nil
            }
            let clock = Task { @MainActor in
                try? await Task.sleep(for: limit)
                end(false)
            }
            Task { @MainActor in
                await work()
                clock.cancel()
                end(true)
            }
        }
    }

    // MARK: Texts

    /// For the user. What a provider says itself is English, for logs.
    static func message(_ error: any Error) -> String {
        if let error = error as? FileSystemError { return RemoteErrorText.message(for: error, quoting: false) }
        return error.localizedDescription
    }
}

extension FileOpsCoordinator {
    var remoteEditing: RemoteEditing? { ownRemoteEditing ?? .current }
}

extension LocationAwareView {
    /// Opens files of a server: the double click, Return, Open and Open With of the three views
    func openOnServer(_ items: [FileItem], with app: URL? = nil) {
        if let reason = RemoteGate.openingRefusal(of: items, isReachable: model.isServerReachable) {
            return RemoteGate.say(reason, in: view.window)
        }
        coordinator?.remoteEditing?.open(items.map(\.location), with: app)
    }
}
