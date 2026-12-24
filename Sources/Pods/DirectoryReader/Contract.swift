import Foundation
import NSpaceContracts

// DirectoryReader pod's sole public contract surface (Axiom 3): directory URL → immutable DirectorySnapshot

public struct ReadRequest: Sendable {
    public let directory: URL
    public let includeHidden: Bool
    public let sort: SortSpec

    public init(directory: URL, includeHidden: Bool = false, sort: SortSpec = SortSpec()) {
        self.directory = directory
        self.includeHidden = includeHidden
        self.sort = sort
    }
}

public struct DirectoryReadError: ClassifiedError, LocalizedError {
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }
    public let underlying: (any Error)?

    init(_ cls: ErrorClass, _ message: LocalizedStringResource, underlying: (any Error)? = nil) {
        self.errorClass = cls
        var english = message
        english.locale = Locale(identifier: "en")
        self.localizedDescription = String(localized: message)
        self.technicalDescription = String(localized: english)
        self.underlying = underlying
    }
}

/// Directory reading node: each load gets a monotonically increasing generation;
/// callers compare generations to discard stale results (spec 3.2 generation guard)
public protocol DirectoryReading: Sendable {
    func load(_ request: ReadRequest) async throws -> DirectorySnapshot
}
