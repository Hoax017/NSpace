import Foundation
import NSpaceContracts

// Private concern: files on their way. Neither direction holds more than a few chunks in memory.

// MARK: - Reading

extension Client {
    func read(_ file: RemoteLocation, range: ByteRange, expecting expected: ContentVersion?) async throws -> Reader {
        let location = FileLocation.remote(file)
        var entry = try await stat(file)
        // The file can change between the look and the answer. The look is repeated until both speak of one version.
        for _ in 0..<3 {
            guard entry.kind == .file else { throw FileSystemError(.wrongKind, at: location) }
            guard expected == nil || expected?.token == entry.version?.token else { throw FileSystemError(.changed, at: location) }
            if let reader = try await open(file, entry, range) { return reader }
            entry = try await stat(file)
        }
        throw FileSystemError(.changed, at: location)
    }

    /// nil when the answer is about another version than the entry
    private func open(_ file: RemoteLocation, _ entry: FileEntry, _ range: ByteRange) async throws -> Reader? {
        let location = entry.location
        var due = entry.size.map { max(0, $0 - range.offset) }
        if let length = range.length { due = min(length, due ?? length) }
        if due == 0 { return Reader(entry: entry, exchange: nil, due: 0, isExact: true, patience: patience) }

        var headers: [String: String] = [:]
        let isPart = range.offset > 0 || range.length != nil
        if isPart {
            guard range.offset == 0 || !facts.ignoresRanges else { throw FileSystemError(.unsupported, at: location) }
            let last = due.map { range.offset.addingReportingOverflow($0 - 1) }.flatMap { $0.overflow ? nil : String($0.partialValue) } ?? ""
            headers["Range"] = "bytes=\(range.offset)-\(last)"
        }
        if let version = entry.version, version.strength == .strong { headers["If-Match"] = version.token }

        let opened = Locked<Exchange?>(nil)
        let answer = try await send("GET", file, asFolder: false, headers: headers, keeping: .stream) { exchange in opened.withLock { $0 = exchange } }
        if answer.status == 412 || answer.status == 416 { return nil }
        guard answer.status == 200 || answer.status == 206, let exchange = opened.withLock({ $0 }) else {
            opened.withLock { $0 }?.stop()
            throw error(answer, at: location, isReading: true)
        }
        var isKept = false
        defer { if !isKept { exchange.stop() } }

        // URLSession undoes it by itself, and "a.tar.gz" would arrive without its gzip layer
        if let coding = answer.header("Content-Encoding")?.lowercased(), !coding.isEmpty, coding != "identity" {
            throw FileSystemError(.unsupported, at: location, detail: Message.compressed)
        }
        if answer.status == 206 {
            guard isPart, let part = Self.contentRange(answer.header("Content-Range")), part.start == range.offset else {
                throw FileSystemError(.serverFailure, at: location, detail: "HTTP 206")
            }
            if let total = part.total, let size = entry.size, total != size { return nil }
        } else {
            if range.offset > 0 {
                note { $0.ignoresRanges = true }
                throw FileSystemError(.unsupported, at: location)
            }
            if let length = answer.header("Content-Length").flatMap({ Int64($0) }), let size = entry.size, length != size { return nil }
        }
        if let tag = answer.header("ETag"), let version = entry.version, Self.isTag(version.token), !Self.matches(tag, version) {
            // Some servers give a file one tag here and another one in a listing. The same look twice, around the answer, settles it.
            guard try await stat(file).version?.token == version.token else { return nil }
        }
        isKept = true
        // Without a size, only the end of the answer tells
        return Reader(entry: entry, exchange: exchange, due: due ?? .max, isExact: entry.size != nil, patience: patience)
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
    private let patience: WebDAVPatience
    private struct State: Sendable {
        var due: Int64
        var isClosed = false
    }
    private let state: Locked<State>

    init(entry: FileEntry, exchange: Exchange?, due: Int64, isExact: Bool, patience: WebDAVPatience) {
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

// MARK: - Writing

extension Client {
    func write(_ file: RemoteLocation, options: WriteOptions) async throws -> Writer {
        let location = FileLocation.remote(file)
        guard !file.isRoot else { throw FileSystemError(options.disposition == .createNew ? .alreadyExists : .wrongKind, at: location) }
        guard options.size ?? 0 >= 0 else { throw FileSystemError(.invalidRequest, at: location) }
        guard try await capabilities().supports(.serverMove) else { throw FileSystemError(.unsupported, at: location, detail: Message.noMove) }
        // What stands in the way now is found before anything is sent. It is looked at again at the end.
        let existing = try await statIfThere(file)
        switch options.disposition {
        case .createNew: guard existing == nil else { throw FileSystemError(.alreadyExists, at: location) }
        case .replace(let expected):
            if let existing { try Self.check(existing, expected) }
        }
        return Writer(client: self, file: file, options: options)
    }
}

/// Sends to a hidden name in the same folder, checks that everything arrived, and then renames.
actor Writer: FileWriter {
    private enum Phase { case open, finished, committed }

    /// A file up to this size goes out at the end, in one request that can be sent again after signing in
    private static let small = 1 << 18

    private let client: Client
    private let file: RemoteLocation
    private let options: WriteOptions
    private let staged: RemoteLocation
    private var phase = Phase.open
    private var start = Data()
    private var count: Int64 = 0
    private var upload: Exchange?
    /// Something may be on the server under the hidden name
    private var hasStaged = false
    /// The rename that was sent, and did not clearly succeed, had a file to replace
    private let isReplacing = Locked(false)
    /// Now the only copy: the old file is gone and this one has not taken its name
    private var isOnlyCopy = false

    private var location: FileLocation { .remote(file) }

    init(client: Client, file: RemoteLocation, options: WriteOptions) {
        self.client = client
        self.file = file
        self.options = options
        staged = Client.staged(beside: file)
    }

    func write(_ data: Data) async throws {
        guard phase == .open else { throw FileSystemError(.invalidRequest, at: location) }
        try Task.checkCancellation()
        guard !data.isEmpty else { return }
        count += Int64(data.count)
        if let size = options.size, count > size { throw FileSystemError(.invalidRequest, at: location, detail: "More than the size given") }
        if upload == nil {
            guard start.count + data.count > Self.small else { return start.append(data) }
            try await open()
        }
        try await send(data)
    }

    /// Begins the upload with what was kept back
    private func open() async throws {
        if await client.needsRehearsal() {
            // An empty file first. It shows whether the server wants a password, has the folder and lets us write, while nothing is lost.
            try await putWhole(Data())
        }
        hasStaged = true
        do {
            upload = try await client.openUpload(staged, size: options.size)
        } catch let failure as WireFailure {
            throw failure.error(at: location, isChange: false)
        }
        let first = start
        start = Data()
        try await send(first)
    }

    private func send(_ data: Data) async throws {
        guard let upload else { return }
        do {
            guard let refusal = try await upload.send(data, within: client.patience.silence) else { return }
            upload.stop()
            throw refused(refusal)
        } catch let failure as WireFailure {
            throw failure.error(at: location, isChange: false)
        }
    }

    private func refused(_ head: HTTPURLResponse) -> FileSystemError {
        if head.statusCode == 401 { client.note { $0.hasTakenUpload = false } }
        // Nothing under the final name was touched, so the effect is known: none
        let error = client.error(Answer(status: head.statusCode, head: head), at: location)
        return FileSystemError(error.code, at: location, retryAfter: error.retryAfter, detail: error.detail)
    }

    private func putWhole(_ data: Data) async throws {
        hasStaged = true
        let answer: Answer
        do {
            answer = try await client.send("PUT", staged, asFolder: false, headers: ["Content-Type": "application/octet-stream", "Content-Length": String(data.count)],
                                           body: data, isChange: true)
        } catch let error as FileSystemError {
            throw FileSystemError(error.code, at: location, retryAfter: error.retryAfter, detail: error.detail)
        }
        guard answer.isSuccess, answer.status != 207 else { throw refused(answer.head) }
    }

    func commit() async throws -> FileEntry {
        guard phase == .open else { throw FileSystemError(.invalidRequest, at: location) }
        try Task.checkCancellation()
        phase = .finished
        guard options.size == nil || options.size == count else { throw FileSystemError(.invalidRequest, at: location, detail: "Less than the size given") }
        if let upload {
            upload.finishSending()
            do {
                let head = try await upload.answerHead(within: client.patience.work)
                guard (200..<300).contains(head.statusCode), head.statusCode != 207 else { throw refused(head) }
            } catch let failure as WireFailure {
                throw failure.error(at: location, isChange: false)
            }
        } else {
            try await putWhole(start)
            start = Data()
        }
        client.note { $0.hasTakenUpload = true }

        // A full disk, or a server that does not understand chunks, can hide behind a "Created"
        let arrived = try await client.stat(staged)
        guard arrived.kind == .file, arrived.size == nil || arrived.size == count else {
            throw FileSystemError(.serverFailure, at: location, detail: "The server stored \(arrived.size ?? 0) of \(count) bytes")
        }

        do {
            try await client.put(.move, staged, asFolder: false, at: file, options.disposition, isReplacing: isReplacing)
        } catch let error as FileSystemError {
            if [.alreadyExists, .changed, .wrongKind].contains(error.code) {
                isReplacing.withLock { $0 = false }   // Refused before anything was done
            } else if await isStranded() {
                throw FileSystemError(error.code, at: .remote(staged), effect: .unknown, detail: error.detail)
            }
            throw FileSystemError(error.code, at: location, effect: error.effect, retryAfter: error.retryAfter, detail: error.detail)
        }
        phase = .committed
        // Another size is somebody else's file already: its version must not pass for the one written here
        if let entry = await client.result(at: file), entry.kind == .file, entry.size == nil || entry.size == count { return entry }
        return FileEntry(location: location, kind: .file, size: count, isHidden: file.name?.value.hasPrefix(".") ?? false)
    }

    /// After a rename that failed: whether the old file went and the new one is still under its hidden name.
    /// `Overwrite: T` is allowed to be two steps, and only a look can tell where the server stopped.
    private func isStranded() async -> Bool {
        do {
            return try await findOnlyCopy()
        } catch {
            return false   // Not known, so `abort` looks again before it removes anything
        }
    }

    private func findOnlyCopy() async throws -> Bool {
        guard isReplacing.withLock({ $0 }) else { return false }
        if !isOnlyCopy {
            isOnlyCopy = try await inOwnTime(client.patience.cleaning) { [client, file, staged] in
                guard try await client.statIfThere(file) == nil else { return false }
                return try await client.statIfThere(staged) != nil
            }
        }
        return isOnlyCopy
    }

    func abort() async throws {
        guard phase != .committed else { return }
        phase = .finished
        start = Data()
        upload?.stop()
        guard hasStaged else { return }
        let leftover = FileSystemError(.serverFailure, at: .remote(staged), effect: .unknown)
        let isNeeded: Bool
        do {
            isNeeded = try await findOnlyCopy()
        } catch {
            throw leftover
        }
        guard !isNeeded else { throw leftover }
        do {
            try await inOwnTime(client.patience.cleaning) { [client, staged] in
                let answer = try await client.send("DELETE", staged, asFolder: false, isChange: true)
                guard answer.isSuccess && answer.status != 207 || answer.status == 404 || answer.status == 410 else { throw leftover }
            }
        } catch {
            throw leftover
        }
        hasStaged = false
    }
}
