import Foundation
import NSpaceContracts

// RemoteTransfer pod's sole public contract surface (Axiom 3): copies and moves items between two file systems when at
// least one is not this Mac. Two local places keep using the Transfer pod. See docs/design/virtual-file-system.md.
//
// What it promises:
// - A file shows under its final name only once it is complete. That is the provider's staging, checked here.
// - A move deletes an original only after its copy is confirmed, only if it is still the version that was copied,
//   and only once everything in the same source was copied.
//   A file the server moves by itself changes place in one step, so it does not wait for the others.
// - Nothing is replaced unless the user chose Replace, or Merge for a file of exactly the same name.
// - A change whose answer was lost is looked at, never repeated.

public struct RemoteTransferRequest: Sendable {
    public enum Mode: Sendable { case copy, move }

    public let mode: Mode
    public let sources: [FileLocation]
    /// The folder that receives them
    public let destination: FileLocation
    /// Another name for a single source. Ignored with several.
    public let newName: RemoteName?

    public init(mode: Mode, sources: [FileLocation], destination: FileLocation, newName: RemoteName? = nil) {
        self.mode = mode
        self.sources = sources
        self.destination = destination
        self.newName = newName
    }
}

/// Something only the user can decide. Every question comes before anything is sent.
public struct RemoteTransferQuestion: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        /// Both entries are given, so the panel reads no disk and no server. A nil size or date is unknown, not zero.
        case nameTaken(existing: FileEntry)
        /// Can be answered with `.rename` or `.skip`
        case nameRefused(NameRules.Problem)
    }

    public let source: FileEntry
    public let reason: Reason

    /// Only a file can take the place of a file
    public var canReplace: Bool {
        if case .nameTaken(let existing) = reason { source.kind == .file && existing.kind == .file } else { false }
    }

    public var canMerge: Bool {
        if case .nameTaken(let existing) = reason { source.kind == .folder && existing.kind == .folder } else { false }
    }
}

/// What the caller provides for one run
public struct RemoteTransferContext: Sendable {
    public let operationID: UUID
    public let report: @Sendable (NodeEvent) -> Void
    /// Answers by source location; a missing one means skip. nil cancels the whole operation.
    /// Can be called twice: for the chosen items, then for names inside folders.
    public let decide: @Sendable ([RemoteTransferQuestion]) async -> [FileLocation: ConflictDecision]?

    public init(operationID: UUID = UUID(), report: @escaping @Sendable (NodeEvent) -> Void,
                decide: @escaping @Sendable ([RemoteTransferQuestion]) async -> [FileLocation: ConflictDecision]?) {
        self.operationID = operationID
        self.report = report
        self.decide = decide
    }
}

/// One item that did not go as asked
public struct RemoteTransferFailure: Sendable {
    public enum Reason: Sendable {
        /// The app can translate it by `code`
        case fileSystem(FileSystemError)
        /// The answer was lost and looking did not settle it: the copy may be there, whole
        case unconfirmed
        /// The server stored another size than was sent
        case incompleteCopy
        /// The copy is complete, but the original could not be removed safely
        case originalKept(FileSystemError)
        /// A link that is absolute, leaves the copied folder, or that the target cannot hold
        case linkNotCopied
        /// Such as a Google document
        case noContent
        /// Items the provider left out, because their names are not safe
        case unsafeNames(Int)
        case nameRefused
        case nestedTooDeep
        /// Replace or Merge was chosen where it is not possible
        case cannotReplace
    }

    public let item: FileLocation
    /// Where it was going, so a retry is a new request for `item` to this folder. nil when that folder was not made.
    public let folder: FileLocation?
    public let reason: Reason

    public var errorClass: ErrorClass {
        switch reason {
        case .fileSystem(let error), .originalKept(let error): error.errorClass
        case .unconfirmed, .incompleteCopy: .transient
        default: .external
        }
    }

    public var message: String { failureMessage(name: item.displayName ?? "/", reason: reason) }
}

/// What really happened. It is returned after a failure or a cancellation too, so that nothing that landed is forgotten.
public struct RemoteTransferReceipt: Sendable {
    public enum Outcome: Sendable, Equatable {
        case complete
        /// A folder that lacks some of its items at the target
        case incomplete
        case notTransferred
        /// Skipped by the user, or moved to where it already is
        case skipped
    }

    public enum Original: Sendable, Equatable { case kept, partlyRemoved, removed }

    /// One for each source of the request
    public struct Item: Sendable {
        public let source: FileLocation
        public internal(set) var target: FileEntry?
        public internal(set) var outcome: Outcome
        public internal(set) var original: Original
    }

    public struct Moved: Sendable, Equatable {
        public let from: FileLocation
        public let to: FileEntry
    }

    public let id: UUID
    public internal(set) var items: [Item] = []
    /// New items made at the target, parents first, with the version the transfer left. Undoing a copy removes only these.
    public internal(set) var created: [FileEntry] = []
    /// Items whose original is gone, so this is where they are now: undo moves them back and never deletes them
    public internal(set) var moved: [Moved] = []
    /// Files that took the place of another one. This cannot be undone.
    public internal(set) var replaced: [FileEntry] = []
    public internal(set) var failures: [RemoteTransferFailure] = []
    /// Unfinished uploads that could not be removed from the server
    public internal(set) var leftovers: [FileLocation] = []
    public internal(set) var filesDone = 0
    public internal(set) var bytesDone: Int64 = 0
    /// The target cannot keep modification dates, so files show the time of the transfer
    public internal(set) var datesNotKept = false
    public internal(set) var wasCancelled = false
    /// Why the rest was not tried: offline, signed out, no space left, or a server that keeps failing
    public internal(set) var stoppedBy: FileSystemError?
    public internal(set) var duration: TimeInterval = 0

    init(id: UUID) { self.id = id }
}

public struct RemoteTransferError: ClassifiedError, LocalizedError {
    /// The app shows a text chosen by this
    public enum Reason: Sendable, Equatable {
        case nothingToDo
        /// Both places are on this Mac
        case insideThisMac
        case destinationIsNoFolder
        /// The connection itself was chosen, not an item on it
        case wholeConnection
        case intoItself(name: String)
        case tooManyItems
    }

    public let reason: Reason
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }

    init(_ cls: ErrorClass, _ reason: Reason, _ message: LocalizedStringResource) {
        errorClass = cls
        self.reason = reason
        var english = message
        english.locale = Locale(identifier: "en")
        localizedDescription = String(localized: message)
        technicalDescription = String(localized: english)
    }
}

public struct RemoteTransferLimits: Sendable {
    /// Bytes asked for at once. A file holds two of these in memory at most.
    public var chunkSize: Int
    /// Folders inside folders. A hostile server could go on for ever.
    public var maxDepth: Int
    /// Items and listing pages in one request
    public var maxItems: Int

    public init(chunkSize: Int = 1 << 20, maxDepth: Int = 200, maxItems: Int = 1_000_000) {
        self.chunkSize = max(1, chunkSize)
        self.maxDepth = maxDepth
        self.maxItems = maxItems
    }
}

/// Copies and moves between two providers.
public struct RemoteTransferNode: Sendable {
    let files: any FileSystemResolving
    let limits: RemoteTransferLimits
    let pause: @Sendable (UUID) async throws -> Void

    /// `pause` is awaited before each file and each chunk, and returns once the operation may go on.
    public init(files: any FileSystemResolving, limits: RemoteTransferLimits = RemoteTransferLimits(),
                pause: @escaping @Sendable (UUID) async throws -> Void = { _ in }) {
        self.files = files
        self.limits = limits
        self.pause = pause
    }

    /// Throws only when nothing was changed: a request that makes no sense, a server that could not be read while planning,
    /// or a cancellation before the first change. Later problems are in the receipt.
    public func execute(_ request: RemoteTransferRequest, context: RemoteTransferContext) async throws -> RemoteTransferReceipt {
        let started = ContinuousClock.now
        var planner = Planner(files: files, limits: limits, request: request, decide: context.decide)
        let plan = try await planner.plan()
        try Task.checkCancellation()
        var receipt = await TransferRun(node: self, planner: planner, plan: plan, context: context).run()
        receipt.duration = (ContinuousClock.now - started) / .seconds(1)
        return receipt
    }
}
