import ArchiveEngine
import Eraser
import Foundation
import LocalOps
import NSpaceContracts
import NSpaceKernel
import Transfer

extension OperationKernel {
    /// Gives every kind of operation its node (BG-2). Those for this Mac sit behind a `RoutingNode`: an operation that names a
    /// server never reaches them, and goes to the `RemoteOperationNode` (V3c). `pauseGate` blocks its thread, `asyncPause` does not.
    func registerNodes(files: any FileSystemResolving = Engines.fileSystems, pauseGate: @escaping @Sendable (UUID) -> Void,
                       asyncPause: @escaping @Sendable (UUID) async throws -> Void = { _ in },
                       compression: @escaping @Sendable () -> ArchiveCompression) {
        let remote = RemoteOperationNode(files: files, pause: asyncPause)
        register(RoutingNode(local: TransferNode(pauseGate: pauseGate), remote: remote), for: [.copy, .move, .duplicate])
        // LocalOps refuses `restore`: on this Mac the way back from the Trash is a move
        register(RoutingNode(local: LocalOpsNode(), remote: remote), for: [.rename, .newFolder, .newFile, .trash, .restore])
        register(RoutingNode(local: ArchiveEngineNode(compression: compression)), for: [.compress, .extract])
        // Permanent delete gets its own node: an irreversible operation does not share a mature node with the other local operations
        register(RoutingNode(local: EraserNode(), remote: remote), for: [.delete])
    }
}
