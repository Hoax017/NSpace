import Foundation
import NSpaceContracts

public struct RoutingError: ClassifiedError, LocalizedError {
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }

    init(_ cls: ErrorClass, _ message: LocalizedStringResource) {
        errorClass = cls
        var english = message
        english.locale = Locale(identifier: "en")
        localizedDescription = String(localized: message)
        technicalDescription = String(localized: english)
    }
}

/// Sends an operation to the node that can do it: `local` when every place is on this Mac, otherwise `remote`.
/// One remote place is enough to keep the whole operation away from `local`, which would do part of it.
public struct RoutingNode: OperationNode {
    private let local: any OperationNode
    private let remote: (any OperationNode)?

    /// Without `remote`, an operation that reaches a server is refused before anything is touched.
    public init(local: any OperationNode, remote: (any OperationNode)? = nil) {
        self.local = local
        self.remote = remote
    }

    public func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        guard let elsewhere = spec.firstRemote else { return try await local.execute(spec, context: context) }
        guard let remote else {
            throw RoutingError(.external, "“\(elsewhere.displayName ?? "/")” is not on this Mac, and this cannot be done there.")
        }
        return try await remote.execute(spec, context: context)
    }
}
