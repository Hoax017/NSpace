import Foundation
import NSpaceContracts
import NSpaceWeb
import UniformTypeIdentifiers

// Private concern: a file on its way to the server. A small one goes in one request at the end. A larger one goes in parts, which
// belong to an upload that nobody sees until it is completed.

extension Client {
    func write(_ place: Place, options: WriteOptions) async throws -> Writer {
        guard options.size ?? 0 >= 0 else { throw FileSystemError(.invalidRequest, at: place.file) }
        guard options.size ?? 0 <= sizes.largestFile else { throw FileSystemError(.fileTooLarge, at: place.file) }
        try await checkTarget(place, options.disposition)
        return Writer(client: self, place: place, options: options)
    }

    /// Browsers and other programs go by it. Without one a web page would be offered as a download.
    static func contentType(_ place: Place) -> String? {
        let ext = ((place.names.last?.value ?? "") as NSString).pathExtension
        return ext.isEmpty ? nil : UTType(filenameExtension: ext)?.preferredMIMEType
    }

    // MARK: The requests of an upload in parts

    func beginUpload(_ place: Place, headers: [String: String]) async throws -> String {
        let answer = try await send("POST", bucket: place.bucket, key: place.key, query: [("uploads", "")], headers: headers, keeping: .collect, isChange: true, at: place.file)
        guard answer.isSuccess else { throw error(answer, at: place.file, isChange: true) }
        do {
            let root = try XMLNode.read(answer.body)
            guard root.name == "InitiateMultipartUploadResult", let id = root["UploadId"], !id.isEmpty else { throw XMLError(reason: .notWellFormed) }
            return id
        } catch is XMLError {
            throw FileSystemError(.serverFailure, at: place.file, effect: .unknown, detail: Message.unreadable)
        }
    }

    /// Sends a part, and again when it got lost. That is safe, unlike any other change: the same number of the same upload gets
    /// the same bytes, and nobody sees them yet.
    func sendPart(_ number: Int, of upload: String, to place: Place, headers: [String: String] = [:], body: Data, isCopy: Bool = false) async throws -> String {
        var delay = patience.retryDelay
        for attempt in 1... {
            do {
                var answer = try await send("PUT", bucket: place.bucket, key: place.key, query: [("partNumber", String(number)), ("uploadId", upload)], headers: headers,
                                            body: body, keeping: isCopy ? .collect : .none, within: isCopy ? patience.work : nil, at: place.file)
                guard answer.isSuccess else { throw error(answer, at: place.file) }
                var tag = answer.header("ETag")
                if isCopy {
                    if answer.readError() != nil { throw Self.error(status: 500, code: answer.code, at: place.file) }
                    tag = try await read(answer, as: "CopyPartResult", at: place.file)["ETag"]
                }
                guard let version = Self.version(tag: tag, size: nil, modified: nil) else {
                    throw FileSystemError(.serverFailure, at: place.file, detail: Message.unreadable)
                }
                return version.token
            } catch let error as FileSystemError where [.offline, .interrupted, .timedOut, .throttled, .serverFailure].contains(error.code) && attempt < 4 {
                try await Task.sleep(for: max(error.retryAfter ?? .zero, delay * Double.random(in: 0.75...1.25)))
                delay *= 2
            }
        }
        throw FileSystemError(.serverFailure, at: place.file)
    }

    func completeUpload(_ id: String, _ tags: [Int: String], at place: Place, _ disposition: WriteDisposition) async throws -> String? {
        let body = Data(("<CompleteMultipartUpload xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">" + tags.sorted { $0.key < $1.key }.map {
            "<Part><PartNumber>\($0.key)</PartNumber><ETag>\(XMLNode.escaped($0.value))</ETag></Part>"
        }.joined() + "</CompleteMultipartUpload>").utf8)
        let isRepeated = Locked(false)
        return try await store(.complete, at: place, disposition) { condition, headers in
            let wasRefused = isRepeated.withLock { let was = $0; $0 = true; return was }
            var headers = headers
            headers["Content-Type"] = "application/xml"
            let answer = try await send("POST", bucket: place.bucket, key: place.key, query: [("uploadId", id)], headers: headers, body: body, keeping: .collect,
                                        within: patience.work, isChange: true, at: place.file)
            if answer.status == 404, answer.code == "NoSuchUpload" {
                // Some servers drop the parts when a condition fails
                throw FileSystemError(wasRefused ? .changed : .serverFailure, at: place.file, detail: wasRefused ? nil : Message.incomplete)
            }
            return try outcome(answer, condition, result: "CompleteMultipartUploadResult", at: place.file)
        }
    }

    func abortUpload(_ id: String, at place: Place) async throws {
        let answer = try await send("DELETE", bucket: place.bucket, key: place.key, query: [("uploadId", id)], at: place.file)
        guard answer.isSuccess || answer.status == 404 else { throw error(answer, at: place.file) }
    }
}

actor Writer: FileWriter {
    private enum Phase { case open, finished, committed }

    private let client: Client
    private let place: Place
    private let options: WriteOptions
    private var phase = Phase.open
    private var buffer = Data()
    private var count: Int64 = 0

    private var upload: String?
    /// The server was asked to begin one, and nobody knows whether it did
    private var isUploadLost = false
    private var sent = 0
    /// By number. Those that are done stay out of here.
    private var underway: [Int: Task<String, any Error>] = [:]
    private var tags: [Int: String] = [:]

    init(client: Client, place: Place, options: WriteOptions) {
        self.client = client
        self.place = place
        self.options = options
    }

    /// Of the part that is being filled
    private var partSize: Int { options.size.map(client.sizes.part(for:)) ?? client.sizes.part(number: sent + 1) }

    func write(_ data: Data) async throws {
        guard phase == .open else { throw FileSystemError(.invalidRequest, at: place.file) }
        try Task.checkCancellation()
        count += Int64(data.count)
        if let size = options.size, count > size { throw FileSystemError(.invalidRequest, at: place.file) }
        guard count <= client.sizes.largestFile else { throw FileSystemError(.fileTooLarge, at: place.file) }
        var rest = data[...]
        while !rest.isEmpty {
            // Only once more bytes come: the last part goes with the commit, and a file of one part goes whole
            if buffer.count >= partSize { try await sendBuffer() }
            let next = rest.prefix(partSize - buffer.count)
            buffer.append(next)
            rest = rest.dropFirst(next.count)
        }
    }

    private func sendBuffer() async throws {
        guard sent < client.sizes.parts else { throw FileSystemError(.fileTooLarge, at: place.file) }
        let id: String
        if let upload {
            id = upload
        } else {
            do {
                id = try await client.beginUpload(place, headers: ["Content-Type": Client.contentType(place) ?? "application/octet-stream"])
            } catch {
                isUploadLost = error is CancellationError || (error as? FileSystemError)?.effect == .unknown
                // Nothing under the final name was touched
                guard let error = error as? FileSystemError else { throw error }
                throw FileSystemError(error.code, at: place.file, retryAfter: error.retryAfter, detail: error.detail)
            }
            upload = id
        }
        // Ended while this was waiting
        guard phase != .committed, !Task.isCancelled else { throw CancellationError() }
        let body = buffer
        buffer = Data()
        while !underway.isEmpty, (underway.count + 1) * body.count > client.sizes.inFlight { try await collectOldest() }
        sent += 1
        underway[sent] = Task { [client, place, sent] in try await client.sendPart(sent, of: id, to: place, body: body) }
    }

    private func collectOldest() async throws {
        guard let number = underway.keys.min(), let task = underway[number] else { return }
        let others = Array(underway.values)
        do {
            tags[number] = try await withTaskCancellationHandler { try await task.value } onCancel: { for task in others { task.cancel() } }
            underway[number] = nil
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    func commit() async throws -> FileEntry {
        guard phase == .open else { throw FileSystemError(.invalidRequest, at: place.file) }
        try Task.checkCancellation()
        phase = .finished
        guard options.size == nil || options.size == count else { throw FileSystemError(.invalidRequest, at: place.file) }
        let tag: String?
        if upload == nil {
            tag = try await client.put(buffer, type: Client.contentType(place), at: place, options.disposition)
        } else {
            try await sendBuffer()
            while !underway.isEmpty { try await collectOldest() }
            guard let upload, tags.count == sent else { throw FileSystemError(.serverFailure, at: place.file, detail: Message.incomplete) }
            tag = try await client.completeUpload(upload, tags, at: place, options.disposition)
        }
        phase = .committed
        buffer = Data()
        return try await client.result(at: place, tag: tag, size: count)
    }

    func abort() async throws {
        guard phase != .committed else { return }
        phase = .finished
        buffer = Data()
        guard !isUploadLost else { throw FileSystemError(.serverFailure, effect: .unknown, detail: Message.unfinished) }
        guard let id = upload else { return }
        let late = Array(underway.values)
        for task in late { task.cancel() }
        for task in late { _ = await task.result }
        underway = [:]
        do {
            try await inOwnTime(client.patience.cleaning) { [client, place] in
                try await client.abortUpload(id, at: place)
                // A part that was on its way can arrive after the upload is gone, and then stay
                if !late.isEmpty { try await client.abortUpload(id, at: place) }
            }
        } catch {
            throw FileSystemError(.serverFailure, at: place.file, effect: .unknown, detail: Message.unfinished)
        }
        upload = nil
    }
}
