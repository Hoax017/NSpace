import CryptoKit
import Foundation
import NSpaceContracts
import NSpaceTestSupport
import NSpaceWeb
@testable import S3

// A small S3 server in memory, on the loopback address. It is NOT a real S3: it does what Amazon's documentation says, as far as
// these tests need it. It checks each signature with code of its own, from the bytes that came over the connection.

/// One request as it came
struct Request: Sendable {
    let method: String, target: String, headers: [String: String], body: Data
    var path: String { String(target.prefix { $0 != "?" }) }
    var queryText: String { String(target.drop { $0 != "?" }.dropFirst()) }
    var query: [String: String] {
        Dictionary(queryText.split(separator: "&").map { item in
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { String($0).removingPercentEncoding ?? "?" }
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }) { $1 }
    }

    init?(_ data: Data) {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3 else { return nil }
        method = String(first[0])
        target = String(first[1])
        headers = Dictionary(lines.dropFirst().compactMap { line in
            line.firstIndex(of: ":").map { (line[..<$0].lowercased(), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
        }) { $1 }
        body = Data(data[end.upperBound...])
    }

    static let framing = ScriptedServer.Framing.whole { data in
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let request = Request(Data(data[..<end.upperBound])) else { return data.count }
        let whole = data.distance(from: data.startIndex, to: end.upperBound) + (Int(request.headers["content-length"] ?? "0") ?? 0)
        return data.count >= whole ? whole : nil
    }
}

func respond(_ status: Int, _ headers: [String: String] = [:], _ body: Data) -> Data {
    var headers = headers
    // Without a type, URLSession waits for the first 512 bytes to guess one
    if headers["Content-Type"] == nil { headers["Content-Type"] = "application/octet-stream" }
    if headers["Content-Length"] == nil, status != 204 { headers["Content-Length"] = String(body.count) }
    return Data("HTTP/1.1 \(status) Test\r\n\(headers.map { "\($0): \($1)\r\n" }.joined())\r\n".utf8) + body
}

func respond(_ status: Int, _ headers: [String: String] = [:], _ body: String = "") -> Data { respond(status, headers, Data(body.utf8)) }

func refuse(_ status: Int, _ code: String, _ more: String = "", _ headers: [String: String] = [:]) -> Data {
    respond(status, headers, "<?xml version=\"1.0\"?><Error><Code>\(code)</Code><Message>text</Message>\(more)</Error>")
}

/// A listing. Keys and prefixes are written as they are.
func listing(_ keys: [String], prefixes: [String] = [], more: String = "") -> Data {
    respond(200, [:], "<?xml version=\"1.0\"?><ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><IsTruncated>\(more.isEmpty ? "false" : "true")</IsTruncated>\(more)"
        + keys.map { "<Contents><Key>\($0)</Key><LastModified>2026-01-02T03:04:05.000Z</LastModified><ETag>&quot;1&quot;</ETag><Size>1</Size></Contents>" }.joined()
        + prefixes.map { "<CommonPrefixes><Prefix>\($0)</Prefix></CommonPrefixes>" }.joined() + "</ListBucketResult>")
}

/// A server that answers each request on its own, on as many connections as the client likes
final class FakeServer: Sendable {
    private let server: ScriptedServer
    private let log: Locked<[Request]>
    var port: Int { Int(server.port) }
    var requests: [Request] { log.withLock { $0 } }
    var connectionCount: Int { server.connectionCount }

    init(_ answer: @escaping @Sendable (Request) -> Data) throws {
        let log = Locked<[Request]>([])
        self.log = log
        server = try ScriptedServer { _ in
            [.forever([.receive(Request.framing), .reply { data in
                guard let request = Request(data) else { return respond(400) }
                log.withLock { $0.append(request) }
                return answer(request)
            }])]
        }
    }

    func requests(_ method: String) -> [Request] { requests.filter { $0.method == method } }
    func stop() { server.stop() }
}

final class TinyS3: Sendable {
    enum Conditions: Sendable { case checked, ignored, refused }

    struct Object: Sendable {
        var data: Data
        var headers: [String: String] = [:]
        var tag: String
        var date = Date()
    }

    struct Upload: Sendable {
        let key: String, headers: [String: String]
        var parts: [Int: (data: Data, tag: String)] = [:]
    }

    struct State: Sendable {
        var buckets: [String: [String: Object]] = [:]
        var uploads: [String: Upload] = [:]
        var count = 0
        var region = "test-region-1"
        var keyID = "AKIDTEST"
        var secret = "secret/key+with signs"
        var token: String?
        var clock: TimeInterval = 0
        var conditions = Conditions.checked
        /// Whether two conditions at once are something it knows
        var takesTwoConditions = true
        var knowsBatches = true
        var page = 1000
        /// Answers instead of the usual ones, for a request that a test picks
        var bend: (@Sendable (Request, inout State) -> Data?)?
        var problems: [String] = []
    }

    let state: Locked<State>
    let server: FakeServer
    var port: Int { server.port }

    init(_ change: (inout State) -> Void = { _ in }) throws {
        var first = State()
        first.buckets["bucket"] = [:]
        change(&first)
        let state = Locked(first)
        self.state = state
        server = try FakeServer { request in state.withLock { Self.answer(request, &$0) } }
    }

    func stop() { server.stop() }
    var connectionCount: Int { server.connectionCount }
    func keys(_ bucket: String = "bucket") -> [String] { state.withLock { ($0.buckets[bucket] ?? [:]).keys.sorted() } }
    func data(_ key: String, _ bucket: String = "bucket") -> Data? { state.withLock { $0.buckets[bucket]?[key]?.data } }
    var uploads: Int { state.withLock { $0.uploads.count } }
    var problems: [String] { state.withLock { $0.problems } }
    func set(_ key: String, _ text: String = "x", headers: [String: String] = [:], _ bucket: String = "bucket") {
        state.withLock { $0.buckets[bucket, default: [:]][key] = Object(data: Data(text.utf8), headers: headers, tag: Self.tag(Data(text.utf8))) }
    }

    static func tag(_ data: Data) -> String { "\"" + Signer.hex(Insecure.MD5.hash(data: data)) + "\"" }

    // MARK: Signature, written apart from the one in the pod

    private static func checkSignature(_ request: Request, _ state: State) -> Data? {
        guard let text = request.headers["authorization"] else { return refuse(403, "AccessDenied") }
        guard let match = text.wholeMatch(of: /AWS4-HMAC-SHA256 Credential=(.+)\/(\d{8})\/([^\/]+)\/s3\/aws4_request, ?SignedHeaders=([^,]+), ?Signature=([0-9a-f]{64})/) else {
            return refuse(400, "AuthorizationHeaderMalformed")
        }
        guard match.3 == state.region else { return refuse(400, "AuthorizationHeaderMalformed", "<Region>\(state.region)</Region>") }
        guard match.1 == state.keyID else { return refuse(403, "InvalidAccessKeyId") }
        guard request.headers["x-amz-security-token"] == state.token else { return refuse(400, "InvalidToken") }
        let stamp = request.headers["x-amz-date"] ?? ""
        let now = Date().addingTimeInterval(state.clock)
        let format = Date.ISO8601FormatStyle(dateSeparator: .omitted, dateTimeSeparator: .standard, timeSeparator: .omitted)
        guard let date = try? Date(stamp, strategy: format), abs(date.timeIntervalSince(now)) < 900 else {
            return refuse(403, "RequestTimeTooSkewed", "", ["Date": now.formatted(httpDate)])
        }
        let hash = SHA256.hash(data: request.body).map { String(format: "%02x", $0) }.joined()
        guard request.headers["x-amz-content-sha256"] == hash else { return refuse(400, "XAmzContentSHA256Mismatch") }
        let names = match.4.split(separator: ";").map(String.init)
        guard names.contains("host"), request.headers.keys.filter({ $0.hasPrefix("x-amz-") || $0.hasPrefix("if-") }).allSatisfy(names.contains) else {
            return refuse(403, "AccessDenied")
        }
        let query = request.queryText.split(separator: "&").sorted().joined(separator: "&")
        let canonical = "\(request.method)\n\(request.path)\n\(query)\n" + names.map { "\($0):\(request.headers[$0] ?? "")\n" }.joined() + "\n\(match.4)\n\(hash)"
        let digest = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        var key = SymmetricKey(data: Data("AWS4\(state.secret)".utf8))
        for part in [String(match.2), String(match.3), "s3", "aws4_request"] { key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: key)) }
        let toSign = "AWS4-HMAC-SHA256\n\(stamp)\n\(match.2)/\(match.3)/s3/aws4_request\n\(digest)"
        let signature = HMAC<SHA256>.authenticationCode(for: Data(toSign.utf8), using: key).map { String(format: "%02x", $0) }.joined()
        return signature == match.5 ? nil : refuse(403, "SignatureDoesNotMatch")
    }

    static let httpDate = Date.VerbatimFormatStyle(
        format: "\(weekday: .abbreviated), \(day: .twoDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) GMT",
        locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt, calendar: Calendar(identifier: .gregorian))

    // MARK: Requests

    /// As Amazon writes keys in a listing: a space is a plus sign
    private static func written(_ key: String) -> String { Signer.encoded(key, asPath: true).replacingOccurrences(of: "%20", with: "+") }

    private static func answer(_ request: Request, _ state: inout State) -> Data {
        if let bent = state.bend?(request, &state) { return request.method == "HEAD" ? headOnly(bent) : bent }
        let answer = checkSignature(request, state) ?? serve(request, &state)
        return request.method == "HEAD" ? headOnly(answer) : answer
    }

    static func headOnly(_ answer: Data) -> Data { answer.range(of: Data("\r\n\r\n".utf8)).map { answer[..<$0.upperBound] } ?? answer }

    private static func serve(_ request: Request, _ state: inout State) -> Data {
        // bucket.s3.localhost, or a path that begins with the bucket
        var path = request.path.dropFirst()
        let host = request.headers["host"] ?? ""
        let bucket: String
        if let end = host.range(of: ".s3.localhost") {
            bucket = String(host[..<end.lowerBound])
        } else {
            bucket = String(path.prefix { $0 != "/" }).removingPercentEncoding ?? "?"
            path = path.dropFirst(path.prefix { $0 != "/" }.count + 1)
        }
        if bucket.isEmpty {
            return respond(200, [:], "<ListAllMyBucketsResult><Owner><ID>1</ID></Owner><Buckets>"
                + state.buckets.keys.sorted().map { "<Bucket><Name>\($0)</Name><CreationDate>2020-01-01T00:00:00.000Z</CreationDate></Bucket>" }.joined()
                + "</Buckets></ListAllMyBucketsResult>")
        }
        guard state.buckets[bucket] != nil else { return refuse(404, "NoSuchBucket") }
        guard let key = String(path).removingPercentEncoding else { return refuse(400, "InvalidURI") }
        guard key.utf8.count <= 1024 else { return refuse(400, "KeyTooLongError") }
        let query = request.query
        if key.isEmpty {
            switch (request.method, query["delete"]) {
            case ("GET", _): return list(bucket, query, state)
            case ("POST", _?): return deleteMany(bucket, request, &state)
            default: return refuse(405, "MethodNotAllowed")
            }
        }
        switch request.method {
        case "HEAD", "GET":
            guard let object = state.buckets[bucket]?[key] else { return refuse(404, "NoSuchKey") }
            return read(object, request, query)
        case "PUT":
            if let id = query["uploadId"], let number = query["partNumber"].flatMap({ Int($0) }) {
                guard state.uploads[id]?.key == "\(bucket)/\(key)" else { return refuse(404, "NoSuchUpload") }
                var data = request.body
                let isCopy = request.headers["x-amz-copy-source"] != nil
                if isCopy {
                    switch source(request, state) {
                    case .failure(let refusal): return refusal.answer
                    case .success(let object):
                        let range = (request.headers["x-amz-copy-source-range"] ?? "").dropFirst(6).split(separator: "-").compactMap { Int($0) }
                        data = object.data[range[0]...range[1]]
                    }
                }
                let tag = tag(data)
                state.uploads[id]?.parts[number] = (Data(data), tag)
                return isCopy ? respond(200, [:], "<CopyPartResult><ETag>\(tag)</ETag></CopyPartResult>") : respond(200, ["ETag": tag])
            }
            if let refusal = check(request, bucket, key, &state) { return refusal }
            if request.headers["x-amz-copy-source"] != nil {
                switch source(request, state) {
                case .failure(let refusal): return refusal.answer
                case .success(var object):
                    object.date = Date()
                    state.buckets[bucket]?[key] = object
                    return respond(200, [:], "<?xml version=\"1.0\"?>\n<CopyObjectResult><ETag>\(object.tag)</ETag></CopyObjectResult>")
                }
            }
            state.buckets[bucket]?[key] = Object(data: request.body, headers: kept(request.headers), tag: tag(request.body))
            return respond(200, ["ETag": tag(request.body)])
        case "POST" where query["uploads"] != nil:
            state.count += 1
            // Characters that need care in a query
            let id = "up/load+\(state.count)=="
            state.uploads[id] = Upload(key: "\(bucket)/\(key)", headers: kept(request.headers))
            return respond(200, [:], "<InitiateMultipartUploadResult><Bucket>\(bucket)</Bucket><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>")
        case "POST":
            guard let id = query["uploadId"], let upload = state.uploads[id], upload.key == "\(bucket)/\(key)" else { return refuse(404, "NoSuchUpload") }
            if let refusal = check(request, bucket, key, &state) { return refusal }
            guard let root = try? XMLNode.read(request.body) else { return refuse(400, "MalformedXML") }
            var data = Data(), last = 0
            for part in root.all("Part") {
                guard let number = part["PartNumber"].flatMap({ Int($0) }), number > last, let sent = upload.parts[number], sent.tag == part["ETag"] else {
                    return refuse(400, "InvalidPart")
                }
                data += sent.data
                last = number
            }
            let tag = "\"" + tag(data).dropFirst().dropLast() + "-\(upload.parts.count)\""
            state.buckets[bucket]?[key] = Object(data: data, headers: upload.headers, tag: tag)
            state.uploads[id] = nil
            // The spaces that keep a connection alive
            return respond(200, [:], "   \n  <?xml version=\"1.0\"?><CompleteMultipartUploadResult><ETag>\(tag)</ETag></CompleteMultipartUploadResult>")
        case "DELETE":
            if let id = query["uploadId"] { return state.uploads.removeValue(forKey: id) == nil ? refuse(404, "NoSuchUpload") : respond(204) }
            if let refusal = check(request, bucket, key, &state) { return refusal }
            state.buckets[bucket]?[key] = nil
            return respond(204)
        default: return refuse(405, "MethodNotAllowed")
        }
    }

    private static func kept(_ headers: [String: String]) -> [String: String] {
        headers.filter { ["content-type", "content-encoding", "cache-control"].contains($0.key) || $0.key.hasPrefix("x-amz-meta-") }
    }

    private struct Refusal: Error { let answer: Data }

    private static func source(_ request: Request, _ state: State) -> Result<Object, Refusal> {
        let parts = (request.headers["x-amz-copy-source"] ?? "").split(separator: "/", maxSplits: 1).map { String($0).removingPercentEncoding ?? "?" }
        guard parts.count == 2, let object = state.buckets[parts[0]]?[parts[1]] else { return .failure(Refusal(answer: refuse(404, "NoSuchKey"))) }
        if let wanted = request.headers["x-amz-copy-source-if-match"], wanted != object.tag { return .failure(Refusal(answer: refuse(412, "PreconditionFailed"))) }
        return .success(object)
    }

    /// Conditions on what is under the key, If-Match first, as in RFC 9110
    private static func check(_ request: Request, _ bucket: String, _ key: String, _ state: inout State) -> Data? {
        let match = request.headers["if-match"], none = request.headers["if-none-match"], existing = state.buckets[bucket]?[key]
        guard match != nil || none != nil, state.conditions != .ignored else { return nil }
        guard state.conditions == .checked, state.takesTwoConditions || match == nil || none == nil else { return refuse(501, "NotImplemented") }
        if let match {
            guard let existing else { return refuse(404, "NoSuchKey") }
            if existing.tag != match { return refuse(412, "PreconditionFailed") }
        }
        return none != nil && existing != nil ? refuse(412, "PreconditionFailed") : nil
    }

    private static func read(_ object: Object, _ request: Request, _ query: [String: String]) -> Data {
        var headers = object.headers
        headers["ETag"] = object.tag
        headers["Last-Modified"] = object.date.formatted(httpDate)
        if let coding = query["response-content-encoding"] {
            headers["content-encoding"] = nil
            headers["Content-Encoding"] = coding
        }
        if let match = request.headers["if-match"], match != object.tag { return refuse(412, "PreconditionFailed") }
        guard let range = request.headers["range"]?.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false), request.method == "GET" else {
            return respond(200, headers, object.data)
        }
        let start = Int(range[0]) ?? 0, end = min(Int(range[1]) ?? .max, object.data.count - 1)
        guard start < object.data.count, start <= end else { return refuse(416, "InvalidRange") }
        headers["Content-Range"] = "bytes \(start)-\(end)/\(object.data.count)"
        return respond(206, headers, Data(object.data[start...end]))
    }

    private static func list(_ bucket: String, _ query: [String: String], _ state: State) -> Data {
        guard query["list-type"] == "2" else { return refuse(400, "InvalidRequest") }
        let prefix = query["prefix"] ?? "", limit = min(Int(query["max-keys"] ?? "") ?? 1000, state.page)
        var after = ""
        if let token = query["continuation-token"] {
            guard let data = Data(base64Encoded: token), let text = String(data: data, encoding: .utf8) else { return refuse(400, "InvalidArgument") }
            after = text
        }
        var keys: [String] = [], prefixes: [String] = [], last = "", isWhole = true
        for key in state.buckets[bucket]!.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) where key.utf8.starts(with: prefix.utf8) {
            var group: String?
            if query["delimiter"] == "/" {
                let rest = Array(key.utf8.dropFirst(prefix.utf8.count))
                if let slash = rest.firstIndex(of: UInt8(ascii: "/")) { group = prefix + String(decoding: rest[...slash], as: UTF8.self) }
            }
            let mark = group ?? key
            guard after.isEmpty || after.utf8.lexicographicallyPrecedes(mark.utf8), prefixes.last != mark else { continue }
            guard keys.count + prefixes.count < limit else { isWhole = false; break }
            if group != nil { prefixes.append(mark) } else { keys.append(mark) }
            last = mark
        }
        var text = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Name>\(bucket)</Name><EncodingType>url</EncodingType>"
        text += "<IsTruncated>\(!isWhole)</IsTruncated>"
        if !isWhole { text += "<NextContinuationToken>\(Data(last.utf8).base64EncodedString())</NextContinuationToken>" }
        for key in keys {
            let object = state.buckets[bucket]![key]!
            let date = object.date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)), tag = object.tag.replacingOccurrences(of: "\"", with: "&quot;")
            text += "<Contents><Key>\(written(key))</Key><LastModified>\(date)</LastModified><ETag>\(tag)</ETag><Size>\(object.data.count)</Size></Contents>"
        }
        for prefix in prefixes { text += "<CommonPrefixes><Prefix>\(written(prefix))</Prefix></CommonPrefixes>" }
        return respond(200, ["Content-Type": "application/xml"], text + "</ListBucketResult>")
    }

    private static func deleteMany(_ bucket: String, _ request: Request, _ state: inout State) -> Data {
        guard state.knowsBatches else { return refuse(501, "NotImplemented") }
        guard request.headers["content-md5"] == Data(Insecure.MD5.hash(data: request.body)).base64EncodedString() else { return refuse(400, "InvalidDigest") }
        guard let root = try? XMLNode.read(request.body), root.all("Object").count <= 1000 else { return refuse(400, "MalformedXML") }
        for item in root.all("Object") { state.buckets[bucket]?[item["Key"] ?? ""] = nil }
        return respond(200, [:], "<DeleteResult/>")
    }
}

// MARK: - For the tests

/// Answers from memory, and remembers the questions
actor TestCredentials: CredentialSource {
    private var answers: [String?]
    private let token: String?
    private(set) var questions: [String] = []

    /// One answer for each question, and the last one for all that follow. nil = the user declines.
    init(_ answers: String?..., token: String? = nil) { (self.answers, self.token) = (answers, token) }

    func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret? {
        questions.append(kind.rawValue + (rejected ? " again" : ""))
        if kind == .accessToken { return token.map { Secret($0) } }
        let answer = answers.count > 1 ? answers.removeFirst() : answers.first ?? nil
        return answer.map { Secret($0) }
    }

    func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {}
}

struct TestTrust: ServerTrust {
    func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool { false }
}

func profile(port: Int, host: String = "127.0.0.1", user: String? = "AKIDTEST", bucket: String = "bucket", region: String = "test-region-1") -> ConnectionProfile {
    ConnectionProfile(name: "test", kind: "s3", host: host, port: port, user: user, options: ["tls": "false", "bucket": bucket, "region": region])
}

let testSecret = "secret/key+with signs"

func connect(_ profile: ConnectionProfile, _ credentials: any CredentialSource = TestCredentials(testSecret), patience: S3Patience = S3Patience(retryDelay: .milliseconds(1)),
             change: (inout Sizes) -> Void = { _ in }) throws -> (S3, FileLocation) {
    var sizes = Sizes()
    change(&sizes)
    return (S3(try Client(profile, credentials: credentials, trust: TestTrust(), patience: patience, sizes: sizes)), profile.root)
}

extension ConnectionProfile {
    var root: FileLocation { .remote(RemoteLocation(connection: id)) }
}

extension FileLocation {
    func child(_ names: String...) -> FileLocation { names.reduce(self) { .remote($0.remote!.appending(RemoteName($1)!)) } }
}

/// The code of the error the body throws, with its effect
func failure(_ body: () async throws -> Void) async -> FileSystemError? {
    do {
        try await body()
        return nil
    } catch {
        return error as? FileSystemError
    }
}

func readAll(_ reader: any FileReader, by count: Int = 1 << 16) async throws -> Data {
    var data = Data()
    while let part = try await reader.read(upTo: count) { data += part }
    await reader.close()
    return data
}

@discardableResult
func save(_ provider: S3, _ file: FileLocation, _ data: Data, _ options: WriteOptions = WriteOptions()) async throws -> FileEntry {
    let writer = try await provider.write(file, options: options)
    do {
        try await writer.write(data)
        return try await writer.commit()
    } catch {
        try await writer.abort()
        throw error
    }
}
