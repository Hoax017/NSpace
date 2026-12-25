import Foundation
import NSpaceContracts

/// One connection, with its cache and its state. See Contract.swift.
public actor RemoteSession: FileSystemProvider {
    /// A visible folder: whoever shows it, and the task that keeps it current
    private struct Follow {
        let id = UUID()
        var status: FolderStatus
        var followers: [UUID: AsyncStream<FolderStatus>.Continuation] = [:]
        var task: Task<Void, Never>?
        /// The server reports changes of this folder by itself
        var watch: Task<Void, Never>?
        var timer: Task<Void, Never>?
        /// Something happened since the last listing began
        var isDue = false
        var waiting: CheckedContinuation<Void, Never>?
    }

    private struct PageKey: Hashable {
        let folder: FileLocation
        let cursor: ListCursor
    }

    private static let unreachable: Set<FileSystemError.Code> = [.offline, .timedOut, .interrupted]
    private static let needsUser = SessionState.needsUser
    /// These answers show that what the cache says is out of date
    private static let provesStale: Set<FileSystemError.Code> = [.notFound, .alreadyExists, .changed, .folderNotEmpty, .wrongKind, .ambiguousName]

    private let base: any FileSystemProvider
    private let root: FileLocation
    private let policy: SessionPolicy
    /// The time that `RemoteListing.readAt` is told in
    public nonisolated let clock: SessionClock

    public private(set) var state: SessionState = .idle
    private var wasOnline = false
    private var observers: [UUID: AsyncStream<SessionState>.Continuation] = [:]
    private var cache: ListingCache
    private var known: [FileLocation: ProviderCapabilities] = [:]
    private var revisions = 0
    /// Listings whose next page is on its way
    private var loading: [UUID: PartialListing] = [:]
    /// Listings whose caller has not asked for the next page yet
    private var partials: [PageKey: PartialListing] = [:]
    private var follows: [FileLocation: Follow] = [:]
    private var reconnecting: (id: UUID, task: Task<Void, Never>)?
    /// The attempt the user asked for. One for all panes: a second one would cut the line the first is waiting on.
    private var asked: Task<SessionState, Never>?
    private var isClosed = false

    /// `root` is what a test request looks at: the root of the connection
    public init(_ base: any FileSystemProvider, root: FileLocation, policy: SessionPolicy = SessionPolicy(),
                clock: SessionClock = .system) {
        self.base = base
        self.root = root
        self.policy = policy
        self.clock = clock
        cache = ListingCache(limit: policy.maxCachedEntries)
    }

    // MARK: For the panes

    /// The state now, and every change of it
    public func states() -> AsyncStream<SessionState> {
        let (stream, continuation) = AsyncStream.makeStream(of: SessionState.self, bufferingPolicy: .bufferingNewest(1))
        continuation.yield(state)
        guard !isClosed else {
            continuation.finish()
            return stream
        }
        let key = UUID()
        observers[key] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(key) } }
        return stream
    }

    private func removeObserver(_ key: UUID) { observers[key] = nil }

    /// The last known contents, without asking the server. Never decide on a change by this.
    public func cachedListing(of folder: FileLocation) -> RemoteListing? { cache.listing(of: folder).map(current) }

    /// A listing the server keeps current by its own notices does not age
    private func current(_ listing: RemoteListing) -> RemoteListing {
        var listing = listing
        listing.freshFor = follows[listing.folder]?.watch == nil ? freshFor(listing.capabilities) : nil
        return listing
    }

    private func freshFor(_ capabilities: ProviderCapabilities?) -> Duration {
        guard case .poll(let interval) = capabilities?.changes else { return policy.freshFor }
        // Asked every `interval`: it must not look old just before the next answer
        return max(policy.freshFor, interval * 2)
    }

    public func cachedCapabilities(at location: FileLocation) -> ProviderCapabilities? { known[location] }

    /// Reads the whole folder from the server, and shows it to whoever follows it
    @discardableResult
    public func refresh(_ folder: FileLocation) async throws -> RemoteListing {
        do {
            _ = try await capabilities(at: folder)
            let listing: RemoteListing
            do {
                listing = try await readAll(folder)
            } catch let error as FileSystemError where error.code == .cursorExpired {
                listing = try await readAll(folder)
            }
            publish(folder, FolderStatus(listing: listing))
            return current(listing)
        } catch let error as FileSystemError {
            publish(folder, FolderStatus(listing: follows[folder]?.status.listing, failure: error.code, detail: error.detail))
            throw error
        }
    }

    private func publish(_ folder: FileLocation, _ status: FolderStatus) {
        guard follows[folder] != nil else { return }
        let status = FolderStatus(listing: status.listing.map(current), failure: status.failure, detail: status.detail)
        follows[folder]!.status = status
        for follower in follows[folder]!.followers.values { follower.yield(status) }
    }

    /// The contents of a folder on screen: the last known ones at once, then every change. The server is asked regularly
    /// for as long as someone reads the stream, so a pane that is hidden has to let go of it.
    public func updates(of folder: FileLocation) -> AsyncStream<FolderStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: FolderStatus.self, bufferingPolicy: .bufferingNewest(1))
        guard !isClosed else {
            continuation.finish()
            return stream
        }
        let key = UUID()
        continuation.onTermination = { [weak self] _ in Task { await self?.unfollow(folder, key) } }
        var follow = follows[folder] ?? Follow(status: FolderStatus(listing: cachedListing(of: folder)))
        follow.followers[key] = continuation
        if follow.status.listing != nil || follow.status.failure != nil { continuation.yield(follow.status) }
        let isShared = follow.task != nil
        if !isShared { follow.task = Task { [id = follow.id] in await keepCurrent(folder, id) } }
        follows[folder] = follow
        // Someone looks again at a folder that is asked for by the user only
        if isShared, state == .online, follow.status.listing?.isFresh(at: clock.now(), in: state) == false { wake(folder) }
        startReconnecting()
        return stream
    }

    /// The user asks: now, on a new connection unless the present one works
    @discardableResult
    public func reconnect() async -> SessionState {
        guard !isClosed else { return .idle }
        if let asked { return await asked.value }
        let task = Task {
            if state != .online { await base.disconnect() }
            if !isClosed { _ = await probe() }
            asked = nil
            return state
        }
        asked = task
        return await task.value
    }

    /// Lets go of the server. What is on screen stays there, and is not kept current until something is asked again.
    public func disconnect() async {
        stopReconnecting()
        known = [:]
        setState(.idle)
        await base.disconnect()
    }

    /// Ends the session for good: every stream finishes, and nothing asks the server again, not even what was on its way.
    /// For a connection that was edited or let go of, whose next use makes a new session.
    public func close() async {
        guard !isClosed else { return }
        stopReconnecting()
        setState(.idle)
        isClosed = true
        let gone = follows
        follows = [:]
        for follow in gone.values {
            for task in [follow.task, follow.watch, follow.timer] { task?.cancel() }
            follow.waiting?.resume()
            follow.followers.values.forEach { $0.finish() }
        }
        observers.values.forEach { $0.finish() }
        observers = [:]
        forget { _ in true }
        known = [:]
        await base.disconnect()
    }

    // MARK: State of the connection

    private func setState(_ new: SessionState) {
        guard new != state, !isClosed else { return }
        state = new
        for observer in observers.values { observer.yield(new) }
    }

    /// The server answered. After a break nothing that was known before can be trusted.
    private func reached() {
        guard state != .online, !isClosed else { return }
        setState(.online)
        stopReconnecting()
        // A listing that is waiting for its first page will only hold what the server says from now on
        if wasOnline { forget(keepingUnstarted: true) { _ in true } }
        // The first contact ends a wait too: a folder that failed until now has no other way to learn of it
        for (folder, follow) in follows where follow.status.failure != nil { wake(folder) }
        wasOnline = true
    }

    private func failed(_ error: FileSystemError) {
        guard !isClosed else { return }
        if Self.unreachable.contains(error.code) || Self.needsUser.contains(error.code) {
            setState(.offline(error.code))
            startReconnecting()
        } else if Self.provesStale.contains(error.code) || error.code == .permissionDenied {
            reached()
        }
    }

    /// One harmless request, to learn whether the server is there. Returns how long the server asks to wait, if it does.
    private func probe() async -> Duration? {
        setState(.reconnecting)
        do {
            _ = try await base.stat(root)
            reached()
        } catch let error as FileSystemError {
            if error.errorClass == .transient || Self.needsUser.contains(error.code) {
                // Another request may have got through in the meantime
                if state == .reconnecting { setState(.offline(error.code)) }
                return error.retryAfter
            }
            reached()
        } catch {
            if state == .reconnecting { setState(.offline(.offline)) }
        }
        return nil
    }

    private var shouldReconnect: Bool {
        guard !follows.isEmpty else { return false }
        switch state {
        case .offline(let reason): return !Self.needsUser.contains(reason)
        case .reconnecting: return true
        case .idle, .online: return false
        }
    }

    /// Only while a folder is on screen: otherwise nobody would see the result, and the next request finds out anyway
    private func startReconnecting() {
        guard reconnecting == nil, shouldReconnect else { return }
        let id = UUID()
        reconnecting = (id, Task {
            var delay = policy.firstReconnect, asked: Duration?
            while shouldReconnect, !Task.isCancelled {
                do { try await clock.sleep(max(jittered(delay), asked ?? .zero)) } catch { break }
                guard shouldReconnect else { break }
                asked = await probe()
                delay = min(delay * 2, policy.maxReconnect)
            }
            if reconnecting?.id == id { reconnecting = nil }
        })
    }

    private func stopReconnecting() {
        reconnecting?.task.cancel()
        reconnecting = nil
    }

    // MARK: Repeating

    private func jittered(_ delay: Duration) -> Duration { delay * (0.5 + clock.random() / 2) }

    /// How long to wait before a read is repeated, or nil when it must not be
    fileprivate func delay(after error: FileSystemError, repeats: Int) -> Duration? {
        guard !isClosed, repeats < policy.maxRepeats, case .repeatRequest(let asked) = error.retryAdvice else { return nil }
        // Offline is known already: each pane would wait through every repeat for nothing
        switch state {
        case .offline, .reconnecting: return nil
        // Nothing ever answered, and the user has waited the whole time limit already
        case .idle where error.code == .timedOut: return nil
        case .idle, .online: break
        }
        if let asked, asked > policy.maxDelay { return nil }
        let backoff = jittered(min(policy.firstDelay * (1 << min(repeats, 16)), policy.maxDelay))
        return max(backoff, asked ?? .zero)
    }

    /// A request that changes nothing
    fileprivate func repeating<T: Sendable>(from count: Int = 0, _ request: @Sendable () async throws -> T) async throws -> T {
        var repeats = count
        while true {
            do {
                return try await once(request)
            } catch let error as FileSystemError {
                guard let delay = delay(after: error, repeats: repeats) else {
                    failed(error)
                    throw error
                }
                repeats += 1
                try await clock.sleep(delay)
            }
        }
    }

    private func once<T: Sendable>(_ request: @Sendable () async throws -> T) async throws -> T {
        guard !isClosed else { throw FileSystemError(.offline) }
        let result = try await request()
        reached()
        return result
    }

    /// A request that must not be sent twice. When the answer shows that the cache is wrong, or never came, the items are forgotten.
    private func sending<T: Sendable>(_ items: [FileLocation], _ request: @Sendable () async throws -> T) async throws -> T {
        do {
            return try await once(request)
        } catch let error as FileSystemError {
            if error.effect == .unknown || Self.provesStale.contains(error.code) { changed(items) }
            failed(error)
            throw error
        } catch {
            changed(items)
            throw error
        }
    }

    /// A request that changes the items
    fileprivate func changing<T: Sendable>(_ items: FileLocation..., request: @Sendable () async throws -> T) async throws -> T {
        let result = try await sending(items, request)
        changed(items)
        return result
    }

    // MARK: Cache

    private func changed(_ items: [FileLocation]) {
        forget { folder in
            let realFolders = known[folder]?.supports(.realFolders) ?? false
            return items.contains { Reach.touches($0, folder, realFolders: realFolders) }
        }
    }

    private func forget(keepingUnstarted: Bool = false, where isStale: (FileLocation) -> Bool) {
        cache.remove(where: isStale)
        partials = partials.filter { !isStale($0.key.folder) }
        for (id, partial) in loading where isStale(partial.folder) && !(keepingUnstarted && partial.pages == 0) {
            loading[id]!.isSpoiled = true
        }
        for folder in follows.keys where isStale(folder) { wake(folder) }
    }

    private func listing(_ partial: PartialListing) -> RemoteListing {
        let folder = partial.folder
        let earlier = cache.listing(of: folder) ?? follows[folder]?.status.listing
        let isSame = earlier.map { $0.unsafeNames == partial.unsafeNames && Self.sameItems($0.entries, partial.entries) } ?? false
        if !isSame { revisions += 1 }
        return RemoteListing(folder: folder, entries: partial.entries, unsafeNames: partial.unsafeNames, capabilities: known[folder],
                             readAt: partial.startedAt, revision: isSame ? earlier!.revision : revisions, freshFor: freshFor(known[folder]))
    }

    /// A server may send the same items in another order
    private static func sameItems(_ a: [FileEntry], _ b: [FileEntry]) -> Bool {
        a == b || a.count == b.count && Set(a) == Set(b)
    }

    private func readAll(_ folder: FileLocation) async throws -> RemoteListing {
        var whole = PartialListing(folder: folder, startedAt: clock.now())
        var cursor: ListCursor?
        repeat {
            try Task.checkCancellation()
            let page = try await list(folder, after: cursor)
            whole.entries += page.entries
            whole.unsafeNames += page.unsafeNames
            // The cursor does not advance, or the folder has no end
            guard page.next == nil || page.next != cursor, whole.entries.count <= policy.maxListingEntries else {
                throw FileSystemError(.serverFailure, at: folder)
            }
            cursor = page.next
        } while cursor != nil
        // `list` kept it, unless something changed meanwhile
        return cache.listing(of: folder) ?? listing(whole)
    }

    // MARK: Visible folders

    private func unfollow(_ folder: FileLocation, _ key: UUID) {
        guard follows[folder]?.followers.removeValue(forKey: key) != nil, follows[folder]!.followers.isEmpty else { return }
        let follow = follows.removeValue(forKey: folder)!
        for task in [follow.task, follow.watch, follow.timer] { task?.cancel() }
        follow.waiting?.resume()
        if follows.isEmpty { stopReconnecting() }
    }

    private func wake(_ folder: FileLocation) {
        follows[folder]?.isDue = true
        follows[folder]?.waiting?.resume()
        follows[folder]?.waiting = nil
    }

    private func keepCurrent(_ folder: FileLocation, _ id: UUID) async {
        while follows[folder]?.id == id, !Task.isCancelled {
            follows[folder]!.timer?.cancel()
            follows[folder]!.isDue = false
            // Before listing, or a change made in between would be missed
            await watchIfPossible(folder, id)
            do {
                try await refresh(folder)
            } catch is FileSystemError {
                // Published by `refresh`. The timer or the reconnection brings us back.
            } catch {
                return
            }
            guard follows[folder]?.id == id else { return }
            let finished = clock.now()
            setTimer(folder, id)
            await waitUntilDue(folder, id)
            // Many changes in a row, as during a transfer, make one listing and not one each
            let left = policy.refreshGap - (clock.now() - finished)
            if left > .zero { do { try await clock.sleep(left) } catch { return } }
        }
    }

    private func waitUntilDue(_ folder: FileLocation, _ id: UUID) async {
        guard let follow = follows[folder], follow.id == id, !follow.isDue else { return }
        await withCheckedContinuation { follows[folder]!.waiting = $0 }
    }

    /// Asks again after a while, unless the server reports changes by itself or only the user decides
    private func setTimer(_ folder: FileLocation, _ id: UUID) {
        guard state == .online, follows[folder]?.watch == nil else { return }
        let interval: Duration
        switch known[folder]?.changes {
        case .poll(let minimum): interval = max(minimum, policy.refreshGap)
        case .push, nil: interval = policy.watchRetry
        case .manual: return
        }
        follows[folder]!.timer = Task {
            do { try await clock.sleep(interval) } catch { return }
            // While offline the folder waits for the connection to come back
            if state == .online, follows[folder]?.id == id { wake(folder) }
        }
    }

    private func watchIfPossible(_ folder: FileLocation, _ id: UUID) async {
        guard follows[folder]?.watch == nil else { return }
        // A failure shows in the listing that follows, and the timer brings us back here
        guard let capabilities = try? await capabilities(at: folder), capabilities.changes == .push,
              let changes = try? await watch(folder), follows[folder]?.id == id else { return }
        follows[folder]!.watch = Task {
            do {
                for try await change in changes {
                    if change == .mayHaveMissed { forget { Reach.isInside($0, folder) } } else { forget { $0 == folder } }
                }
            } catch {}
            guard follows[folder]?.id == id, !Task.isCancelled else { return }
            follows[folder]!.watch = nil
            publish(folder, follows[folder]!.status)
            setTimer(folder, id)
        }
    }

    // MARK: Provider

    public func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        try Task.checkCancellation()
        if let capabilities = known[location] { return capabilities }
        let base = base
        let capabilities = try await repeating { try await base.capabilities(at: location) }
        if known.count >= 1000 { known = [:] }
        known[location] = capabilities
        return capabilities
    }

    /// Always from the server. A folder read to its last page is kept for `cachedListing`.
    public func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage {
        let id = UUID(), base = base
        if let cursor {
            loading[id] = partials.removeValue(forKey: PageKey(folder: folder, cursor: cursor))
        } else {
            loading[id] = PartialListing(folder: folder, startedAt: clock.now())
        }
        defer { loading[id] = nil }
        let page = try await repeating { try await base.list(folder, after: cursor) }
        guard var partial = loading[id], !partial.isSpoiled else { return page }
        partial.entries += page.entries
        partial.unsafeNames += page.unsafeNames
        partial.pages += 1
        if let next = page.next {
            // Callers that stop half-way leave theirs behind
            if partials.count >= 16 { partials = [:] }
            if partial.entries.count <= policy.maxCachedEntries { partials[PageKey(folder: folder, cursor: next)] = partial }
        } else {
            cache.store(listing(partial))
        }
        return page
    }

    public func stat(_ location: FileLocation) async throws -> FileEntry {
        let base = base
        return try await repeating { try await base.stat(location) }
    }

    public func locate(_ path: String, from root: FileLocation) async throws -> FileLocation {
        let base = base
        return try await repeating { try await base.locate(path, from: root) }
    }

    public func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        let base = base
        let reader = try await repeating { try await base.read(file, range: range, expecting: version) }
        return SessionReader(session: self, reader: reader, range: range)
    }

    /// Opens the rest of a file whose reading broke off. Only when that surely continues the same content.
    fileprivate func reopen(_ entry: FileEntry, at range: ByteRange, repeats: Int) async throws -> any FileReader {
        let base = base
        return try await repeating(from: repeats) { try await base.read(entry.location, range: range, expecting: entry.version) }
    }

    fileprivate func canContinue(_ entry: FileEntry) async -> Bool {
        guard entry.version?.strength == .strong else { return false }
        return (try? await capabilities(at: entry.location))?.supports(.rangedRead) ?? false
    }

    fileprivate func readFailed(_ error: FileSystemError) { failed(error) }

    fileprivate func wait(_ delay: Duration) async throws { try await clock.sleep(delay) }

    public func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter {
        let base = base
        return SessionWriter(session: self, writer: try await sending([file]) { try await base.write(file, options: options) }, file: file)
    }

    public func createFolder(_ folder: FileLocation) async throws -> FileEntry {
        let base = base
        return try await changing(folder) { try await base.createFolder(folder) }
    }

    public func createSymlink(_ link: FileLocation, target: String) async throws -> FileEntry {
        let base = base
        return try await changing(link) { try await base.createSymlink(link, target: target) }
    }

    public func setModificationDate(_ date: Date, of item: FileLocation) async throws -> FileEntry {
        let base = base
        return try await changing(item) { try await base.setModificationDate(date, of: item) }
    }

    public func move(_ item: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        let base = base
        return try await changing(item, target) { try await base.move(item, to: target, disposition: disposition) }
    }

    public func copy(_ file: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        let base = base
        return try await changing(target) { try await base.copy(file, to: target, disposition: disposition) }
    }

    public func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        let base = base
        try await changing(item) { try await base.delete(item, recursively: recursively, expecting: version) }
    }

    public func trash(_ item: FileLocation) async throws -> TrashedEntry {
        let base = base
        return try await changing(item) { try await base.trash(item) }
    }

    public func restore(_ item: TrashedEntry) async throws -> FileEntry {
        let base = base
        return try await changing(item.original) { try await base.restore(item) }
    }

    public func watch(_ folder: FileLocation) async throws -> AsyncThrowingStream<FolderChange, any Error> {
        let base = base
        return try await repeating { try await base.watch(folder) }
    }

    public func space(at location: FileLocation) async throws -> StorageSpace? {
        let base = base
        return try await repeating { try await base.space(at: location) }
    }
}

/// Goes on where a broken read stopped, as long as the file is provably the same
private actor SessionReader: FileReader {
    nonisolated let entry: FileEntry
    private let session: RemoteSession
    private var reader: any FileReader
    private let range: ByteRange
    private var done: Int64 = 0
    private var isClosed = false

    init(session: RemoteSession, reader: any FileReader, range: ByteRange) {
        self.session = session
        self.reader = reader
        self.range = range
        entry = reader.entry
    }

    func read(upTo count: Int) async throws -> Data? {
        var repeats = 0
        while true {
            do {
                let data = try await reader.read(upTo: count)
                done += Int64(data?.count ?? 0)
                return data
            } catch let error as FileSystemError {
                guard !isClosed, let delay = await session.delay(after: error, repeats: repeats), await session.canContinue(entry) else {
                    await session.readFailed(error)
                    throw error
                }
                repeats += 1
                await reader.close()
                try await session.wait(delay)
                let rest = ByteRange(offset: range.offset + done, length: range.length.map { $0 - done })
                reader = try await session.reopen(entry, at: rest, repeats: repeats)
                // Closed while the new one was being opened
                if isClosed { await reader.close() }
            }
        }
    }

    func close() async {
        isClosed = true
        await reader.close()
    }
}

private struct SessionWriter: FileWriter {
    let session: RemoteSession
    let writer: any FileWriter
    let file: FileLocation

    func write(_ data: Data) async throws {
        do {
            try await writer.write(data)
        } catch let error as FileSystemError {
            await session.readFailed(error)
            throw error
        }
    }

    func commit() async throws -> FileEntry {
        try await session.changing(file) { try await writer.commit() }
    }

    func abort() async throws { try await writer.abort() }
}
