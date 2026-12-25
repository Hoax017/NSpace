import Foundation
import NSpaceContracts

// FolderSize pod's sole public contract surface (Axiom 3): directory URL → recursive allocated bytes (backfills FileItem.size on demand).

public struct FolderSizeError: ClassifiedError, LocalizedError {
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }
    public let underlying: (any Error)?
    /// The folder's list is only in the cloud, so there is nothing on this Mac to add up
    public let isOnlyInCloud: Bool

    init(_ cls: ErrorClass, _ message: LocalizedStringResource, underlying: (any Error)? = nil, isOnlyInCloud: Bool = false) {
        self.isOnlyInCloud = isOnlyInCloud
        self.errorClass = cls
        var english = message
        english.locale = Locale(identifier: "en")
        self.localizedDescription = String(localized: message)
        self.technicalDescription = String(localized: english)
        self.underlying = underlying
    }
}

/// When the list adds up folders. Adding up walks the whole tree, so a slow volume can opt out.
public enum FolderSizeMode: String, Sendable, CaseIterable {
    case all, localOnly, never

    /// `isLocal` is nil until the folder's volume is known, and an unknown volume is not walked
    public func shouldMeasure(isLocal: Bool?, columnVisible: Bool) -> Bool {
        guard columnVisible else { return false }
        switch self {
        case .all: return true
        case .localOnly: return isLocal == true
        case .never: return false
        }
    }
}

public protocol FolderSizing: Sendable {
    /// Recursively sums the allocated bytes of all regular files under url (prefers totalFileAllocatedSize, falls back to fileSize).
    /// Downloads nothing: what is only in the cloud takes no room here and counts as 0, and a folder that is itself only there throws.
    /// Cache hits return directly; deep enumeration concurrency is bounded; cancellation is cooperative via Task.isCancelled and throws CancellationError.
    func size(of url: URL) async throws -> Int64
    /// Invalidates a path's cache (call after its contents change; the next size call recomputes).
    func invalidate(_ url: URL) async
}
