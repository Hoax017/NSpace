import Foundation

/// What a provider throws. The only other error it may throw is `CancellationError`.
/// The app shows a text chosen by `code`; `detail` is what the server said, and is data to display, never to act on.
public struct FileSystemError: ClassifiedError, LocalizedError {
    public enum Code: String, Sendable, CaseIterable {
        // Access
        case authenticationRequired, authenticationFailed
        /// The host key or certificate is unknown or has changed
        case untrustedServer
        case permissionDenied
        // Reaching the server
        case offline, timedOut
        /// The connection broke during a request
        case interrupted
        /// The server asked for fewer requests
        case throttled
        case serverFailure
        // State of the item
        case notFound, alreadyExists
        /// The item is no longer the version the caller looked at
        case changed
        case folderNotEmpty
        /// A folder where a file was expected, or the reverse
        case wrongKind
        /// Several items share the name, so the location needs an id
        case ambiguousName
        // Limits
        case invalidName, quotaExceeded, fileTooLarge
        case unsupported
        /// A listing cursor is no longer valid: list again from the start
        case cursorExpired
        /// The caller broke the contract, for example by writing after `commit`
        case invalidRequest
    }

    /// Whether the request changed something on the server
    public enum Effect: Sendable, Equatable {
        case none
        /// The answer never came. The change may have happened, so look before repeating it.
        case unknown
    }

    public enum RetryAdvice: Sendable, Equatable {
        /// The same request would fail the same way
        case never
        /// Only after the user signs in, accepts a key, frees space or resolves a conflict
        case afterUserAction
        /// Safe to repeat, not before `after` when the server gave one
        case repeatRequest(after: Duration?)
        /// Look at the item first: the change may already have been made
        case checkFirst
    }

    public let code: Code
    public let location: FileLocation?
    public let effect: Effect
    public let retryAfter: Duration?
    public let detail: String?

    /// `detail` is stripped of control characters and cut short. The provider must leave secrets and full URLs out of it.
    public init(_ code: Code, at location: FileLocation? = nil, effect: Effect = .none,
                retryAfter: Duration? = nil, detail: String? = nil) {
        self.code = code
        self.location = location
        self.effect = effect
        self.retryAfter = retryAfter
        self.detail = detail.map { UntrustedText.display(String($0.prefix(300))) }
    }

    public var retryAdvice: RetryAdvice {
        switch code {
        case .offline, .timedOut, .interrupted, .throttled, .serverFailure:
            effect == .unknown ? .checkFirst : .repeatRequest(after: retryAfter)
        case .authenticationRequired, .authenticationFailed, .untrustedServer, .permissionDenied,
             .alreadyExists, .changed, .folderNotEmpty, .ambiguousName, .invalidName, .quotaExceeded:
            .afterUserAction
        case .notFound, .wrongKind, .fileTooLarge, .unsupported, .cursorExpired, .invalidRequest:
            .never
        }
    }

    public var errorClass: ErrorClass {
        switch code {
        case .offline, .timedOut, .interrupted, .throttled, .serverFailure, .cursorExpired: .transient
        case .invalidRequest: .logic
        default: .external
        }
    }

    /// English text for logs and as a fallback. The app translates by `code`.
    public var localizedDescription: String {
        let reason = switch code {
        case .authenticationRequired: "Sign in to this server first."
        case .authenticationFailed: "The server refused the user name or password."
        case .untrustedServer: "The identity of the server could not be confirmed."
        case .permissionDenied: "You do not have permission."
        case .offline: "The server cannot be reached."
        case .timedOut: "The server took too long to answer."
        case .interrupted: "The connection was lost."
        case .throttled: "The server is receiving too many requests."
        case .serverFailure: "The server reported a problem."
        case .notFound: "The item no longer exists."
        case .alreadyExists: "An item with this name already exists."
        case .changed: "The item was changed by someone else."
        case .folderNotEmpty: "The folder is not empty."
        case .wrongKind: "The item is not of the expected kind."
        case .ambiguousName: "Several items have this name."
        case .invalidName: "The server does not accept this name."
        case .quotaExceeded: "There is not enough space on the server."
        case .fileTooLarge: "The file is too large for this server."
        case .unsupported: "This server cannot do that."
        case .cursorExpired: "The listing has to be read again."
        case .invalidRequest: "Internal error."
        }
        let name = location?.displayName.map { "\($0): " } ?? ""
        return name + reason + (effect == .unknown ? " It is not known whether the change was made." : "")
    }

    public var errorDescription: String? { localizedDescription }
}
