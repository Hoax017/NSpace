import AppKit
import NSpaceContracts
import RemoteSession

/// File systems that can tell which servers are open, without opening one
protocol OpenSessionFinding {
    @MainActor func openSession(for location: FileLocation) -> RemoteSession?
}

/// What a pane says about the server behind its list. nil in the pane's status bar means a current list and a working server.
struct ServerStatus: Equatable {
    /// "Offline · Updated 5 minutes ago"
    let text: String
    /// The reason in full, for the tooltip and VoiceOver
    let explanation: String?
    /// The list can no longer be kept current, rather than only being a little old
    let isWarning: Bool
    /// The title of the button that asks the server again
    let action: String?
}

/// One folder of a server on screen: its last known contents, their age, and the state of the connection. A pane has one for
/// its folder, and so has each column. It asks the server only between `start` and `stop`, so whoever is not visible stops it.
@MainActor
final class ServerFolder {
    let location: FileLocation
    /// Other contents to draw, or none any more: see `listing` and `problem`
    var onContents: () -> Void = {}
    /// The age or the connection changed, and the contents did not
    var onStatus: () -> Void = {}

    private(set) var listing: RemoteListing?
    private(set) var state: SessionState = .idle
    /// Asked, and no answer yet
    private(set) var isWaiting = true
    /// Why the last attempt failed
    private var failure: (any Error)?
    /// Only the user can ask again: after a sign-in or a warning was refused, or the connection was let go of
    private var rests = false

    private let fileSystems: any FileSystemResolving
    private var session: RemoteSession?
    /// Of the last session, so that the age goes on after it ended
    private var clock = SessionClock.system
    /// Of `listing`. nil for one of an earlier session, whose numbers mean nothing in this one.
    private var revision: Int?
    /// Of the last list before the server said that the folder is gone, or not for this user
    private var refused: Int?
    private var isStarted = false
    private var askedAt: ContinuousClock.Instant?
    private var answers = 0
    private var opening: Task<Void, Never>?
    private var states: Task<Void, Never>?
    private var updates: Task<Void, Never>?
    private var aging: Task<Void, Never>?
    /// Set once in init; only deinit reads it again
    private nonisolated(unsafe) var observer: (any NSObjectProtocol)?

    init(location: FileLocation, fileSystems: any FileSystemResolving) {
        self.location = location
        self.fileSystems = fileSystems
        // Another pane may have opened the connection again
        observer = NotificationCenter.default.addObserver(forName: .nspaceConnectionsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.adoptOpenSession() }
        }
    }

    deinit {
        for task in [opening, states, updates, aging] { task?.cancel() }
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Whether an answer can come at once, so that the caller need not empty the view first
    var isOpen: Bool { openSession != nil }
    private var openSession: RemoteSession? { (fileSystems as? any OpenSessionFinding)?.openSession(for: location) }

    /// Why there is nothing to show. nil while the last known contents are on screen, however old.
    var problem: String? { listing == nil ? failure.map { readProblem($0, at: location) } : nil }

    // MARK: Asking

    func start() {
        guard !isStarted else { return }
        isStarted = true
        if let open = openSession, open !== session { return attach(open) }
        if let session { watchState(of: session) }
        if rests { return showAge() }
        ask()
    }

    /// Nothing is asked, and no timer runs, until `start`
    func stop() {
        isStarted = false
        for task in [opening, states, updates, aging] { task?.cancel() }
        (opening, states, updates, aging) = (nil, nil, nil, nil)
    }

    /// The user asks: a new list, on a new connection unless the present one works
    func refresh() {
        guard isStarted else {
            rests = false       // Asked as soon as it can be seen
            return
        }
        if !isWaiting { ask() }
    }

    private func ask() {
        rests = false
        isWaiting = true
        askedAt = clock.now()
        onStatus()
        opening = Task { [weak self, fileSystems, location, answers] in
            do {
                // Asked for each time: the connection may have been edited, and then has a new session
                let provider = try await fileSystems.provider(for: location)
                guard let self, !Task.isCancelled else { return }
                // The app hands out sessions. A plain provider gets one of its own, so that there is one way to show a folder.
                let found = provider as? RemoteSession
                if let session = found ?? self.session, session === self.session, self.updates != nil {
                    await Self.askAgain(session, location)
                    guard !Task.isCancelled else { return }
                    self.opening = nil
                    // Online, the list itself is the answer, and it may still be on its way
                    if self.answers > answers || self.state != .online { self.isWaiting = false }
                    self.onStatus()
                    self.showAge()
                } else {
                    self.opening = nil
                    self.attach(found ?? self.session ?? RemoteSession(provider, root: Self.root(of: location)))
                }
            } catch is CancellationError {
                guard let self, !Task.isCancelled else { return }
                self.opening = nil
                self.rest(because: FileSystemError(.offline))
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.opening = nil
                self.rest(because: error)
            }
        }
    }

    /// The answer arrives as an update, a failure included
    private nonisolated static func askAgain(_ session: RemoteSession, _ folder: FileLocation) async {
        if await session.state == .online { _ = try? await session.refresh(folder) } else { await session.reconnect() }
    }

    private static func root(of location: FileLocation) -> FileLocation {
        location.remote.map { .remote(RemoteLocation(connection: $0.connection)) } ?? location
    }

    private func adoptOpenSession() {
        guard isStarted, let open = openSession, open !== session else { return }
        opening?.cancel()
        opening = nil
        attach(open)
    }

    // MARK: Following

    private func attach(_ new: RemoteSession) {
        if new !== session { (revision, refused) = (nil, nil) }
        session = new
        clock = new.clock
        rests = false
        watchState(of: new)
        follow(new)
    }

    private func watchState(of session: RemoteSession) {
        states?.cancel()
        states = Task { [weak self] in
            for await state in await session.states() {
                guard let self, self.session === session, !Task.isCancelled else { return }
                self.show(state)
            }
            guard let self, self.session === session, !Task.isCancelled else { return }
            self.end()
        }
    }

    private func follow(_ session: RemoteSession) {
        updates?.cancel()
        isWaiting = true
        askedAt = clock.now()
        updates = Task { [weak self, location] in
            if await session.cachedListing(of: location) == nil {
                guard let self, self.session === session, !Task.isCancelled else { return }
                self.showNothingYet()
            }
            for await status in await session.updates(of: location) {
                guard let self, self.session === session, !Task.isCancelled else { return }
                self.show(status)
            }
        }
    }

    /// The connection was let go of. What is on screen stays.
    private func end() {
        session = nil
        updates?.cancel()
        updates = nil
        state = .idle
        isWaiting = opening != nil
        rests = opening == nil
        if listing == nil, failure == nil { failure = FileSystemError(.offline) }
        listing == nil ? onContents() : onStatus()
        showAge()
    }

    private func rest(because error: any Error) {
        rests = true
        isWaiting = false
        failure = error
        listing == nil ? onContents() : onStatus()
        showAge()
    }

    private func show(_ new: SessionState) {
        guard new != state else { return }
        state = new
        // Idle after anything else: the connection was let go of, and the end of the stream may never be seen by a pane that is hidden now
        if new.waitsForUser || new == .idle { rests = true }
        if new == .online, rests || updates == nil, let session {
            rests = false
            if updates == nil { follow(session) }
        }
        onStatus()
        showAge()
    }

    private func showNothingYet() {
        guard listing == nil else { return }
        failure = nil
        onContents()
    }

    private func show(_ status: FolderStatus) {
        failure = status.failure.map { FileSystemError($0, at: location, detail: status.detail) }
        // The server answered that there is no such folder, or that it is not for this user: the old list would be a lie
        let isRefused = status.failure.map(Self.endsListing) ?? false
        if isRefused { refused = status.listing?.revision ?? revision ?? refused }
        // The session still has the list from before that answer, and a failure since then does not bring it back
        let known = isRefused || status.failure != nil && status.listing?.revision == refused ? nil : status.listing
        let isOther = isRefused || known.map { $0.revision != revision } ?? (listing == nil)
        listing = isRefused ? nil : known ?? listing
        if isOther { revision = listing?.revision }
        if status.failure == nil { refused = nil }
        answers += 1
        if let listing, failure == nil, !isCurrent(listing), let askedAt, listing.readAt < askedAt {} else { isWaiting = false }
        isOther ? onContents() : onStatus()
        showAge()
    }

    /// Failures that say something about the folder, and not about the way to it
    private static func endsListing(_ code: FileSystemError.Code) -> Bool {
        switch code {
        case .offline, .timedOut, .interrupted, .throttled, .serverFailure, .cursorExpired,
             .authenticationRequired, .authenticationFailed, .untrustedServer: false
        default: true
        }
    }

    // MARK: What the pane says

    private var now: ContinuousClock.Instant { clock.now() }

    private func isCurrent(_ listing: RemoteListing) -> Bool { failure == nil && session != nil && listing.isFresh(at: now, in: state) }

    /// nil when the list is current
    var status: ServerStatus? {
        let word: String?
        var action: String? = L10n.t("remote.status.reconnect")
        var isWarning = true
        switch state {
        case .reconnecting: (word, action) = (L10n.t("remote.status.reconnecting"), nil)
        case .offline(let code) where code == .untrustedServer: word = L10n.t("remote.status.untrusted")
        case .offline where state.waitsForUser: word = L10n.t("remote.status.signedOut")
        case .offline: word = L10n.t("remote.status.offline")
        case .idle where isWaiting: (word, action, isWarning) = (L10n.t("remote.status.connecting"), nil, false)
        case .idle: word = L10n.t("remote.status.disconnected")
        case .online where failure != nil: (word, action) = (L10n.t("remote.status.failed"), L10n.t("remote.status.tryAgain"))
        case .online: (word, action, isWarning) = (nil, L10n.t("remote.status.tryAgain"), false)
        }
        let age = listing.flatMap { isCurrent($0) ? nil : Self.age($0.age(at: now)) }
        guard word != nil || age != nil else { return nil }
        let shown: (any Error)? = failure ?? { if case .offline(let code) = state { FileSystemError(code) } else { nil } }()
        return ServerStatus(text: [word, age].compactMap { $0 }.joined(separator: " · "),
                            explanation: isWarning ? shown.map { readProblem($0, at: location) } : nil,
                            isWarning: isWarning, action: isWaiting ? nil : action)
    }

    /// Whether a command that needs the server has a chance
    var isReachable: Bool {
        switch state {
        case .offline, .reconnecting: false
        case .idle, .online: true
        }
    }

    static func age(_ age: Duration) -> String {
        guard age >= .seconds(60) else { return L10n.t("remote.status.updatedNow") }
        return L10n.f("remote.status.updated", relative.localizedString(fromTimeInterval: -TimeInterval(age.components.seconds)))
    }

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    /// Until the text of the age changes: a minute, then an hour. Nothing runs for a list that is kept current.
    private func showAge() {
        aging?.cancel()
        aging = nil
        guard isStarted, let listing else { return }
        let age = listing.age(at: now)
        let next: Duration
        if isCurrent(listing) {
            guard let limit = listing.freshFor else { return }
            next = limit - age + .milliseconds(1)
        } else {
            let step: Int64 = age < .seconds(3600) ? 60 : 3600
            next = .seconds((age.components.seconds / step + 1) * step) - age
        }
        aging = Task { [weak self, clock] in
            do { try await clock.sleep(next) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.onStatus()
            self.showAge()
        }
    }
}
