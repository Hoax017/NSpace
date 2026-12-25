import Foundation
import NSpaceContracts

// S3 pod's sole public contract surface (Axiom 3): Amazon S3, and servers that speak like it, as a FileSystemProvider over URLSession.
// Design and reasons: docs/design/virtual-file-system.md, 4.2.

/// One S3 connection.
///
/// What a caller should know beyond the contract:
/// - The root is the bucket of the connection. Without one the root shows the buckets, which can be opened and filled, and neither
///   made nor removed: that is `.unsupported`.
/// - Folders are what the slashes in the keys make of them. One that is made here is an empty object with a slash at the end, which
///   no listing shows. One that nobody made is gone with its last item.
/// - The location of a folder has an id on each part of it, and that of a file on each part but the last. A bucket can hold a file "a"
///   and a folder "a", and only the id tells which one is meant.
/// - There is no `move`. Amazon has none, and a move made of copies and deletes can stop halfway: the caller does it file by file.
/// - `.conditionalWrite` is reported once the server has shown that it checks conditions, which the first small upload finds out.
///   They are sent anyway, and what is under the name is looked at just before.
/// - The secret key never leaves this Mac. Nothing is kept on disk.
/// - Open readers and writers do not count for `maxConcurrentRequests`. Counting them could make two transfers wait for each other.
public final class S3: FileSystemProvider {
    private let client: Client

    /// Throws `.invalidRequest` for a host, port, bucket, region or key ID that cannot be part of a request.
    ///
    /// `profile.user` is the access key ID; without one nothing is signed. The secret key is the credential `.password`, and the
    /// token of temporary keys `.accessToken`, which is asked for only when the keys are temporary.
    /// From `profile.options`: "region", "bucket", "pathStyle" and "tls" ("false" for http). An empty host means Amazon.
    public convenience init(profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust, patience: S3Patience = S3Patience()) throws {
        self.init(try Client(profile, credentials: credentials, trust: trust, patience: patience))
    }

    init(_ client: Client) { self.client = client }

    public func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        let place = try client.place(location)
        let names = NameRules(isCaseSensitive: true, maxNameBytes: Place.longestKey), changes = ProviderCapabilities.ChangeDetection.poll(minimumInterval: .seconds(60))
        // The list of buckets
        guard place.bucket != nil else { return ProviderCapabilities(features: [], changes: changes, names: names, maxConcurrentRequests: Client.places) }
        let facts = client.facts
        var features: ProviderCapabilities.Features = [.serverCopy, .atomicReplace, .recursiveDelete]
        if !facts.ignoresRanges { features.insert(.rangedRead) }
        if facts.checksConditions { features.insert(.conditionalWrite) }
        return ProviderCapabilities(features: features, changes: changes, names: names, maxFileSize: client.sizes.largestFile, maxConcurrentRequests: Client.places)
    }

    public func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage { try await client.list(try client.place(folder), after: cursor) }

    public func stat(_ location: FileLocation) async throws -> FileEntry { try await client.stat(try client.place(location)) }

    public func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        try await client.read(try client.place(file), range: range, expecting: version)
    }

    public func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter {
        try await client.write(try client.newPlace(file), options: options)
    }

    public func createFolder(_ folder: FileLocation) async throws -> FileEntry {
        try await client.createFolder(try client.newPlace(folder, asFolder: true))
    }

    public func copy(_ file: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        try await client.copy(try client.place(file), to: try client.newPlace(target), disposition)
    }

    public func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        try await client.delete(try client.place(item), recursively: recursively, expecting: version)
    }

    public func disconnect() async { await client.disconnect() }
}

/// Everything that is waited for has an end, even when the server says nothing
public struct S3Patience: Sendable {
    /// Nothing at all from the server, while an answer or more bytes are due
    public var silence: Duration
    /// The server's own work: putting the parts of a large file together, or copying one
    public var work: Duration
    /// Clearing up after an upload that ended early
    public var cleaning: Duration
    /// Before a part of an upload is sent again. Doubled each time.
    public var retryDelay: Duration

    public init(silence: Duration = .seconds(60), work: Duration = .seconds(900), cleaning: Duration = .seconds(10), retryDelay: Duration = .seconds(1)) {
        self.silence = silence
        self.work = work
        self.cleaning = cleaning
        self.retryDelay = retryDelay
    }
}
