import Foundation
import NSpaceContracts

// CloudStatus pod's sole public contract surface (Axiom 3): where the contents of an iCloud Drive item are, and the two things
// macOS lets an app ask for, a download and the removal of the local copy. Any other File Provider cloud that answers the same
// public calls works too. Nothing here ever deletes a file.

/// Where an item's contents are
public enum CloudState: Sendable, Hashable {
    /// Only in the cloud
    case inCloud
    case downloading
    case uploading
    /// Changed on this Mac, and not sent yet
    case waitingToUpload
    /// On this Mac and in the cloud. For a folder: its list is here, and items inside it may not be.
    case downloaded
    /// macOS could not download or upload it, in the system's own words
    case failed(String)

    /// Will change without anyone touching the item
    public var isMoving: Bool {
        switch self {
        case .downloading, .uploading, .waitingToUpload: true
        case .inCloud, .downloaded, .failed: false
        }
    }
}

/// What macOS says about one item that is in a cloud folder
public struct CloudFacts: Sendable, Hashable {
    public enum Copy: Sendable, Hashable {
        /// No contents on this Mac
        case none
        /// Contents of an older version
        case outdated
        case current
    }

    public var isFolder: Bool
    public var copy: Copy
    public var isDownloading: Bool
    public var isUploading: Bool
    /// nil when macOS does not say, which never counts as a yes
    public var isUploaded: Bool?
    public var hasConflicts: Bool
    public var downloadProblem: String?
    public var uploadProblem: String?

    public init(isFolder: Bool = false, copy: Copy, isDownloading: Bool = false, isUploading: Bool = false, isUploaded: Bool? = true,
                hasConflicts: Bool = false, downloadProblem: String? = nil, uploadProblem: String? = nil) {
        self.isFolder = isFolder
        self.copy = copy
        self.isDownloading = isDownloading
        self.isUploading = isUploading
        self.isUploaded = isUploaded
        self.hasConflicts = hasConflicts
        self.downloadProblem = downloadProblem
        self.uploadProblem = uploadProblem
    }

    public var state: CloudState {
        if isDownloading { return .downloading }
        if isUploading { return .uploading }
        if let problem = uploadProblem ?? downloadProblem { return .failed(problem) }
        if copy == .none { return .inCloud }
        return isUploaded == false ? .waitingToUpload : .downloaded
    }

    /// Why Download Now has nothing to do, or nil when it has
    public var downloadRefusal: CloudRefusal? {
        if isDownloading { return .alreadyDownloading }
        // A folder that is here can hold items that are not
        return copy == .current && !isFolder ? .alreadyDownloaded : nil
    }

    /// Why the local copy must stay, or nil when it can go. A copy that is not known to be in the cloud is the only one.
    public var removalRefusal: CloudRefusal? {
        if copy == .none { return isDownloading ? .alreadyDownloading : .noLocalCopy }
        if hasConflicts { return .conflict }
        if isUploading || uploadProblem != nil || isUploaded == false { return .notUploaded }
        // For a folder without an answer, the items inside decide
        if isUploaded == nil && !isFolder { return .notUploaded }
        return isDownloading ? .alreadyDownloading : nil
    }
}

/// Why a command does not apply to an item
public enum CloudRefusal: Sendable, Hashable, CaseIterable {
    case notInCloud, alreadyDownloaded, alreadyDownloading, noLocalCopy, notUploaded, conflict

    var resource: LocalizedStringResource {
        switch self {
        case .notInCloud: "This is not in a cloud folder."
        case .alreadyDownloaded: "This is already on this Mac."
        case .alreadyDownloading: "This is being downloaded."
        case .noLocalCopy: "This is only in the cloud already."
        case .notUploaded: "This is not uploaded yet, so the copy on this Mac is the only one."
        case .conflict: "This has versions in conflict. Resolve them first."
        }
    }

    public var text: String { String(localized: resource) }
}

public struct CloudError: ClassifiedError, LocalizedError {
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }
    /// Set when NSpace itself said no, before macOS was asked
    public let refusal: CloudRefusal?

    init(_ cls: ErrorClass, _ message: LocalizedStringResource, refusal: CloudRefusal? = nil) {
        errorClass = cls
        var english = message
        english.locale = Locale(identifier: "en")
        localizedDescription = String(localized: message)
        technicalDescription = String(localized: english)
        self.refusal = refusal
    }
}

/// How far a transfer has got, when the cloud's own process tells
public struct CloudProgress: Sendable, Hashable {
    /// 0 to 1. nil = not known
    public let fraction: Double?
    public let canCancel: Bool

    public init(fraction: Double?, canCancel: Bool) {
        self.fraction = fraction
        self.canCancel = canCancel
    }
}

/// Follows the transfer of one item, until it is stopped or let go
public protocol CloudProgressWatch: AnyObject, Sendable {
    /// Asks the cloud's process to stop the transfer. False when there is none, or it cannot be stopped.
    @discardableResult func cancelTransfer() -> Bool
    func stop()
}

/// What macOS does. The app uses `MacCloud`, tests a fake. Every call but `watch` can block.
public protocol CloudSystem: Sendable {
    /// nil when the item is not in a cloud folder. Must not download anything.
    func facts(of url: URL) throws -> CloudFacts?
    /// What is in a folder on this Mac. Must not download anything: a folder that is only in the cloud throws.
    func contents(of folder: URL) throws -> [URL]
    func startDownload(of url: URL) throws
    /// Frees the local copy, and nothing else
    func evict(_ url: URL) throws
    /// `changed` gets nil when a transfer ends. Called on any thread.
    func watch(_ url: URL, changed: @escaping @Sendable (CloudProgress?) -> Void) -> any CloudProgressWatch
}

/// What became of one item of a command
public struct CloudOutcome: Sendable {
    public let url: URL
    /// nil = macOS accepted
    public let error: CloudError?
}

public protocol CloudStatusReporting: Sendable {
    /// The items that are in a cloud folder. An item that cannot be read is left out: the badge is decoration.
    func facts(of urls: [URL]) async -> [URL: CloudFacts]
    /// Asks macOS to download the items. It returns when macOS has accepted, not when the contents are here.
    func download(_ urls: [URL], progress: @escaping @Sendable (Int) -> Void) async throws -> [CloudOutcome]
    /// Frees the local copies. A folder is searched first, and stays as it is when anything in it is not in the cloud yet.
    /// Throws `CancellationError`; what was freed by then stays freed.
    func removeDownload(_ urls: [URL], progress: @escaping @Sendable (Int) -> Void) async throws -> [CloudOutcome]
    func watch(_ url: URL, changed: @escaping @Sendable (CloudProgress?) -> Void) -> any CloudProgressWatch
}
