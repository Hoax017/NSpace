import CryptoKit
import Foundation
import NSpaceContracts

// Private concern: the keys of a bucket, shown as folders. A key can hold anything: slashes in odd places, "..", an empty part, a
// line break. What cannot be a name in a folder is left out and counted, and is never removed along with the rest.

struct KeyPage: Sendable {
    struct Object: Sendable {
        let key: String
        let size: Int64?
        let modified: Date?
        let tag: String?
    }

    var objects: [Object] = []
    /// What stands before the next slash
    var prefixes: [String] = []
    /// Keys that are not text, or do not belong in this answer
    var unreadable = 0
    var next: String?

    var isEmpty: Bool { objects.isEmpty && prefixes.isEmpty && unreadable == 0 }
}

/// Our own form around the server's token: which folder it is for, and how many pages there were
struct PageMark {
    let page: Int
    let token: String

    private static func seal(_ place: Place) -> String { Signer.hash(Data("\(place.bucket ?? "")/\(place.prefix)".utf8)) }

    func cursor(for place: Place) -> ListCursor { ListCursor(token: "s3:\(page):\(Self.seal(place)):\(token)") }

    /// nil for a cursor that did not come from here, or came from another folder
    init?(_ cursor: ListCursor, for place: Place) {
        let parts = cursor.token.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "s3", let page = Int(parts[1]), page > 0, parts[2] == Self.seal(place), !parts[3].isEmpty else { return nil }
        self.init(page: page, token: String(parts[3]))
    }

    init(page: Int, token: String) { (self.page, self.token) = (page, token) }
}

extension Client {
    /// One page of keys. `isDeep` gives the keys of all levels below.
    func keys(bucket: String?, prefix: String, isDeep: Bool, after token: String?, atMost count: Int, at location: FileLocation) async throws -> KeyPage {
        // In this form a key can hold characters that XML has no way to write
        var query = [("list-type", "2"), ("encoding-type", "url"), ("max-keys", String(count)), ("prefix", prefix)]
        if !isDeep { query.append(("delimiter", "/")) }
        if let token { query.append(("continuation-token", token)) }
        let answer = try await send("GET", bucket: bucket, query: query, keeping: .collect, at: location)
        guard answer.isSuccess else {
            if token != nil, answer.status == 400 { throw FileSystemError(.cursorExpired, at: location) }
            throw error(answer, at: location)
        }
        let root = try await read(answer, as: "ListBucketResult", at: location)
        let isEncoded = root["EncodingType"] == "url"
        func plain(_ text: String?) -> String? {
            guard let text, let plain = isEncoded ? Signer.decoded(text) : text, plain.utf8.starts(with: prefix.utf8) else { return nil }
            return plain
        }
        var page = KeyPage()
        for node in root.all("Contents") {
            guard let key = plain(node["Key"]) else { page.unreadable += 1; continue }
            page.objects.append(.init(key: key, size: node["Size"].flatMap(Self.count), modified: node["LastModified"].flatMap(Self.isoDate), tag: node["ETag"]))
        }
        for node in root.all("CommonPrefixes") {
            guard let text = plain(node["Prefix"]), text.utf8.count > prefix.utf8.count, text.utf8.last == UInt8(ascii: "/") else { page.unreadable += 1; continue }
            page.prefixes.append(text)
        }
        if root["IsTruncated"]?.lowercased() == "true" {
            // Without a way on, this would be a part of the folder shown as the whole of it
            guard let next = root["NextContinuationToken"], !next.isEmpty, next != token else {
                throw FileSystemError(.serverFailure, at: location, detail: Message.unreadable)
            }
            page.next = next
        }
        return page
    }

    /// The root element of an answer that has to be of this kind
    func read(_ answer: Answer, as kind: String, at location: FileLocation) async throws -> XMLNode {
        let work = Task.detached(priority: .userInitiated) { try XMLNode.read(answer.body) }
        do {
            let root = try await work.value
            guard root.name == kind else { throw FileSystemError(.unsupported, at: location, detail: Message.notS3) }
            return root
        } catch is XMLError {
            let start = String(decoding: answer.body.prefix(256), as: UTF8.self).lowercased()
            if start.contains("<html") || start.contains("<!doctype") || answer.body.isEmpty {
                throw FileSystemError(.unsupported, at: location, detail: Message.notS3)
            }
            throw FileSystemError(.serverFailure, at: location, detail: Message.unreadable)
        }
    }

    private static func isoDate(_ text: String) -> Date? {
        do {
            return try Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        } catch {
            return try? Date(text, strategy: .iso8601)
        }
    }

    func list(_ place: Place, after cursor: ListCursor?) async throws -> ListPage {
        guard place.bucket != nil else {
            guard cursor == nil else { throw FileSystemError(.cursorExpired, at: place.folder) }
            return try await buckets(place)
        }
        var mark: PageMark?
        if let cursor {
            mark = PageMark(cursor, for: place)
            guard mark != nil else { throw FileSystemError(.cursorExpired, at: place.folder) }
        }
        let page = try await keys(bucket: place.bucket, prefix: place.prefix, isDeep: false, after: mark?.token, atMost: sizes.page, at: place.folder)
        // A folder that is not there is only noticed by its being empty. One that somebody made holds at least its own marker.
        if mark == nil, page.isEmpty, page.next == nil, !place.isTop {
            throw FileSystemError(try await lookForFile(place) == nil ? .notFound : .wrongKind, at: .remote(place.location))
        }
        var entries: [FileEntry] = [], seen: Set<FileLocation> = [], left = page.unreadable
        for object in page.objects where object.key.utf8.count > place.prefix.utf8.count {
            guard let name = RemoteName(String(decoding: object.key.utf8.dropFirst(place.prefix.utf8.count), as: UTF8.self)),
                  case let location = place.child(name, isFolder: false), seen.insert(location).inserted else { left += 1; continue }
            entries.append(FileEntry(location: location, kind: .file, size: object.size, modified: object.modified, isHidden: Self.isHidden(name),
                                     version: Self.version(tag: object.tag, size: object.size, modified: object.modified)))
        }
        for prefix in page.prefixes {
            guard let name = RemoteName(String(decoding: prefix.utf8.dropFirst(place.prefix.utf8.count).dropLast(), as: UTF8.self)),
                  case let location = place.child(name, isFolder: true), seen.insert(location).inserted else { left += 1; continue }
            entries.append(folderEntry(location, isHidden: Self.isHidden(name)))
        }
        var next: ListCursor?
        if let token = page.next {
            let count = (mark?.page ?? 0) + 1
            guard count < sizes.pages else { throw FileSystemError(.serverFailure, at: place.folder, detail: Message.tooMany) }
            next = PageMark(page: count, token: token).cursor(for: place)
        }
        return ListPage(entries: entries, next: next, unsafeNames: left)
    }

    private static func isHidden(_ name: RemoteName) -> Bool { name.value.utf8.first == UInt8(ascii: ".") }

    /// The root of a connection without a bucket of its own
    @discardableResult
    func buckets(_ place: Place) async throws -> ListPage {
        let answer = try await send("GET", bucket: nil, keeping: .collect, at: place.folder)
        guard answer.isSuccess else { throw error(answer, at: place.folder) }
        let root = try await read(answer, as: "ListAllMyBucketsResult", at: place.folder)
        var entries: [FileEntry] = [], seen: Set<FileLocation> = [], left = 0
        for node in root.children.filter({ $0.name == "Buckets" }).flatMap({ $0.all("Bucket") }) {
            guard let name = node["Name"].flatMap(RemoteName.init), case let location = place.child(name, isFolder: true), seen.insert(location).inserted else {
                left += 1
                continue
            }
            entries.append(folderEntry(location, isHidden: false, created: node["CreationDate"].flatMap(Self.isoDate)))
        }
        return ListPage(entries: entries, unsafeNames: left)
    }
}
