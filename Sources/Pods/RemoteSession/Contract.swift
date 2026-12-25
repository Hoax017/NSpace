import Foundation
import NSpaceContracts

// RemoteSession pod's sole public contract surface (Axiom 3): one connection as the panes see it.
// `RemoteSession` wraps a provider and is a provider itself, so whatever runs on top does not know the difference. It adds:
// - repeated reads and listings after a passing failure. A change is never repeated: its answer may be all that was lost.
// - a cache of listings, in memory. It is for the eyes only: `list` and `stat` always ask the server.
// - `updates(of:)`, which keeps the listing of a visible folder current, by the server's own notices or by asking again.
// - the state of the connection, and attempts to reconnect for as long as a folder is being shown.
// - `close`, after which nothing reaches the server through it: for a connection that was edited or let go of.
// Design: docs/design/virtual-file-system.md, 3.4 and 3.8.

public enum SessionState: Sendable, Equatable {
    /// Nothing was asked yet, or the user disconnected
    case idle
    case online
    /// The server cannot be reached, or waits for the user: to sign in, or to accept a key
    case offline(FileSystemError.Code)
    /// A test request is on its way
    case reconnecting

    /// Trying again by itself would not help, and a wrong password sent again and again can lock the account
    public static let needsUser: Set<FileSystemError.Code> = [.authenticationRequired, .authenticationFailed, .untrustedServer]

    /// Only the user can bring the server back: by signing in, or by accepting a key
    public var waitsForUser: Bool { if case .offline(let code) = self { Self.needsUser.contains(code) } else { false } }
}

/// The contents of a folder, as they were at one moment
public struct RemoteListing: Sendable, Equatable {
    public let folder: FileLocation
    public let entries: [FileEntry]
    /// Items left out because their name is unsafe. The user is told how many.
    public let unsafeNames: Int
    /// What the provider can do here, for menus
    public let capabilities: ProviderCapabilities?
    /// When the server was asked
    public let readAt: ContinuousClock.Instant
    /// Changes only when the contents do, so a view knows whether it has anything to draw again
    public let revision: Int
    /// How long it counts as current. nil while the server reports changes by itself.
    public internal(set) var freshFor: Duration?

    public func age(at now: ContinuousClock.Instant) -> Duration { max(.zero, now - readAt) }

    /// Whether to show it without its age
    public func isFresh(at now: ContinuousClock.Instant, in state: SessionState) -> Bool {
        state == .online && (freshFor.map { age(at: now) <= $0 } ?? true)
    }
}

/// What a pane shows for a folder. The last listing stays when a later attempt fails.
public struct FolderStatus: Sendable, Equatable {
    public let listing: RemoteListing?
    /// Why the last attempt failed. nil when it did not.
    public let failure: FileSystemError.Code?
    /// What the server or the provider said about it: data to show, as in `FileSystemError`
    public let detail: String?

    init(listing: RemoteListing?, failure: FileSystemError.Code? = nil, detail: String? = nil) {
        self.listing = listing
        self.failure = failure
        self.detail = detail
    }
}

public struct SessionPolicy: Sendable {
    /// Entries kept over all cached listings. The least recently used listing goes first.
    public var maxCachedEntries = 100_000
    /// A listing longer than this is refused: a server could go on for ever
    public var maxListingEntries = 1_000_000
    public var maxRepeats = 3
    /// Doubles with every repeat, and is shortened at random so that many clients do not come back at once
    public var firstDelay: Duration = .milliseconds(500)
    /// Also the longest wait a server can ask for. Above it the error is reported instead.
    public var maxDelay: Duration = .seconds(30)
    /// How long a listing counts as current when the provider names no interval
    public var freshFor: Duration = .seconds(30)
    /// Between two listings of one folder, however many changes come in
    public var refreshGap: Duration = .seconds(1)
    /// Before notices are asked for again after they stopped
    public var watchRetry: Duration = .seconds(30)
    public var firstReconnect: Duration = .seconds(2)
    public var maxReconnect: Duration = .seconds(300)

    public init() {}
}

/// Time and chance, injected so that tests do not wait
public struct SessionClock: Sendable {
    public var now: @Sendable () -> ContinuousClock.Instant
    /// Ends early with `CancellationError` when the task is cancelled
    public var sleep: @Sendable (Duration) async throws -> Void
    /// From 0 up to 1
    public var random: @Sendable () -> Double

    public init(now: @escaping @Sendable () -> ContinuousClock.Instant, sleep: @escaping @Sendable (Duration) async throws -> Void,
                random: @escaping @Sendable () -> Double) {
        self.now = now
        self.sleep = sleep
        self.random = random
    }

    public static let system = SessionClock(now: { ContinuousClock.now }, sleep: { try await Task.sleep(for: $0) },
                                            random: { Double.random(in: 0..<1) })
}
