import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: a file on its way here, with no more than a few chunks of it in memory.

extension Client {
    func read(_ place: Place, range: ByteRange, expecting expected: ContentVersion?) async throws -> Reader {
        let location = place.file
        if place.isTop || place.isKnownFolder {
            _ = try await stat(place)
            throw FileSystemError(.wrongKind, at: location)
        }
        if range.length == 0 { return try await nothing(place, range, expected) }

        var headers: [String: String] = [:]
        let isPart = range.offset > 0 || range.length != nil
        if isPart {
            guard range.offset == 0 || !facts.ignoresRanges else { throw FileSystemError(.unsupported, at: location) }
            let last = range.length.map { range.offset.addingReportingOverflow($0 - 1) }.flatMap { $0.overflow ? nil : String($0.partialValue) } ?? ""
            headers["Range"] = "bytes=\(range.offset)-\(last)"
        }
        if let expected, expected.strength == .strong { headers["If-Match"] = expected.token }

        // An object can be stored with a content coding, which URLSession would undo by itself: "a.tar.gz" would arrive without
        // its gzip layer. The server is then asked to say nothing about the coding.
        for query in [[], [("response-content-encoding", "identity")]] {
            let opened = Locked<Exchange?>(nil)
            let answer = try await send("GET", bucket: place.bucket, key: place.key, query: query, headers: headers, keeping: .stream, at: location) { exchange in
                opened.withLock { $0 = exchange }
            }
            switch answer.status {
            case 412: throw FileSystemError(.changed, at: location)
            case 404 where answer.code != "NoSuchBucket":
                _ = try await stat(place)
                throw FileSystemError(expected == nil ? .wrongKind : .changed, at: location)
            case 416: return try await nothing(place, range, expected)
            default: break
            }
            guard answer.status == 200 || answer.status == 206, let exchange = opened.withLock({ $0 }) else {
                opened.withLock { $0 }?.stop()
                throw error(answer, at: location)
            }
            var isKept = false
            defer { if !isKept { exchange.stop() } }

            if let coding = answer.header("Content-Encoding")?.lowercased(), !["", "identity", "aws-chunked"].contains(coding) { continue }

            var size = answer.header("Content-Length").flatMap(Self.count)
            if answer.status == 206 {
                guard isPart, let part = Self.contentRange(answer.header("Content-Range")), part.start == range.offset else {
                    throw FileSystemError(.serverFailure, at: location, detail: "HTTP 206")
                }
                size = part.total
            } else if range.offset > 0 {
                note { $0.ignoresRanges = true }
                throw FileSystemError(.unsupported, at: location)
            }
            let entry = entry(answer, at: place, size: size)
            guard expected == nil || expected?.token == entry.version?.token else { throw FileSystemError(.changed, at: location) }
            var due = size.map { max(0, $0 - range.offset) }
            if let length = range.length { due = min(length, due ?? length) }
            isKept = true
            // Without a size, only the end of the answer tells
            return Reader(entry: entry, exchange: exchange, due: due ?? .max, isExact: size != nil, patience: patience)
        }
        throw FileSystemError(.unsupported, at: location, detail: Message.compressed)
    }

    /// A range that holds no bytes, which a server refuses
    private func nothing(_ place: Place, _ range: ByteRange, _ expected: ContentVersion?) async throws -> Reader {
        let entry = try await stat(place)
        guard entry.kind == .file else { throw FileSystemError(.wrongKind, at: place.file) }
        guard expected == nil || expected?.token == entry.version?.token else { throw FileSystemError(.changed, at: place.file) }
        guard range.length == 0 || range.offset >= entry.size ?? .max else { throw FileSystemError(.serverFailure, at: place.file, detail: "HTTP 416") }
        return Reader(entry: entry, exchange: nil, due: 0, isExact: true, patience: patience)
    }

    /// "bytes 0-4/10", or with "*" for a total the server does not know
    static func contentRange(_ header: String?) -> (start: Int64, total: Int64?)? {
        guard let match = header?.wholeMatch(of: /\s*bytes\s+(\d+)-(\d+)\/(\d+|\*)\s*/.ignoresCase()), let start = Int64(match.1) else { return nil }
        return (start, Int64(match.3))
    }
}

final class Reader: FileReader {
    let entry: FileEntry
    private let exchange: Exchange?
    private let isExact: Bool
    private let patience: S3Patience
    private struct State: Sendable {
        var due: Int64
        var isClosed = false
    }
    private let state: Locked<State>

    init(entry: FileEntry, exchange: Exchange?, due: Int64, isExact: Bool, patience: S3Patience) {
        self.entry = entry
        self.exchange = exchange
        self.isExact = isExact
        self.patience = patience
        state = Locked(State(due: due))
    }

    deinit { exchange?.stop() }

    func read(upTo count: Int) async throws -> Data? {
        let (due, isClosed) = state.withLock { ($0.due, $0.isClosed) }
        guard !isClosed, count > 0 else { throw FileSystemError(.invalidRequest, at: entry.location) }
        try Task.checkCancellation()
        guard due > 0, let exchange else { return nil }
        let part: Data?
        do {
            part = try await exchange.next(upTo: Int(min(Int64(count), due)), within: patience.silence)
        } catch let failure as WireFailure {
            guard !state.withLock({ $0.isClosed }) else { throw FileSystemError(.invalidRequest, at: entry.location) }
            throw failure.error(at: entry.location, isChange: false)
        }
        guard let part else {
            // An end that comes early must not look like the end of the file
            guard !isExact else { throw FileSystemError(.interrupted, at: entry.location) }
            state.withLock { $0.due = 0 }
            return nil
        }
        // What a server sends beyond the size it gave is never read
        if state.withLock({ $0.due -= Int64(part.count); return $0.due == 0 }) { exchange.abandon() }
        return part
    }

    func close() async {
        state.withLock { $0.isClosed = true }
        exchange?.stop()
    }
}
