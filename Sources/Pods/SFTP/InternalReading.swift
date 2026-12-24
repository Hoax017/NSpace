import Foundation
import NSpaceContracts

// Private concern: reading a file, with a growing number of requests ahead of the caller

extension SFTPFileSystem {
    func openReader(_ file: FileLocation, _ path: Data, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        let session = try await session(at: file)
        // Looked at first: opening follows a link, and opening a pipe can block the server for good
        let seen = try await session.attributes(path, file)
        guard seen.type == FileType.file else { throw FileSystemError(.wrongKind, at: file) }
        if let version, version != seen.version { throw FileSystemError(.changed, at: file) }
        let handle = try await session.open(.open, at: file) {
            $0.add(path)
            $0.add(OpenFlags.read)
            $0.add(Attributes())
        }
        do {
            // Another file may have taken the name in between
            let opened = try await session.send(.fstat) { $0.add(handle) }.attributes(at: file)
            guard opened.type == FileType.file || opened.type == nil, opened.version == seen.version else {
                throw FileSystemError(.changed, at: file)
            }
        } catch {
            _ = session.close(handle)
            throw error
        }
        return Reader(connector, session, handle: handle, seen, entry: seen.entry(file), range: range)
    }
}

private actor Reader: FileReader {
    private struct Piece {
        let offset: Int64
        let count: Int
        let answer: Answer
    }

    nonisolated let entry: FileEntry
    private let connector: Connector
    private let session: Session
    private let handle: Data
    private let seen: Attributes
    /// Where the range ends, if the file is as long as that
    private let end: Int64

    /// Requests on their way, in the order of the file
    private var pieces: [Piece] = []
    private var window = 2
    private static let widest = 64
    private var nextOffset: Int64
    /// In order, and not handed out yet
    private var ready = Data()
    private var position: Int64
    private var check: Answer?
    private var isAtEnd = false
    private var isClosed = false

    init(_ connector: Connector, _ session: Session, handle: Data, _ seen: Attributes, entry: FileEntry, range: ByteRange) {
        self.connector = connector
        self.session = session
        self.handle = handle
        self.seen = seen
        self.entry = entry
        nextOffset = range.offset
        position = range.offset
        let (end, overflow) = range.offset.addingReportingOverflow(range.length ?? .max)
        self.end = overflow ? .max : end
    }

    deinit { if !isClosed { _ = session.close(handle) } }

    /// The last byte expected. Files made up on the fly, as in /proc, say 0 and hold more.
    private var expectedEnd: Int64? {
        guard let size = entry.size else { return end == .max ? nil : end }
        return min(size, end)
    }

    func read(upTo count: Int) async throws -> Data? {
        guard !isClosed, count > 0 else { throw FileSystemError(.invalidRequest, at: entry.location) }
        try Task.checkCancellation()
        while ready.isEmpty {
            if isAtEnd || position >= end { return nil }
            try await receive()
        }
        let part = Data(ready.prefix(count))
        ready = Data(ready.dropFirst(count))
        return part
    }

    private func receive() async throws {
        ask()
        guard let piece = pieces.first else { throw FileSystemError(.serverFailure, at: entry.location) }
        let reply = try await answer(of: piece.answer)
        pieces.removeFirst()
        switch reply {
        case .data(let data):
            guard !data.isEmpty, data.count <= piece.count else { throw FileSystemError(.serverFailure, at: entry.location) }
            if data.count < piece.count {
                // A short answer is allowed before the end. The gap is asked for again, and the look at the end repeated.
                pieces.insert(request(piece.offset + Int64(data.count), piece.count - data.count), at: 0)
                check = nil
            }
            position += Int64(data.count)
            window = min(Self.widest, window * 2)
            // Checked before the last bytes go out: a caller need not ask again after them
            if let expectedEnd, position >= expectedEnd { try await checkVersion() }
            ready = data
        case .status(let status) where status.code == ServerStatus.endOfFile:
            guard position >= expectedEnd ?? 0 else { throw FileSystemError(.changed, at: entry.location) }
            try await checkVersion()
            isAtEnd = true
        case .status(let status):
            throw status.error(at: entry.location)
        default:
            throw FileSystemError(.serverFailure, at: entry.location)
        }
    }

    private func ask() {
        let size = entry.size ?? .max
        while pieces.count < window, nextOffset < end {
            // Past the known size one request at a time looks for the end
            if nextOffset >= size, pieces.contains(where: { $0.offset >= size }) { break }
            var count = min(Int64(session.chunkSize), end - nextOffset)
            if nextOffset < size { count = min(count, size - nextOffset) }
            pieces.append(request(nextOffset, Int(count)))
            nextOffset += count
            if let expectedEnd, nextOffset == expectedEnd, check == nil { check = askVersion() }
        }
    }

    private func request(_ offset: Int64, _ count: Int) -> Piece {
        Piece(offset: offset, count: count, answer: session.send(.read) {
            $0.add(handle)
            $0.add(UInt64(offset))
            $0.add(UInt32(count))
        })
    }

    private func askVersion() -> Answer { session.send(.fstat) { $0.add(handle) } }

    private func checkVersion() async throws {
        let asked = check ?? askVersion()
        check = asked
        guard case .attributes(let now) = try await answer(of: asked).orThrow(at: entry.location) else {
            throw FileSystemError(.serverFailure, at: entry.location)
        }
        guard now.size == seen.size, now.modified == seen.modified else { throw FileSystemError(.changed, at: entry.location) }
        // Data beyond the size the server gives: what comes next is checked again
        if position > entry.size ?? .max { check = nil }
    }

    private func answer(of request: Answer) async throws -> Reply {
        do {
            let reply = try await request.reply(at: entry.location)
            guard !isClosed else { throw FileSystemError(.invalidRequest, at: entry.location) }
            return reply
        } catch {
            throw isClosed ? FileSystemError(.invalidRequest, at: entry.location) : error
        }
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        // A read that still waits ends now. The answers that come are dropped.
        for piece in pieces { piece.answer.finish(.failure(FileSystemError(.invalidRequest, at: entry.location))) }
        check?.finish(.failure(FileSystemError(.invalidRequest, at: entry.location)))
        pieces = []
        ready = Data()
        _ = session.close(handle)
    }
}
