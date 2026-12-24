import Foundation
import NSpaceContracts

// RemoteEdits pod's sole public contract surface (Axiom 3): files of a server opened in an app on this Mac.
// Each edit has a private folder with the copy that is being edited, the content it started from, and a manifest. The rules:
// - A copy with changes is only removed by `discard`, which the app offers after asking.
// - A changed file on the server is never replaced without `overwrite`, which the user chooses after a conflict.
// - Before anything is sent the manifest says what, so that after a crash or a lost answer the server's content tells
//   whether it arrived. What the manifest says about the local copy is never believed: the copy is read again.
// Pods do not import each other, so the app watches `folderToWatch` and calls `noteChange`.
// Design: docs/design/virtual-file-system.md, V6.

public struct RemoteEditConflict: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Codable {
        case changed
        /// The server cannot tell, and the file is too large to read it again and compare
        case possiblyChanged
        case removed
    }

    public let kind: Kind
    /// What is on the server now, as far as it said. `overwrite` replaces this version and no later one.
    public let version: ContentVersion?
    public let size: Int64?
    public let modified: Date?
}

public struct RemoteEditFailure: Sendable, Hashable, Codable {
    /// The app shows its own text for a code it knows
    public var code: FileSystemError.Code? { rawCode.flatMap(FileSystemError.Code.init) }
    let rawCode: String?
    public let message: String
    /// The answer was lost: the server may have the new content. The next upload looks first.
    public let mayHaveArrived: Bool
    /// Part of the upload may still be on the server
    public let mayHaveLeftovers: Bool
}

public enum RemoteEditState: Sendable, Hashable {
    /// The local copy holds what the server has
    case clean
    /// Changed here and not sent
    case dirty
    case uploading
    /// Changed here and on the server. Waits for `overwrite`, `uploadCopy` or `takeServerVersion`.
    case conflict(RemoteEditConflict)
    /// Not sent. The changes are still here.
    case failed(RemoteEditFailure)
}

public struct RemoteEdit: Sendable, Hashable, Identifiable {
    public let id: UUID
    public let location: FileLocation
    /// The copy to open in an app
    public let fileURL: URL
    public let openedAt: Date
    public let state: RemoteEditState

    /// Apps save by replacing the file, so its folder is what to watch
    public var folderToWatch: URL { fileURL.deletingLastPathComponent() }
    /// Asked about at quit
    public var hasUnsentChanges: Bool { state != .clean }
}

public struct RemoteEditsError: ClassifiedError, LocalizedError {
    public enum Kind: Sendable, Equatable {
        /// The copy has changes the server does not have
        case unsent
        /// An app saved other files next to the copy
        case otherFiles
        /// An upload or a download of this file is running
        case busy
        case missingCopy
        case unknownEdit
        case noConflict
        /// An upload was cancelled, and the server could not be told to forget what it had
        case leftovers
        /// Reading or writing on this Mac failed
        case storage
        /// The manifest of an edit cannot be read. Its files were left alone.
        case damaged
    }

    public let kind: Kind
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }

    init(_ kind: Kind, _ message: LocalizedStringResource) {
        self.kind = kind
        self.errorClass = switch kind {
        case .busy: .transient
        case .unknownEdit, .noConflict: .logic
        default: .external
        }
        var english = message
        english.locale = Locale(identifier: "en")
        self.localizedDescription = String(localized: message)
        self.technicalDescription = String(localized: english)
    }
}

/// Bytes done so far, and the total when it is known
public typealias RemoteEditProgress = @Sendable (_ done: Int64, _ total: Int64?) -> Void
