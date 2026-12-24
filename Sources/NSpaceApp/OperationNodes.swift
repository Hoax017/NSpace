import ArchiveEngine
import Eraser
import Foundation
import LocalOps
import NSpaceContracts
import NSpaceKernel
import Transfer

extension OperationKernel {
    /// Gives every kind of operation its node (BG-2). All of them work on this Mac, so each sits behind a `RoutingNode`:
    /// an operation that names a server never reaches them.
    func registerNodes(pauseGate: @escaping @Sendable (UUID) -> Void,
                       compression: @escaping @Sendable () -> ArchiveCompression) {
        register(RoutingNode(local: TransferNode(pauseGate: pauseGate)), for: [.copy, .move, .duplicate])
        register(RoutingNode(local: LocalOpsNode()), for: [.rename, .newFolder, .newFile, .trash])
        register(RoutingNode(local: ArchiveEngineNode(compression: compression)), for: [.compress, .extract])
        // Permanent delete gets its own node: an irreversible operation does not share a mature node with the other local operations
        register(RoutingNode(local: EraserNode()), for: [.delete])
    }
}
