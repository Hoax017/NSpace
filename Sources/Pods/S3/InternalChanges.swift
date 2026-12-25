import CryptoKit
import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: requests that change something. Each is sent once. What is under the target name is looked at just before, and
// the server is asked to check it again in the same step where it can.

enum Outcome: Sendable {
    case stored(tag: String?)
    /// Something else is under the name by now. `isProof`: only a server that checks conditions answers so.
    case taken(isProof: Bool)
    /// The server does not know the condition, and did nothing
    case notImplemented
}

extension Client {
    /// No object has it, so a request with it cannot succeed where conditions are checked
    static let impossibleTag = "\"" + String(repeating: "0", count: 32) + "\""

    /// What a write may take the place of
    static func check(_ existing: FileEntry?, _ disposition: WriteDisposition) throws {
        guard let existing else { return }
        guard case .replace(let expected) = disposition else { throw FileSystemError(.alreadyExists, at: existing.location) }
        guard existing.kind == .file else { throw FileSystemError(.wrongKind, at: existing.location) }
        guard expected == nil || expected?.token == existing.version?.token else { throw FileSystemError(.changed, at: existing.location) }
    }

    /// Puts something under a name, under conditions that hold for what is there now, so that nothing is replaced unseen.
    /// `send` gets the headers and does it. It is asked again only after the server refused the condition, and so did nothing.
    func store(_ act: Condition.Act, at place: Place, _ disposition: WriteDisposition,
               _ send: (Condition.Header?, [String: String]) async throws -> Outcome) async throws -> String? {
        for turn in 0..<5 {
            let free = Condition(act: act, header: .noneMatch)
            var existing: FileEntry?
            if turn > 0 || disposition != .createNew || !facts.kept.contains(free) { existing = try await lookForFile(place) }
            try Self.check(existing, disposition)
            var condition: Condition? = free, value = "*"
            if let existing {
                condition = existing.version?.strength == .strong ? Condition(act: act, header: .match) : nil
                value = existing.version?.token ?? ""
            }
            if let wanted = condition, facts.refused.contains(wanted) { condition = nil }
            switch try await send(condition?.header, condition.map { [$0.header.rawValue: value] } ?? [:]) {
            case .stored(let tag): return tag
            case .taken(let isProof):
                if isProof, let condition { note { $0.kept.insert(condition) } }
            case .notImplemented:
                guard let condition else { throw FileSystemError(.unsupported, at: place.file) }
                note { $0.refused.insert(condition) }
            }
        }
        // It changes faster than we can look, or the server contradicts itself. Then nothing is overwritten.
        throw FileSystemError(.changed, at: place.file)
    }

    /// What an answer to such a request says. A success can hide an error in its body.
    func outcome(_ answer: Answer, _ condition: Condition.Header?, result: String? = nil, at location: FileLocation) throws -> Outcome {
        var answer = answer, status = answer.status, tag = answer.header("ETag")
        if answer.isSuccess, let result {
            if answer.readError() == nil {
                do {
                    let root = try XMLNode.read(answer.body)
                    guard root.name == result, let found = root["ETag"] else { throw XMLError(reason: .notWellFormed) }
                    tag = found
                } catch is XMLError {
                    throw FileSystemError(.serverFailure, at: location, effect: .unknown, detail: Message.unreadable)
                }
            } else {
                status = answer.code == "PreconditionFailed" ? 412 : answer.code == "ConditionalRequestConflict" ? 409 : 500
            }
        }
        switch (status, answer.code) {
        case (200..<300, _): return .stored(tag: tag)
        case (412, _): return .taken(isProof: true)
        case (404, "NoSuchKey") where condition == .match: return .taken(isProof: true)
        case (409, _): return .taken(isProof: false)
        case (501, _), (_, "NotImplemented"), (400, "InvalidArgument"), (400, "InvalidRequest"):
            if condition != nil { return .notImplemented }
        default: break
        }
        throw Self.error(status: status, code: answer.code, at: location, isChange: true, retryAfter: error(answer, at: location).retryAfter)
    }

    private func outcomeIfClear(_ answer: Answer, _ condition: Condition.Header, at location: FileLocation) throws -> Outcome? {
        do {
            return try outcome(answer, condition, at: location)
        } catch let error as FileSystemError where error.effect == .none {
            return nil
        }
    }

    /// A small file in one request. Nobody sees any of it before the server has it all.
    func put(_ data: Data, type: String?, at place: Place, _ disposition: WriteDisposition) async throws -> String? {
        let location = place.file
        func put(_ headers: [String: String]) async throws -> Answer {
            var headers = headers
            headers["Content-Type"] = type ?? "application/octet-stream"
            return try await send("PUT", bucket: place.bucket, key: place.key, headers: headers, body: data, isChange: true, at: location)
        }
        let match = Condition(act: .put, header: .match), free = Condition(act: .put, header: .noneMatch)
        var tag = try await store(.put, at: place, disposition) { condition, headers in
            let facts = self.facts
            if condition == .noneMatch, data.count <= sizes.trial, !facts.kept.contains(match), !facts.refused.contains(match) {
                // Does this server check conditions at all? Most that do not ignore them without a word. The name was free a moment
                // ago, so a condition that cannot hold must be refused. A server that ignores it stores the file instead, which is
                // what was wanted anyway: nothing has to be cleaned up.
                // The other condition goes along, for a server that checks only that one.
                let trial = try await put([Condition.Header.match.rawValue: Self.impossibleTag, Condition.Header.noneMatch.rawValue: "*"])
                // Any other refusal can be about the two together. The real request will show what is wrong.
                switch trial.isSuccess || [404, 412].contains(trial.status) ? try outcomeIfClear(trial, .match, at: location) : nil {
                case .stored(let tag):
                    note { $0.refused.insert(match) }
                    return .stored(tag: tag)
                case .taken(let isProof): if isProof { note { $0.kept.insert(match) } }
                case .notImplemented, nil: break
                }
            }
            return try outcome(try await put(headers), condition, at: location)
        }
        // The same question about "only if the name is free", asked about our own file while it is still the one just written
        let facts = self.facts
        if data.count <= sizes.trial, facts.kept.contains(match), !facts.kept.contains(free), !facts.refused.contains(free),
           let version = Self.version(tag: tag, size: nil, modified: nil), version.strength == .strong {
            do {
                switch try outcome(try await put([Condition.Header.match.rawValue: version.token, Condition.Header.noneMatch.rawValue: "*"]), nil, at: location) {
                case .stored(let again):
                    note { $0.refused.insert(free) }
                    tag = again
                case .taken(let isProof): if isProof { note { $0.kept.insert(free) } }
                case .notImplemented: break
                }
            } catch {
                // The file is in place. Only the question stays open.
            }
        }
        return tag
    }

    /// What is there after a change that succeeded. When the server does not say, or shows what somebody else has put there since,
    /// the entry holds what is known: the change is made all the same, and an error would claim otherwise.
    func result(at place: Place, tag: String?, size: Int64?) async throws -> FileEntry {
        let version = Self.version(tag: tag, size: nil, modified: nil)
        var found: FileEntry?
        do {
            found = try await lookForFile(place)
        } catch {
            found = nil
        }
        if let found, version == nil || found.version?.token == version?.token {
            if size == nil || found.size == nil || found.size == size { return found }
            if version != nil { throw FileSystemError(.serverFailure, at: place.file, effect: .unknown, detail: Message.incomplete) }
        }
        return FileEntry(location: place.file, kind: .file, size: size, isHidden: place.isHidden, version: version)
    }

    // MARK: Folders

    /// A folder is an empty object whose key ends with a slash. Everybody does it so, Amazon's own console too.
    func createFolder(_ place: Place) async throws -> FileEntry {
        let location = place.folder
        guard !place.isTop else {
            // Buckets are made on the server: the name is taken worldwide, and there is more to decide than a name
            guard place.location.isRoot else {
                throw FileSystemError(try await buckets(at: place).contains(place.bucket ?? "") ? .alreadyExists : .unsupported, at: location)
            }
            throw FileSystemError(.alreadyExists, at: location)
        }
        guard try await lookFor(place) == nil else { throw FileSystemError(.alreadyExists, at: location) }
        var headers = [Condition.Header.noneMatch.rawValue: "*"]
        let free = Condition(act: .put, header: .noneMatch)
        for _ in 0..<2 {
            if facts.refused.contains(free) { headers = [:] }
            let answer = try await send("PUT", bucket: place.bucket, key: place.prefix, headers: headers, isChange: true, at: location)
            switch try outcome(answer, headers.isEmpty ? nil : .noneMatch, at: location) {
            case .stored: return folderEntry(location, isHidden: place.isHidden)
            case .taken(let isProof):
                if isProof { note { $0.kept.insert(free) } }
                throw FileSystemError(.alreadyExists, at: location)
            case .notImplemented: note { $0.refused.insert(free) }
            }
        }
        throw FileSystemError(.unsupported, at: location)
    }

    private func buckets(at place: Place) async throws -> [String] {
        let root = Place(location: RemoteLocation(connection: endpoint.connection), bucket: nil, names: [], isKnownFolder: true)
        return try await buckets(root).entries.compactMap { $0.location.remote?.name?.value }
    }

    // MARK: Deletion

    func delete(_ place: Place, recursively: Bool, expecting expected: ContentVersion?) async throws {
        let location = FileLocation.remote(place.location)
        guard !place.location.isRoot else { throw FileSystemError(.invalidRequest, at: location) }
        guard !place.isTop else { throw FileSystemError(.unsupported, at: location) }
        let act = Condition(act: .delete, header: .match)
        for _ in 0..<5 {
            let found = try await stat(place)
            guard expected == nil || expected?.token == found.version?.token else { throw FileSystemError(.changed, at: location) }
            guard found.kind == .file else { return try await deleteFolder(place, recursively: recursively) }
            // Even when the caller does not care: what goes is then what was looked at
            var headers: [String: String] = [:]
            if let version = found.version, version.strength == .strong, !facts.refused.contains(act) { headers[act.header.rawValue] = version.token }
            let answer = try await send("DELETE", bucket: place.bucket, key: place.key, headers: headers, isChange: true, at: location)
            switch try outcome(answer, headers.isEmpty ? nil : .match, at: location) {
            case .stored: return
            case .taken(let isProof): if isProof { note { $0.kept.insert(act) } }
            case .notImplemented:
                guard !headers.isEmpty else { throw FileSystemError(.unsupported, at: location) }
                note { $0.refused.insert(act) }
            }
        }
        throw FileSystemError(.changed, at: location)
    }

    private func deleteFolder(_ place: Place, recursively: Bool) async throws {
        let location = place.folder
        if recursively {
            // First all keys are looked at, and nothing is deleted when the user could not have seen one of them
            try await forEachPage(below: place) { page in
                guard page.unreadable == 0, page.objects.allSatisfy({ Self.isPlain($0.key, below: place) }) else {
                    throw FileSystemError(.folderNotEmpty, at: location)
                }
            }
            let hasDeleted = Locked(false)
            do {
                try await forEachPage(below: place) { page in
                    // Something new can have come since
                    let keys = page.objects.map(\.key).filter { $0.utf8.count > place.prefix.utf8.count && Self.isPlain($0, below: place) }
                    if !keys.isEmpty { try await self.delete(keys, bucket: place.bucket, at: location) { hasDeleted.withLock { $0 = true } } }
                }
            } catch let error as FileSystemError where hasDeleted.withLock({ $0 }) && error.effect == .none {
                throw FileSystemError(error.code, at: location, effect: .unknown, retryAfter: error.retryAfter, detail: error.detail)
            }
        }
        let rest = try await keys(bucket: place.bucket, prefix: place.prefix, isDeep: true, after: nil, atMost: 2, at: location)
        guard rest.prefixes.isEmpty, rest.unreadable == 0, rest.objects.allSatisfy({ $0.key.utf8.count == place.prefix.utf8.count }) else {
            throw FileSystemError(.folderNotEmpty, at: location, effect: recursively ? .unknown : .none)
        }
        // The marker goes last. A folder that nobody made is gone with what was in it.
        guard !rest.objects.isEmpty else { return }
        let answer = try await send("DELETE", bucket: place.bucket, key: place.prefix, isChange: true, at: location)
        guard answer.isSuccess || answer.status == 404 else { throw error(answer, at: location, isChange: true) }
    }

    private func forEachPage(below place: Place, _ body: (KeyPage) async throws -> Void) async throws {
        var token: String?
        for _ in 0..<sizes.pages * 10 {
            let page = try await keys(bucket: place.bucket, prefix: place.prefix, isDeep: true, after: token, atMost: sizes.page, at: place.folder)
            try await body(page)
            token = page.next
            if token == nil { return }
        }
        throw FileSystemError(.serverFailure, at: place.folder, detail: Message.tooMany)
    }

    /// Whether every part of the key below the folder shows in a listing. Folders end with a slash.
    static func isPlain(_ key: String, below place: Place) -> Bool {
        var parts = key.utf8.dropFirst(place.prefix.utf8.count).split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true { parts.removeLast() }
        return parts.allSatisfy { RemoteName(String(decoding: $0, as: UTF8.self)) != nil }
    }

    /// Many objects at once. `began` runs as soon as some of them may be gone.
    private func delete(_ keys: [String], bucket: String?, at location: FileLocation, began: @escaping @Sendable () -> Void) async throws {
        // XML has no way to write most control characters
        func isWritable(_ key: String) -> Bool { !key.unicodeScalars.contains { $0.value < 32 || $0.value == 0xFFFE || $0.value == 0xFFFF } }
        let takesBatches = !facts.refusesBatches
        let batch = keys.filter { takesBatches && isWritable($0) }
        var single = keys.filter { !takesBatches || !isWritable($0) }
        if !batch.isEmpty {
            let body = Data(("<Delete xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Quiet>true</Quiet>"
                + batch.map { "<Object><Key>\(XMLNode.escaped($0))</Key></Object>" }.joined() + "</Delete>").utf8)
            let headers = ["Content-Type": "application/xml", "Content-MD5": Data(Insecure.MD5.hash(data: body)).base64EncodedString()]
            var answer = try await send("POST", bucket: bucket, query: [("delete", "")], headers: headers, body: body, keeping: .collect,
                                        within: patience.work, isChange: true, at: location)
            if answer.status == 501 || answer.status == 405 || answer.code == "NotImplemented" {
                note { $0.refusesBatches = true }
                single = keys
            } else {
                guard answer.isSuccess else { throw error(answer, at: location, isChange: true) }
                began()
                if answer.readError() != nil { throw Self.error(status: 500, code: answer.code, at: location, isChange: true) }
                let root: XMLNode
                do {
                    root = try XMLNode.read(answer.body)
                } catch {
                    throw FileSystemError(.serverFailure, at: location, effect: .unknown, detail: Message.unreadable)
                }
                guard root.name == "DeleteResult" else { throw FileSystemError(.serverFailure, at: location, effect: .unknown, detail: Message.unreadable) }
                if let refusal = root.all("Error").first {
                    let isDenied = ["AccessDenied", "InvalidObjectState"].contains(refusal["Code"] ?? "")
                    throw FileSystemError(isDenied ? .permissionDenied : .serverFailure, at: location, effect: .unknown)
                }
            }
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var rest = single[...]
            func next() {
                guard let key = rest.popFirst() else { return }
                group.addTask {
                    let answer = try await self.send("DELETE", bucket: bucket, key: key, isChange: true, at: location)
                    guard answer.isSuccess || answer.status == 404 else { throw self.error(answer, at: location, isChange: true) }
                    began()
                }
            }
            for _ in 0..<Self.places { next() }
            while try await group.next() != nil { next() }
        }
    }

    // MARK: Copy

    func copy(_ file: Place, to target: Place, _ disposition: WriteDisposition) async throws -> FileEntry {
        let to = target.file
        guard !file.isTop else { throw FileSystemError(.wrongKind, at: .remote(file.location)) }
        let source = try await stat(file)
        guard source.kind == .file else { throw FileSystemError(.wrongKind, at: source.location) }
        try await checkTarget(target, disposition)
        guard file.bucket != target.bucket || file.key.utf8.elementsEqual(target.key.utf8) == false else {
            throw FileSystemError(disposition == .createNew ? .alreadyExists : .invalidRequest, at: to)
        }
        var headers = ["x-amz-copy-source": "/" + Signer.encoded(file.bucket ?? "") + "/" + Signer.encoded(file.key, asPath: true)]
        if let version = source.version, version.strength == .strong { headers["x-amz-copy-source-if-match"] = version.token }
        if let size = source.size, size > sizes.largestCopy { return try await copyInParts(file, size, headers, to: target, disposition) }

        let isRepeated = Locked(false)
        let tag = try await store(.copy, at: target, disposition) { condition, conditions in
            // The refusal can mean the source as well
            if isRepeated.withLock({ let was = $0; $0 = true; return was }), try await lookForFile(file)?.version != source.version {
                throw FileSystemError(.changed, at: source.location)
            }
            let answer = try await send("PUT", bucket: target.bucket, key: target.key, headers: headers.merging(conditions) { $1 }, keeping: .collect,
                                        within: patience.work, isChange: true, at: to)
            if answer.status == 404, answer.code == "NoSuchKey", try await lookForFile(file) == nil { throw FileSystemError(.notFound, at: source.location) }
            return try outcome(answer, condition, result: "CopyObjectResult", at: to)
        }
        return try await result(at: target, tag: tag, size: source.size)
    }

    /// Refuses what is in the way before anything is sent. It is looked at again at the end.
    func checkTarget(_ target: Place, _ disposition: WriteDisposition) async throws {
        guard !target.isTop else {
            guard target.location.isRoot else { throw FileSystemError(.unsupported, at: .remote(target.location)) }
            throw FileSystemError(disposition == .createNew ? .alreadyExists : .wrongKind, at: .remote(target.location))
        }
        try Self.check(try await lookFor(target), disposition)
    }

    private func copyInParts(_ file: Place, _ size: Int64, _ source: [String: String], to target: Place, _ disposition: WriteDisposition) async throws -> FileEntry {
        let to = target.file
        // A copy in one request takes these along by itself
        guard let answer = try await head(file)?.answer else { throw FileSystemError(.notFound, at: file.file) }
        var headers: [String: String] = [:]
        for (name, value) in answer.head.allHeaderFields {
            guard let name = (name as? String)?.lowercased(), let value = value as? String else { continue }
            if ["content-type", "cache-control", "content-disposition", "content-encoding", "content-language", "expires", "x-amz-storage-class"].contains(name)
                || name.hasPrefix("x-amz-meta-") { headers[name] = value }
        }
        let parts = Int64(sizes.parts), length = max(sizes.copyPart, (size + parts - 1) / parts)
        let id = try await beginUpload(target, headers: headers)
        do {
            let tags = try await withThrowingTaskGroup(of: (Int, String).self) { group in
                var number = 0, found: [Int: String] = [:]
                func next() {
                    let start = Int64(number) * length
                    guard start < size else { return }
                    number += 1
                    group.addTask { [number] in
                        var headers = source
                        headers["x-amz-copy-source-range"] = "bytes=\(start)-\(min(size, start + length) - 1)"
                        return (number, try await self.sendPart(number, of: id, to: target, headers: headers, body: Data(), isCopy: true))
                    }
                }
                for _ in 0..<4 { next() }
                while let (number, tag) = try await group.next() {
                    found[number] = tag
                    next()
                }
                return found
            }
            let tag = try await completeUpload(id, tags, at: target, disposition)
            return try await result(at: target, tag: tag, size: size)
        } catch {
            do {
                try await inOwnTime(patience.cleaning) { try await self.abortUpload(id, at: target) }
            } catch {
                throw FileSystemError(.serverFailure, at: to, effect: .unknown, detail: Message.unfinished)
            }
            throw error
        }
    }
}
