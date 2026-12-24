import Foundation
import NSpaceContracts

// DirectoryWatch pod's sole public contract surface (Axiom 3): directory URL → change signal stream + suspend/resume/stop handle.
// Each directory change yields one Void signal; callers reload the whole directory on receipt (no incremental diff, DirectoryReader produces a new snapshot).

public struct DirectoryWatchError: ClassifiedError, LocalizedError {
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }

    init(_ cls: ErrorClass, _ message: LocalizedStringResource) {
        self.errorClass = cls
        var english = message
        english.locale = Locale(identifier: "en")
        self.localizedDescription = String(localized: message)
        self.technicalDescription = String(localized: english)
    }
}

/// Watch factory: produces a started DirectoryWatcher handle.
public protocol DirectoryWatching: Sendable {
    /// The returned handle starts watching immediately; hold it to keep watching, releasing it stops automatically (deinit closes the stream).
    func watch(_ path: URL) -> DirectoryWatcher
}
