import Foundation
import NSpaceContracts

// TrashLedger pod's sole public contract surface (Axiom 3): the single source of truth for "Put Back".
//
// Why we must keep our own ledger: macOS put-back metadata lives in Finder's private store and **cannot be read**.
// Measured on a real machine (2026-09-07): the only extended attribute on Trash items is `com.apple.provenance` (empty, unrelated to origin);
// `mdls` has no origin clue; even Finder's own AppleScript `original item` returns -1728.
// So "Put Back" can only cover **items NSpace itself deleted**: items deleted by other apps have no record,
// and the menu item must honestly be disabled rather than pretend it can restore them.

public struct TrashLedgerEntry: Sendable, Hashable, Codable {
    /// Location inside Trash (key)
    public let trashedPath: String
    /// Original path before deletion
    public let originalPath: String
    /// Time recorded (used to clean up stale entries)
    public let recordedAt: Date

    public init(trashedPath: String, originalPath: String, recordedAt: Date) {
        self.trashedPath = trashedPath
        self.originalPath = originalPath
        self.recordedAt = recordedAt
    }
}

public struct TrashLedgerError: ClassifiedError {
    public let errorClass: ErrorClass
    public let localizedDescription: String

    init(_ cls: ErrorClass, _ message: String) {
        self.errorClass = cls
        self.localizedDescription = message
    }
}

/// What a move back from the Trash really did. Decided from the receipt and the disk, never assumed.
public enum TrashRestoreStep: Sendable, Equatable {
    /// The item is still in the Trash: the move failed, was cancelled, or the user chose Skip.
    case notRestored
    /// The item left the Trash and needs no further action.
    case restored
    /// The item landed under its Trash name and must be renamed back.
    case rename(landed: URL, to: String)
}

public enum TrashRestorePolicy {
    /// Where the move puts the item when there is no conflict.
    public static func landedURL(of item: TrashedItem) -> URL {
        item.original.deletingLastPathComponent()
            .appendingPathComponent(item.trashed.lastPathComponent, isDirectory: false)
    }

    /// Whether anything is at this path, counting a dangling symlink as present.
    public static func isOccupied(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// Decides the follow-up after the move. `landedWasOccupied` is `isOccupied(landedURL(of:))` sampled
    /// **before** the move: Transfer receipts do not say where an item landed, so an occupied path means
    /// the file there may be unrelated and must never be renamed. `filesDone` is not a signal either,
    /// because moving an empty folder reports 0.
    public static func step(after receipt: OperationReceipt?, of item: TrashedItem,
                            landedWasOccupied: Bool) -> TrashRestoreStep {
        // Skip also ends cleanly, so the receipt alone cannot prove the item left the Trash
        guard let receipt, receipt.failures.isEmpty, !isOccupied(item.trashed) else { return .notRestored }
        let landed = landedURL(of: item)
        guard !landedWasOccupied, landed.lastPathComponent != item.original.lastPathComponent else {
            return .restored
        }
        return isOccupied(landed) ? .rename(landed: landed, to: item.original.lastPathComponent) : .notRestored
    }
}
