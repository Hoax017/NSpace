import Foundation
import NSpaceContracts

// DirectoryReader pod's sole public contract surface (Axiom 3): folder location → immutable DirectorySnapshot.
// It reads through the file system contract, so it does not know whether the folder is on this Mac.

public struct ReadRequest: Sendable {
    public let location: FileLocation
    public let includeHidden: Bool
    public let sort: SortSpec

    public init(location: FileLocation, includeHidden: Bool = false, sort: SortSpec = SortSpec()) {
        self.location = location
        self.includeHidden = includeHidden
        self.sort = sort
    }

    public init(directory: URL, includeHidden: Bool = false, sort: SortSpec = SortSpec()) {
        self.init(location: FileLocation(onThisMac: directory), includeHidden: includeHidden, sort: sort)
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
    /// The same from entries at hand, such as a listing kept in memory. Asks no file system.
    func arrange(_ listing: FolderListing, for request: ReadRequest) async throws -> DirectorySnapshot
}
