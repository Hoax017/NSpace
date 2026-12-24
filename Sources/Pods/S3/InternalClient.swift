import CryptoKit
import Foundation
import NSpaceContracts

// Private concern: one request at a time, signed for the right region, and its answer turned into an entry or an error.

/// A condition on what is under the target name, for one kind of request. Servers support them one by one.
struct Condition: Sendable, Hashable {
    enum Act: Sendable { case put, complete, copy, delete }
    enum Header: String, Sendable { case match = "If-Match", noneMatch = "If-None-Match" }
    let act: Act
    let header: Header
}

/// What the server showed about itself so far. Forgotten on disconnect.
struct Facts: Sendable {
    /// Answered with a refusal that only a server that checks the condition gives
    var kept: Set<Condition> = []
    /// Ignored, or refused as unknown
    var refused: Set<Condition> = []
    var ignoresRanges = false
    /// It does not know how to delete many objects in one request
    var refusesBatches = false
    /// Where a bucket turned out to be. "" for the requests that name none.
    var regions: [String: String] = [:]
    /// The server's clock minus ours
    var clock: TimeInterval = 0

    var checksConditions: Bool {
        refused.isEmpty && kept.isSuperset(of: [.init(act: .put, header: .match), .init(act: .put, header: .noneMatch)])
    }
}

/// Sizes, so that tests need no files of many gigabytes
struct Sizes: Sendable {
    /// Up to this size a file goes out in one request
    var part = 8 << 20
    /// A part is held in memory until the server has it
    var largestPart = 128 << 20
    var parts = 10_000
    /// Parts on their way at once hold no more than this together
    var inFlight = 32 << 20
    /// Amazon copies no more than 5 GB in one request
    var largestCopy: Int64 = 5 << 30
    var copyPart: Int64 = 512 << 20
    /// A file up to this size may be sent twice, to learn whether the server checks conditions
    var trial = 256 << 10
    /// Of a listing
    var page = 1000
    var pages = 2000

    var largestFile: Int64 { Int64(largestPart) * Int64(parts) }

    /// For a file of this size. Without one the parts grow on the way, so that a large file still fits.
    func part(for size: Int64) -> Int {
        let megabyte = Int64(1 << 20), needed = (size + Int64(parts) - 1) / Int64(parts)
        return needed <= part ? part : Int((needed + megabyte - 1) / megabyte * megabyte)
    }

    func part(number: Int) -> Int { number <= 2000 ? part : number <= 5000 ? min(part * 4, largestPart) : min(part * 16, largestPart) }
}

struct Answer: Sendable {
    let status: Int
    let head: HTTPURLResponse
    var body = Data()
    /// What an error says: "NoSuchKey". A plain word, or nil.
    var code: String?

    func header(_ name: String) -> String? { head.value(forHTTPHeaderField: name) }
    var isSuccess: Bool { (200..<300).contains(status) }

    /// Only the code of an error is used. Its other texts can hold the key ID and what was signed.
    mutating func readError() -> XMLNode? {
        guard let node = try? XMLNode.read(body), node.name == "Error" else { return nil }
        code = node["Code"].flatMap { $0.utf8.count <= 64 && $0.wholeMatch(of: /[A-Za-z0-9._]+/) != nil ? $0 : nil }
        return node
    }
}

final class Client: Sendable {
    let endpoint: Endpoint
    let patience: S3Patience
    let sizes: Sizes
    private let signIn: SignIn
    private let gate = Gate(Client.places)
    private let trust: any ServerTrust
    private let state = Locked(State())

    /// Requests at once. An open file does not count: two transfers that each hold a reader and wait for a writer would stop for ever.
    static let places = 8

    private struct State: Sendable {
        var wire: Wire?
        /// For open files, one each. A few are kept, so that the next file finds a connection.
        var lanes: [ObjectIdentifier: Wire] = [:]
        var idleLanes: [Wire] = []
        var facts = Facts()
    }

    init(_ profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust, patience: S3Patience, sizes: Sizes = Sizes()) throws {
        endpoint = try Endpoint(profile)
        self.patience = patience
        self.sizes = sizes
        self.trust = trust
        signIn = try SignIn(profile, credentials: credentials)
    }

    var facts: Facts { state.withLock { $0.facts } }
    func note(_ change: (inout Facts) -> Void) { state.withLock { change(&$0.facts) } }

    func disconnect() async {
        let wires = state.withLock {
            let wires = [$0.wire].compactMap(\.self) + $0.lanes.values
            $0.wire = nil
            $0.lanes = [:]
            $0.idleLanes = []
            $0.facts = Facts()
            return wires
        }
        for wire in wires { wire.close() }
        await signIn.forget()
    }

    private func takeLane() -> Wire {
        state.withLock {
            if let lane = $0.idleLanes.popLast() { return lane }
            let lane = Wire(endpoint: endpoint, trust: trust)
            $0.lanes[ObjectIdentifier(lane)] = lane
            return lane
        }
    }

    private func giveBack(_ lane: Wire) {
        let isKept = state.withLock {
            // Closed by `disconnect` in the meantime
            guard $0.lanes[ObjectIdentifier(lane)] != nil else { return false }
            if $0.idleLanes.count < 4 {
                $0.idleLanes.append(lane)
                return true
            }
            $0.lanes[ObjectIdentifier(lane)] = nil
            return false
        }
        if !isKept { lane.close() }
    }

    private var wire: Wire {
        state.withLock {
            if let wire = $0.wire { return wire }
            let wire = Wire(endpoint: endpoint, trust: trust)
            $0.wire = wire
            return wire
        }
    }

    // MARK: Locations

    func place(_ location: FileLocation) throws -> Place {
        guard let remote = location.remote, remote.connection == endpoint.connection,
              remote.components.allSatisfy({ $0.id == nil || $0.id == Place.folderID }) else {
            throw FileSystemError(.invalidRequest, at: location)
        }
        var names = remote.components.map(\.name)[...]
        let bucket = endpoint.bucket ?? names.popFirst()?.value
        return Place(location: remote, bucket: bucket, names: Array(names), isKnownFolder: remote.components.last?.id != nil)
    }

    /// For something new: inside a bucket, and within the length of a key
    func newPlace(_ location: FileLocation, asFolder: Bool = false) throws -> Place {
        let named = try place(location)
        // Whatever the id says: a file with the name is in the way too
        let place = Place(location: named.location, bucket: named.bucket, names: named.names, isKnownFolder: false)
        guard (asFolder ? place.prefix : place.key).utf8.count <= Place.longestKey else { throw FileSystemError(.invalidName, at: location) }
        return place
    }

    // MARK: Requests

    enum Body: Sendable {
        /// Only the head counts, or the error
        case none
        case collect
        case stream
    }

    /// Sends a request and gives the answer, whatever its status. A request that was refused because of the region, the clock or
    /// the keys was not carried out, so it goes out again once that is put right. Nothing else is repeated here.
    func send(_ method: String, bucket: String?, key: String = "", query: [(String, String)] = [], headers: [String: String] = [:], body: Data = Data(),
              keeping rule: Body = .none, within limit: Duration? = nil, isChange: Bool = false, at location: FileLocation,
              opened: ((Exchange) -> Void)? = nil) async throws -> Answer {
        let area = bucket ?? ""
        var tried: Set<String> = [], refusals = 0, hasSetClock = false, hasAsked = false
        let bodyHash = Signer.hash(body), text = Signer.query(query)
        while true {
            try Task.checkCancellation()
            let login = try await signIn.current(at: location)
            let facts = facts, region = facts.regions[area] ?? endpoint.region
            tried.insert(region)

            let (origin, host, path) = endpoint.address(bucket: bucket, key: key, region: region)
            guard let url = URL(string: origin + path + (text.isEmpty ? "" : "?\(text)")) else { throw FileSystemError(.invalidName, at: location) }
            var headers = headers
            if let login {
                headers = Signer(keyID: login.id, secret: login.secret, token: login.token, region: region)
                    .sign(method, host: host, path: path, query: text, headers: headers, bodyHash: bodyHash, at: Date().addingTimeInterval(facts.clock))
            }
            var request = URLRequest(url: url)
            request.httpMethod = method
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            if !body.isEmpty || method == "PUT" || method == "POST" { request.httpBody = body }

            var answer = try await exchange(request, keeping: rule, within: limit ?? patience.silence, isChange: isChange, at: location, opened: opened)
            guard !answer.isSuccess else { return answer }
            let error = answer.readError()

            if [301, 307, 400, 403].contains(answer.status), let wanted = answer.header("x-amz-bucket-region") ?? error?["Region"],
               Endpoint.isRegion(wanted), tried.count < 4, tried.insert(wanted).inserted {
                note { $0.regions[area] = wanted }
                continue
            }
            switch answer.code {
            case "RequestTimeTooSkewed":
                if !hasSetClock, let now = answer.header("Date").flatMap(Self.httpDate)?.timeIntervalSinceNow, abs(now) < 24 * 3600 {
                    hasSetClock = true
                    note { $0.clock = now }
                    continue
                }
            case "InvalidAccessKeyId", "SignatureDoesNotMatch", "InvalidToken", "ExpiredToken":
                guard let login else { break }
                refusals += 1
                guard refusals <= 3 else { throw FileSystemError(.authenticationFailed, at: location) }
                try await signIn.renew(after: login, token: answer.code == "InvalidToken" || answer.code == "ExpiredToken", at: location)
                continue
            default: break
            }
            // An answer to HEAD has no body to say what is wrong. The same mistake shows in a request that does.
            if method == "HEAD", !hasAsked, [301, 307, 400, 401, 403].contains(answer.status) {
                hasAsked = true
                let logins: Int = if let login { login.login } else { await signIn.logins }
                do {
                    _ = try await send("GET", bucket: bucket, query: bucket == nil ? [] : [("list-type", "2"), ("max-keys", "1")], at: location)
                } catch let error as FileSystemError where ![.authenticationFailed, .authenticationRequired].contains(error.code) {}
                let now = self.facts, isRenewed = await signIn.logins != logins
                if isRenewed || now.regions[area] ?? endpoint.region != region || now.clock != facts.clock { continue }
            }
            return answer
        }
    }

    private func exchange(_ request: URLRequest, keeping rule: Body, within limit: Duration, isChange: Bool, at location: FileLocation,
                          opened: ((Exchange) -> Void)?) async throws -> Answer {
        try await gate.enter()
        defer { gate.leave() }
        let wire = rule == .stream ? takeLane() : self.wire
        var isStreaming = false
        defer { if rule == .stream, !isStreaming { giveBack(wire) } }
        let exchange = wire.send(request, keeping: rule == .stream ? .stream : .collect(XMLLimits().bytes))
        do {
            let head = try await exchange.answerHead(within: limit)
            var answer = Answer(status: head.statusCode, head: head)
            switch rule {
            case .stream where answer.isSuccess:
                isStreaming = true
                exchange.afterwards { [weak self] in self?.giveBack(wire) }
                opened?(exchange)
            case .collect where answer.isSuccess:
                answer.body = try await exchange.answerBody(within: limit, atMost: patience.work)
            case .none where answer.isSuccess:
                exchange.abandon()
            default:
                // The status counts, even when the explanation does not arrive
                do {
                    while request.httpMethod != "HEAD", answer.body.count < 1 << 16, let part = try await exchange.next(upTo: 1 << 16, within: limit) { answer.body += part }
                } catch is WireFailure {}
                exchange.abandon()
            }
            return answer
        } catch let failure as WireFailure {
            throw failure.error(at: location, isChange: isChange)
        }
    }

    // MARK: Looking

    /// nil when there is no object with this key
    func lookForFile(_ place: Place) async throws -> FileEntry? {
        guard !place.isTop, !place.isKnownFolder else { return nil }
        return try await head(place)?.entry
    }

    func head(_ place: Place) async throws -> (entry: FileEntry, answer: Answer)? {
        guard place.key.utf8.count <= Place.longestKey else { return nil }
        let answer = try await send("HEAD", bucket: place.bucket, key: place.key, at: place.file)
        if answer.status == 404 { return nil }
        guard answer.isSuccess else { throw error(answer, at: place.file) }
        return (entry(answer, at: place, size: answer.header("Content-Length").flatMap(Self.count)), answer)
    }

    func folderExists(_ place: Place) async throws -> Bool {
        if place.bucket == nil {
            _ = try await buckets(place)
            return true
        }
        let page = try await keys(bucket: place.bucket, prefix: place.prefix, isDeep: true, after: nil, atMost: 1, at: place.folder)
        return place.names.isEmpty || !page.isEmpty
    }

    /// The file, or else the folder. A location that was handed out for a folder never turns into the file of the same name.
    func lookFor(_ place: Place) async throws -> FileEntry? {
        if let file = try await lookForFile(place) { return file }
        return try await folderExists(place) ? folderEntry(place.folder, isHidden: place.isHidden) : nil
    }

    func stat(_ place: Place) async throws -> FileEntry {
        guard let entry = try await lookFor(place) else { throw FileSystemError(.notFound, at: .remote(place.location)) }
        return entry
    }

    // MARK: Entries

    func folderEntry(_ location: FileLocation, isHidden: Bool, created: Date? = nil) -> FileEntry {
        FileEntry(location: location, kind: .folder, created: created, isHidden: isHidden)
    }

    /// From the head of an answer about the object itself
    func entry(_ answer: Answer, at place: Place, size: Int64?) -> FileEntry {
        let modified = answer.header("Last-Modified").flatMap(Self.httpDate)
        return FileEntry(location: place.file, kind: .file, size: size, modified: modified, isHidden: place.isHidden,
                         version: Self.version(tag: answer.header("ETag"), size: size, modified: modified))
    }

    /// The ETag in quotes, as a condition needs it, or else size and date. Some servers leave the quotes out in one place and not in another.
    static func version(tag: String?, size: Int64?, modified: Date?) -> ContentVersion? {
        if let tag {
            let isWeak = tag.hasPrefix("W/")
            var token = isWeak ? String(tag.dropFirst(2)) : tag
            if !token.hasPrefix("\"") { token = "\"\(token)\"" }
            if isTag(token) { return ContentVersion(token: token, strength: isWeak ? .weak : .strong) }
        }
        guard let size, let modified else { return nil }
        return ContentVersion(token: "\(size)@\(Int64(modified.timeIntervalSince1970))", strength: .weak)
    }

    /// In quotes, not empty, and nothing in it that could end the header or the quotes
    static func isTag(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return (3...1024).contains(bytes.count) && bytes.first == UInt8(ascii: "\"") && bytes.last == UInt8(ascii: "\"")
            && bytes.dropFirst().dropLast().allSatisfy { $0 > 32 && $0 < 127 && $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\\") }
    }

    static func count(_ text: String) -> Int64? { Int64(text).flatMap { $0 >= 0 ? $0 : nil } }

    private static let httpFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    static func httpDate(_ text: String) -> Date? { httpFormat.date(from: text) }

    // MARK: Errors

    /// `effect` is unknown only when the server may have done some of the work
    func error(_ answer: Answer, at location: FileLocation, isChange: Bool = false) -> FileSystemError {
        // Only a plain number of seconds. A date depends on two clocks.
        let wait = answer.header("Retry-After").flatMap { Int($0) }.map { Duration.seconds(min(max(0, $0), 3600)) }
        return Self.error(status: answer.status, code: answer.code, at: location, isChange: isChange, retryAfter: wait)
    }

    static func error(status: Int, code name: String?, at location: FileLocation, isChange: Bool = false, retryAfter: Duration? = nil) -> FileSystemError {
        let code: FileSystemError.Code
        var effect = FileSystemError.Effect.none
        var detail = ["HTTP \(status)", name].compactMap(\.self).joined(separator: " ")
        switch (name, status) {
        case ("NoSuchKey", _), ("NoSuchBucket", _): code = .notFound
        case ("RequestTimeTooSkewed", _): (code, detail) = (.authenticationFailed, Message.clock)
        case ("InvalidAccessKeyId", _), ("SignatureDoesNotMatch", _), ("InvalidToken", _), ("ExpiredToken", _): code = .authenticationFailed
        case ("InvalidObjectState", _): (code, detail) = (.permissionDenied, Message.archived)
        case ("AccessDenied", _): code = .permissionDenied
        case ("EntityTooLarge", _): code = .fileTooLarge
        case ("KeyTooLongError", _), ("KeyTooLong", _): code = .invalidName
        case ("QuotaExceeded", _), ("InsufficientStorage", _), ("XMinioStorageFull", _), ("XMinioAdminBucketQuotaExceeded", _): code = .quotaExceeded
        case ("SlowDown", _), ("Throttling", _), ("TooManyRequests", _), (_, 429): code = .throttled
        case ("NotImplemented", _), (_, 405), (_, 501): code = .unsupported
        case (_, 300..<400): (code, detail) = (.serverFailure, Message.elsewhere)
        case (_, 401): code = .authenticationRequired
        case (_, 402), (_, 403), (_, 423): code = .permissionDenied
        case (_, 404), (_, 410): code = .notFound
        case (_, 408): code = .timedOut
        case (_, 409), (_, 412): code = .changed
        case (_, 413): code = .fileTooLarge
        case (_, 414): code = .invalidName
        // "Come back later" when it says when, and otherwise a server that is down for now. It did nothing in either case.
        case (_, 503): code = retryAfter == nil ? .serverFailure : .throttled
        case (_, 507): code = .quotaExceeded
        default:
            code = .serverFailure
            if isChange, status < 400 || status >= 500 { effect = .unknown }
        }
        return FileSystemError(code, at: location, effect: effect, retryAfter: retryAfter, detail: detail)
    }

}

/// A value behind a lock
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T { try lock.withLock { try body(&value) } }
}
