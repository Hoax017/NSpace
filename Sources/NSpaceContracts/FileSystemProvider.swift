import Foundation

// The contract every file system meets: this Mac, SFTP, WebDAV, S3, Google Drive and so on.
// Design and reasons: docs/design/virtual-file-system.md. DirectoryReader lists through it (V2).

// MARK: - What an item looks like

/// Marks one state of an item, to notice that someone else changed it: an ETag, a revision id, or size and date.
public struct ContentVersion: Sendable, Hashable, Codable {
    public enum Strength: String, Sendable, Codable {
        /// Equal means the same content
        case strong
        /// Different means changed, but equal proves nothing: made from a size and a date in whole seconds
        case weak
    }

    public let token: String
    public let strength: Strength

    public init(token: String, strength: Strength) {
        self.token = token
        self.strength = strength
    }
}

/// One item as its provider reports it. Attributes the server did not give are nil, never guessed.
public struct FileEntry: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case file, folder
        /// Never followed. `target` is the text of the link, and is untrusted.
        case symlink(target: String?)
        /// Has no bytes to read: a socket, a device, or a Google document
        case other
    }

    /// Complete and canonical: holds the id wherever the provider uses ids
    public let location: FileLocation
    public let kind: Kind
    public let size: Int64?
    public let modified: Date?
    public let created: Date?
    /// Date added to the folder. Local only.
    public let added: Date?
    public let isHidden: Bool
    /// A folder shown as one file. Local only: a remote ".app" is a folder.
    public let isPackage: Bool
    /// UTType identifier, when the provider knows better than the extension
    public let contentTypeID: String?
    public let version: ContentVersion?

    public init(location: FileLocation, kind: Kind, size: Int64? = nil, modified: Date? = nil, created: Date? = nil,
                added: Date? = nil, isHidden: Bool = false, isPackage: Bool = false, contentTypeID: String? = nil,
                version: ContentVersion? = nil) {
        self.location = location
        self.kind = kind
        self.size = size
        self.modified = modified
        self.created = created
        self.added = added
        self.isHidden = isHidden
        self.isPackage = isPackage
        self.contentTypeID = contentTypeID
        self.version = version
    }
}

// MARK: - What a provider can do

/// Limits on names. nil means the provider does not know, and the caller must then expect either answer.
public struct NameRules: Sendable, Equatable {
    public enum Problem: Sendable, Equatable {
        case forbiddenCharacter(Unicode.Scalar)
        case reserved
        case tooLong
        case trailingDotOrSpace
    }

    public var isCaseSensitive: Bool?
    /// Two items of one folder can have the same name (Google Drive)
    public var allowsDuplicates: Bool
    public var forbiddenCharacters: Set<Unicode.Scalar>
    /// Lowercase, matched without the extension, as Windows does for "con" and "con.txt"
    public var reservedNames: Set<String>
    public var allowsTrailingDotOrSpace: Bool
    /// In UTF-8 bytes
    public var maxNameBytes: Int?

    public init(isCaseSensitive: Bool? = nil, allowsDuplicates: Bool = false, forbiddenCharacters: Set<Unicode.Scalar> = [],
                reservedNames: Set<String> = [], allowsTrailingDotOrSpace: Bool = true, maxNameBytes: Int? = nil) {
        self.isCaseSensitive = isCaseSensitive
        self.allowsDuplicates = allowsDuplicates
        self.forbiddenCharacters = forbiddenCharacters
        self.reservedNames = reservedNames
        self.allowsTrailingDotOrSpace = allowsTrailingDotOrSpace
        self.maxNameBytes = maxNameBytes
    }

    /// The first reason the name would be refused, to tell the user before anything is sent
    public func problem(with name: RemoteName) -> Problem? {
        if let bad = name.value.unicodeScalars.first(where: forbiddenCharacters.contains) { return .forbiddenCharacter(bad) }
        let stem = name.value.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? name.value
        if reservedNames.contains(stem.lowercased()) { return .reserved }
        if !allowsTrailingDotOrSpace, let last = name.value.unicodeScalars.last, last == "." || last == " " { return .trailingDotOrSpace }
        if let maxNameBytes, name.value.utf8.count > maxNameBytes { return .tooLong }
        return nil
    }
}

public struct ProviderCapabilities: Sendable, Equatable {
    /// What is missing here is refused with `.unsupported`, or done in the weaker way described. It is never faked.
    public struct Features: OptionSet, Sendable, Hashable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }

        /// `move` works, for files and folders alike, without sending the content through this Mac
        public static let serverMove = Features(rawValue: 1 << 0)
        /// `copy` works, for files. Folders are copied item by item by the caller.
        public static let serverCopy = Features(rawValue: 1 << 1)
        /// Replacing is one step. Without it the name is missing for a moment between two steps.
        public static let atomicReplace = Features(rawValue: 1 << 2)
        /// "Only if the name is free" and `expecting` are checked by the server. Without it the provider looks just before.
        public static let conditionalWrite = Features(rawValue: 1 << 3)
        /// `read` can start in the middle. Without it, only a range starting at 0 is accepted.
        public static let rangedRead = Features(rawValue: 1 << 4)
        public static let trash = Features(rawValue: 1 << 5)
        /// `delete(recursively: true)` works
        public static let recursiveDelete = Features(rawValue: 1 << 6)
        /// Folders exist on their own. Without it (S3) an emptied folder can disappear, and writing makes missing parents.
        public static let realFolders = Features(rawValue: 1 << 7)
        public static let symlinks = Features(rawValue: 1 << 8)
        /// `WriteOptions.modified` is kept
        public static let modificationDate = Features(rawValue: 1 << 9)
        /// `setModificationDate` works, for folders too
        public static let settableDates = Features(rawValue: 1 << 10)
    }

    public enum ChangeDetection: Sendable, Equatable {
        /// `watch` works
        case push
        /// List again, not more often than this
        case poll(minimumInterval: Duration)
        /// Only when the user asks
        case manual
    }

    public var features: Features
    public var changes: ChangeDetection
    public var names: NameRules
    public var maxFileSize: Int64?
    /// Requests worth sending at once. The provider queues what is above it.
    public var maxConcurrentRequests: Int

    public init(features: Features, changes: ChangeDetection = .manual, names: NameRules = NameRules(),
                maxFileSize: Int64? = nil, maxConcurrentRequests: Int = 1) {
        self.features = features
        self.changes = changes
        self.names = names
        self.maxFileSize = maxFileSize
        self.maxConcurrentRequests = max(1, maxConcurrentRequests)
    }

    public func supports(_ feature: Features) -> Bool { features.contains(feature) }
}

// MARK: - Requests and answers

/// Where a listing goes on. Opaque, short-lived, and only valid for the folder it came from.
public struct ListCursor: Sendable, Hashable {
    public let token: String
    public init(token: String) { self.token = token }
}

public struct ListPage: Sendable {
    public let entries: [FileEntry]
    /// nil on the last page. A page can be empty and still have a next one.
    public let next: ListCursor?
    /// Items left out because their name is unsafe as a path component. The user is told how many.
    public let unsafeNames: Int

    public init(entries: [FileEntry], next: ListCursor? = nil, unsafeNames: Int = 0) {
        self.entries = entries
        self.next = next
        self.unsafeNames = unsafeNames
    }
}

/// Every page of a folder together
public struct FolderListing: Sendable {
    public let entries: [FileEntry]
    /// Items left out by the provider, over all pages. Whoever copies or shows the folder says so: it is not whole.
    public let unsafeNames: Int

    public init(entries: [FileEntry], unsafeNames: Int = 0) {
        self.entries = entries
        self.unsafeNames = unsafeNames
    }
}

public struct ByteRange: Sendable, Hashable {
    public let offset: Int64
    /// nil reads to the end
    public let length: Int64?

    public init(offset: Int64 = 0, length: Int64? = nil) {
        self.offset = max(0, offset)
        self.length = length.map { max(0, $0) }
    }

    public static let all = ByteRange()
}

/// What to do when the target name is taken. The default never destroys anything.
public enum WriteDisposition: Sendable, Hashable {
    /// Fail with `.alreadyExists`
    case createNew
    /// Replace a file. With a version, fail with `.changed` if the target is another version by now.
    /// A folder is never replaced: that fails with `.wrongKind`. A free name is not an error.
    case replace(expecting: ContentVersion?)
}

public struct WriteOptions: Sendable, Hashable {
    public var disposition: WriteDisposition
    /// Total size when known. Some servers need it first, and a full disk is then found before sending.
    public var size: Int64?
    public var modified: Date?

    public init(disposition: WriteDisposition = .createNew, size: Int64? = nil, modified: Date? = nil) {
        self.disposition = disposition
        self.size = size
        self.modified = modified
    }
}

/// An item put in the provider's trash: where it was, and where it is now
public struct TrashedEntry: Sendable, Hashable, Codable {
    public let original: FileLocation
    public let trashed: FileLocation

    public init(original: FileLocation, trashed: FileLocation) {
        self.original = original
        self.trashed = trashed
    }
}

public struct StorageSpace: Sendable, Equatable {
    public let available: Int64?
    public let total: Int64?

    public init(available: Int64?, total: Int64?) {
        self.available = available
        self.total = total
    }
}

public enum FolderChange: Sendable, Equatable {
    /// List the folder again
    case contents
    /// Changes may have been missed, for example after a reconnect. List again, and trust nothing cached below it.
    case mayHaveMissed
}

// MARK: - Streams (pulled by the caller, so a fast source cannot fill the memory in front of a slow target)

/// An open read. One caller at a time.
public protocol FileReader: Sendable {
    /// The item being read, as it was when the read began
    var entry: FileEntry { get }
    /// The next bytes, at most `count` and at least one, or nil at the end of the range.
    /// Throws `.changed` rather than mix two versions of the file, when the server can tell.
    func read(upTo count: Int) async throws -> Data?
    /// Can be called at any time, more than once, and from a cancelled task. After it, `read` fails with `.invalidRequest`,
    /// and never returns nil, which would look like the end of the file.
    func close() async
}

/// An open write. One caller at a time. Nothing shows under the final name before `commit` returns.
public protocol FileWriter: Sendable {
    /// Returns when the bytes are accepted, which is what slows a fast source down
    func write(_ data: Data) async throws
    /// Puts the file in place and returns what is there now. After an error the caller still calls `abort`.
    /// An error with `effect == .unknown` means the file may be in place.
    ///
    /// Without `.atomicReplace` the old file goes before the new one gets its name. When that second step fails, the
    /// error has `effect == .unknown` and the location of the new content under its temporary name.
    func commit() async throws -> FileEntry
    /// Removes what was sent. Does nothing after a successful `commit`. Must work from a cancelled task.
    /// Throws when something may be left on the server, with the location of the leftover when known.
    ///
    /// Never removes the only copy: when `commit` removed the old file and could not put the new one in its place,
    /// `abort` leaves the content where it is and throws, each time it is called, with that location.
    func abort() async throws
}

// MARK: - The provider

/// One file system: this Mac, or one connection.
///
/// Rules for every method:
/// - It throws `FileSystemError` or `CancellationError`, nothing else, and never returns part of an answer as the whole.
/// - It stops soon after its task is cancelled, even when the server is silent, and never blocks the calling thread.
/// - Calls may overlap. The provider keeps to its own `maxConcurrentRequests`.
/// - It does not retry a change on its own. A change whose answer was lost fails with `effect == .unknown`.
/// - It connects when first needed, and refuses a location that is not its own with `.invalidRequest`.
/// - It acts on a symlink itself, never on its target. Only `list` opens a link to a folder, and a folder link in the
///   middle of a path is resolved by the server.
public protocol FileSystemProvider: Sendable {
    /// Can differ between two places of one provider, for example two shares or two local volumes
    func capabilities(at location: FileLocation) async throws -> ProviderCapabilities

    /// One page of a folder, in any order. Start with nil. `.notFound` and `.permissionDenied` are errors, never an empty page.
    func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage

    /// The place that a path written by the user names, such as the initial path of a connection. `root` is the root of the
    /// connection: the top of what the server shows, and the share for SMB or the bucket, if one is set, for S3. The initial path
    /// does not move it. Need not look whether anything is there.
    ///
    /// "" is where the server puts the user after signing in, and "~" or "~/x" starts at the user's home folder. A provider
    /// whose server knows such places (SFTP, FTP) implements this. For the others "" is the root, and "~" is `.unsupported`.
    func locate(_ path: String, from root: FileLocation) async throws -> FileLocation

    /// The item itself. Also turns a typed location without ids into the canonical one, or throws `.ambiguousName`.
    func stat(_ location: FileLocation) async throws -> FileEntry

    /// With `expecting`, fails with `.changed` when the file is another version
    func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader

    /// The parent folder must exist, unless the provider lacks `.realFolders`
    func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter

    /// Fails with `.alreadyExists` when anything has the name. Does not make parents.
    func createFolder(_ folder: FileLocation) async throws -> FileEntry

    func createSymlink(_ link: FileLocation, target: String) async throws -> FileEntry

    /// Dates an item that exists. Filling a folder changes its date, so a copied folder gets its own last, once it is full:
    /// that is why `createFolder` takes no date. A link itself is dated, not its target.
    func setModificationDate(_ date: Date, of item: FileLocation) async throws -> FileEntry

    /// Moves or renames within this provider. A change of letter case only is a rename, not a conflict.
    /// Moving a folder into itself or below itself fails with `.invalidRequest`, whatever the disposition, and changes nothing.
    func move(_ item: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry

    /// Copies one file within this provider
    func copy(_ file: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry

    /// Permanent. Not recursive, a folder with anything in it fails with `.folderNotEmpty`, even if the server would empty it.
    /// With `expecting`, fails with `.changed` when the item is another version.
    func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws

    func trash(_ item: FileLocation) async throws -> TrashedEntry

    /// Puts a trashed item back. Fails with `.alreadyExists` when its place was taken.
    func restore(_ item: TrashedEntry) async throws -> FileEntry

    /// Watches the direct contents of a folder, for providers with `.push`. Ends when the consumer stops.
    func watch(_ folder: FileLocation) async throws -> AsyncThrowingStream<FolderChange, any Error>

    /// nil when the provider cannot tell
    func space(at location: FileLocation) async throws -> StorageSpace?

    /// Drops the connections. The next call connects again.
    func disconnect() async
}

/// What a provider without the feature answers
extension FileSystemProvider {
    public func locate(_ path: String, from root: FileLocation) async throws -> FileLocation {
        guard path != "~", !path.hasPrefix("~/") else { throw FileSystemError(.unsupported, at: root) }
        guard let root = root.remote else { throw FileSystemError(.invalidRequest, at: root) }
        guard let place = root.following(path) else { throw FileSystemError(.invalidName, at: .remote(root)) }
        return .remote(place)
    }

    public func createSymlink(_ link: FileLocation, target: String) async throws -> FileEntry {
        throw FileSystemError(.unsupported, at: link)
    }

    public func setModificationDate(_ date: Date, of item: FileLocation) async throws -> FileEntry {
        throw FileSystemError(.unsupported, at: item)
    }

    public func move(_ item: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        throw FileSystemError(.unsupported, at: item)
    }

    public func copy(_ file: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        throw FileSystemError(.unsupported, at: file)
    }

    public func trash(_ item: FileLocation) async throws -> TrashedEntry {
        throw FileSystemError(.unsupported, at: item)
    }

    public func restore(_ item: TrashedEntry) async throws -> FileEntry {
        throw FileSystemError(.unsupported, at: item.trashed)
    }

    public func watch(_ folder: FileLocation) async throws -> AsyncThrowingStream<FolderChange, any Error> {
        throw FileSystemError(.unsupported, at: folder)
    }

    public func space(at location: FileLocation) async throws -> StorageSpace? { nil }

    public func disconnect() async {}

    /// The entries of `listing(of:)`, for a caller to whom items with unsafe names do not matter
    public func listAll(_ folder: FileLocation) async throws -> [FileEntry] { try await listing(of: folder).entries }

    /// Every page of a folder. Throws rather than return only some of the pages.
    public func listing(of folder: FileLocation) async throws -> FolderListing {
        var entries: [FileEntry] = [], unsafeNames = 0
        var cursor: ListCursor?
        repeat {
            try Task.checkCancellation()
            let page = try await list(folder, after: cursor)
            entries += page.entries
            unsafeNames += page.unsafeNames
            // A server that hands back the same cursor would keep us here for ever
            guard page.next == nil || page.next != cursor else {
                throw FileSystemError(.serverFailure, at: folder, detail: "The listing does not advance")
            }
            cursor = page.next
        } while cursor != nil
        return FolderListing(entries: entries, unsafeNames: unsafeNames)
    }
}

/// Finds the provider of a location. The app implements it; pods receive it, because pods never import each other.
public protocol FileSystemResolving: Sendable {
    /// Throws `.notFound` for a connection that was removed
    func provider(for location: FileLocation) async throws -> any FileSystemProvider
}
