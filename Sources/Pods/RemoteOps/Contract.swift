import Foundation
import NSpaceContracts

// RemoteOps pod's sole public contract surface (Axiom 3): changes that stay on one server and move no content between two
// places: new folder, new file, trash, put back, and permanent delete. Copies, moves and renames are RemoteTransfer's.
// See docs/design/virtual-file-system.md, 3.4 and 3.7.
//
// What it promises:
// - Each change is sent once. When its answer is lost, the item is looked at, and what is still not known is reported as such.
// - Nothing new ever takes the place of an existing item.
// - An item is trashed or deleted by itself: what the server left out of a listing stays, and its folder with it.

public enum RemoteOpsRequest: Sendable {
    /// Under `name`, or the next free one with a number
    case createFolder(in: FileLocation, name: String)
    case createFile(in: FileLocation, name: String, contents: Data)
    case trash([FileLocation])
    case restore([TrashedEntry])
    /// Permanent, folders with all they hold. The caller has asked the user.
    case delete([FileLocation])
    /// Permanent, for undo. Exactly these items, in this order: a file only in the version given, and an item without one only
    /// as an empty folder. One that is gone already counts as done.
    case deleteUnchanged([FileLocation], versions: [FileLocation: ContentVersion])
}

/// One item that did not go as asked. The app shows `error` by its code; `effect == .unknown` means nobody knows what happened.
public struct RemoteOpsFailure: Sendable {
    public let item: FileLocation
    public let error: FileSystemError
}

/// What really happened, also after a failure or a cancellation
public struct RemoteOpsReceipt: Sendable {
    public internal(set) var created: [FileEntry] = []
    public internal(set) var trashed: [TrashedEntry] = []
    public internal(set) var restored: [FileEntry] = []
    /// Of the request, those that are gone for good
    public internal(set) var deleted: [FileLocation] = []
    public internal(set) var failures: [RemoteOpsFailure] = []
    public internal(set) var wasCancelled = false
}

public struct RemoteOps: Sendable {
    let files: any FileSystemResolving

    public init(files: any FileSystemResolving) { self.files = files }

    /// Throws only when nothing was sent: the server could not be reached, or the folder could not be read.
    /// `report` tells how many items are done, for work of unknown length.
    public func run(_ request: RemoteOpsRequest, report: @escaping @Sendable (NodeEvent) -> Void = { _ in }) async throws -> RemoteOpsReceipt {
        try Task.checkCancellation()
        let run = OpsRun(files: files, report: report)
        switch request {
        case .createFolder(let folder, let name): return try await run.create(in: folder, name: name, contents: nil)
        case .createFile(let folder, let name, let contents): return try await run.create(in: folder, name: name, contents: contents)
        case .trash(let items): return await run.each(items, run.trash)
        case .restore(let entries): return await run.restore(entries)
        case .delete(let items): return await run.each(items, run.delete)
        case .deleteUnchanged(let items, let versions):
            return await run.each(items) { try await run.deleteUnchanged($0, versions[$0]) }
        }
    }
}
