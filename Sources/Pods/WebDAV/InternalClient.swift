import Foundation
import NSpaceContracts

// Private concern: one WebDAV request at a time, signed in, and its answer turned into an entry or an error.

/// What the server showed about itself so far. Forgotten on disconnect.
struct Facts: Sendable {
    /// From OPTIONS. nil = not asked yet.
    var classes: Set<String>?
    var methods: Set<String> = []
    /// It answered a request for a part with the whole file
    var ignoresRanges = false
    /// It refused a condition on an ETag it had just given
    var misreadsConditions = false
    /// An upload went through, so one can begin without asking first
    var hasTakenUpload = false

    /// A server that names no methods is taken at its word that it speaks WebDAV
    func allows(_ method: String) -> Bool { methods.isEmpty || methods.contains(method) }
}

struct Answer: Sendable {
    let status: Int
    let head: HTTPURLResponse
    var body = Data()

    func header(_ name: String) -> String? { head.value(forHTTPHeaderField: name) }
    var isSuccess: Bool { (200..<300).contains(status) }
}


final class Client: Sendable {
    let address: Address
    let patience: WebDAVPatience
    private let signIn: SignIn
    private let gate = Gate(Client.places)
    private let trust: any ServerTrust
    private let state = Locked(State())

    /// Requests at once. An open file does not count: two transfers that each hold a reader and wait for a writer would stop for ever.
    static let places = 4

    private struct State: Sendable {
        var wire: Wire?
        /// For open files, one each. A few are kept, so that the next file finds a connection.
        var lanes: [ObjectIdentifier: Wire] = [:]
        var idleLanes: [Wire] = []
        var facts = Facts()
        /// Tags seen as weak. See `version`.
        var weakTags: Set<String> = []
        var weakTagsInOrder: [String] = []
    }

    init(_ profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust, patience: WebDAVPatience) throws {
        address = try Address(profile)
        self.patience = patience
        self.trust = trust
        signIn = SignIn(profile, isSecure: address.isSecure, credentials: credentials) { [address] in
            await trust.allowsClearText(host: profile.host, port: address.port, for: profile.id)
        }
    }

    var facts: Facts { state.withLock { $0.facts } }
    func note(_ change: (inout Facts) -> Void) { state.withLock { change(&$0.facts) } }

    func disconnect() {
        let wires = state.withLock {
            let wires = [$0.wire].compactMap(\.self) + $0.lanes.values
            $0.wire = nil
            $0.lanes = [:]
            $0.idleLanes = []
            $0.facts = Facts()
            return wires
        }
        for wire in wires { wire.close() }
    }

    private func makeWire() -> Wire { Wire(host: address.host, port: address.port, name: address.name, connection: address.connection, trust: trust) }

    private func takeLane() -> Wire {
        state.withLock {
            if let lane = $0.idleLanes.popLast() { return lane }
            let lane = makeWire()
            $0.lanes[ObjectIdentifier(lane)] = lane
            return lane
        }
    }

    private func giveBack(_ lane: Wire) {
        let isKept = state.withLock {
            // Closed by `disconnect` in the meantime
            guard $0.lanes[ObjectIdentifier(lane)] != nil else { return false }
            if $0.idleLanes.count < Self.places {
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
            let wire = makeWire()
            $0.wire = wire
            return wire
        }
    }

    // MARK: Requests

    func own(_ location: FileLocation) throws -> RemoteLocation {
        guard let remote = location.remote, remote.connection == address.connection else {
            throw FileSystemError(.invalidRequest, at: location)
        }
        // The provider makes no ids, so one that comes along means nothing
        return RemoteLocation(connection: remote.connection, components: remote.components.map { .init(name: $0.name) })
    }

    private func request(_ method: String, _ target: RemoteLocation, asFolder: Bool, headers: [String: String], ticket: SignIn.Ticket) throws -> URLRequest {
        guard let url = URL(string: address.text(of: target, asFolder: asFolder)) else { throw FileSystemError(.invalidName, at: .remote(target)) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let header = ticket.header { request.setValue(header, forHTTPHeaderField: "Authorization") }
        return request
    }

    /// Sends a request that can be sent again, and signs in when asked to. The answer can have any status but 401.
    /// `handle` gets the open exchange, for a body that is not collected.
    func send(_ method: String, _ target: RemoteLocation, asFolder: Bool, headers: [String: String] = [:], body: Data? = nil,
              keeping rule: Exchange.Body = .ignore, isChange: Bool = false, handle: ((Exchange) -> Void)? = nil) async throws -> Answer {
        try Task.checkCancellation()
        try await gate.enter()
        defer { gate.leave() }
        let location = FileLocation.remote(target)
        let wire = rule == .stream ? takeLane() : self.wire
        var isStreaming = false
        defer { if rule == .stream, !isStreaming { giveBack(wire) } }
        // Enough for a public server that wants a login to write, a nonce that ran out, and a password typed wrong twice
        for _ in 0..<5 {
            try Task.checkCancellation()
            let ticket = await signIn.ticket(method: method, path: address.path(of: target, asFolder: asFolder))
            var request = try request(method, target, asFolder: asFolder, headers: headers, ticket: ticket)
            request.httpBody = body
            let exchange = wire.send(request, keeping: rule)
            do {
                // A change may be a lot of work for the server, and it says nothing meanwhile
                let head = try await exchange.answerHead(within: isChange ? patience.work : patience.silence)
                if head.statusCode == 401 {
                    exchange.abandon()
                    try await renew(ticket, head, at: location)
                    continue
                }
                await signIn.accepted(ticket)
                var answer = Answer(status: head.statusCode, head: head)
                switch rule {
                case .collect where answer.isSuccess:
                    answer.body = try await exchange.answerBody(within: patience.silence, atMost: patience.work)
                case .stream where answer.isSuccess:
                    isStreaming = true
                    exchange.afterwards { [weak self] in self?.giveBack(wire) }
                    handle?(exchange)
                case .collect, .stream: exchange.abandon()
                case .ignore: break
                }
                return answer
            } catch let failure as WireFailure {
                throw failure.error(at: location, isChange: isChange)
            }
        }
        throw FileSystemError(.authenticationFailed, at: location)
    }

    private func renew(_ ticket: SignIn.Ticket, _ head: HTTPURLResponse, at location: FileLocation) async throws {
        do {
            try await signIn.renew(after: ticket, challenges: Challenge.all(in: head.value(forHTTPHeaderField: "WWW-Authenticate") ?? ""))
        } catch let error as FileSystemError {
            throw FileSystemError(error.code, at: location, retryAfter: error.retryAfter, detail: error.detail)
        }
    }

    /// Opens an upload whose bytes follow. It cannot be sent again, so the caller has signed in with another request before.
    func openUpload(_ target: RemoteLocation, size: Int64?) async throws -> Exchange {
        try Task.checkCancellation()
        let ticket = await signIn.ticket(method: "PUT", path: address.path(of: target, asFolder: false))
        var headers = ["Content-Type": "application/octet-stream"]
        // Without a length the body goes out in chunks, which some servers store as an empty file. The size is checked before it counts.
        if let size { headers["Content-Length"] = String(size) }
        return wire.send(try request("PUT", target, asFolder: false, headers: headers, ticket: ticket), body: BodyPipe(), keeping: .ignore)
    }

    func needsRehearsal() async -> Bool {
        if !facts.hasTakenUpload { return true }
        return await signIn.usesNonce
    }

    // MARK: Looking

    private static let properties = Data("""
        <?xml version="1.0" encoding="utf-8"?><propfind xmlns="DAV:"><prop><resourcetype/><getcontentlength/><getlastmodified/><creationdate/><getetag/></prop></propfind>
        """.utf8)
    private static let quota = Data("""
        <?xml version="1.0" encoding="utf-8"?><propfind xmlns="DAV:"><prop><quota-available-bytes/><quota-used-bytes/></prop></propfind>
        """.utf8)

    /// The reports about an item, or about a folder and what is in it, each with its names. nil for an address that is not ours.
    private func look(_ target: RemoteLocation, asFolder: Bool, deep: Bool, asking body: Data) async throws -> (Answer, [(names: [RemoteName]?, report: Report)]) {
        let headers = ["Depth": deep ? "1" : "0", "Content-Type": "application/xml; charset=utf-8"]
        let limits = MultistatusLimits()
        let answer = try await send("PROPFIND", target, asFolder: asFolder, headers: headers, body: body, keeping: .collect(limits.bytes))
        guard answer.status == 207 else { return (answer, []) }
        let work = Task.detached(priority: .userInitiated) { [address] in
            try Multistatus.reports(in: answer.body, limits: limits) { Task.isCancelled }.map { (address.names(inAddress: $0.address), $0) }
        }
        do {
            return (answer, try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() })
        } catch is MultistatusError {
            try Task.checkCancellation()
            throw FileSystemError(.serverFailure, at: .remote(target), detail: Message.unreadable)
        }
    }

    func stat(_ target: RemoteLocation) async throws -> FileEntry { entry(try await report(on: target, asking: Self.properties), at: target) }

    /// nil when there is no such item
    func statIfThere(_ target: RemoteLocation) async throws -> FileEntry? {
        do {
            return try await stat(target)
        } catch let error as FileSystemError where error.code == .notFound {
            return nil
        }
    }

    private func report(on target: RemoteLocation, asking body: Data) async throws -> Report {
        let location = FileLocation.remote(target)
        var (answer, reports) = try await look(target, asFolder: target.isRoot, deep: false, asking: body)
        if (300..<400).contains(answer.status), isSameFolder(answer, target) {
            (answer, reports) = try await look(target, asFolder: true, deep: false, asking: body)
        }
        guard answer.status == 207 else {
            // Apache answers so for a path that goes on below a file
            if answer.status == 400, let parent = target.parent, try await stat(parent).kind != .folder { throw FileSystemError(.notFound, at: location) }
            throw error(answer, at: location, isReading: true)
        }
        let wanted = address.names(of: target)
        guard let report = reports.first(where: { $0.names.map { Self.mayBe($0, wanted) } ?? false })?.report else {
            throw FileSystemError(.serverFailure, at: location, detail: Message.anotherAddress)
        }
        if let status = report.status, !(200..<300).contains(status) { throw Self.error(status, at: location) }
        return report
    }

    /// Whether a redirect only adds the slash that a folder has at its end
    private func isSameFolder(_ answer: Answer, _ target: RemoteLocation) -> Bool {
        guard let to = answer.header("Location"), to.hasSuffix("/"), let names = address.names(inAddress: to) else { return false }
        return names == address.names(of: target)
    }

    /// Spelled the same, or in another letter case: a server can answer with the case it has on disk
    private static func mayBe(_ a: some Collection<RemoteName>, _ b: some Collection<RemoteName>) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.mayEqual($1) }
    }

    func list(_ folder: RemoteLocation) async throws -> ListPage {
        let location = FileLocation.remote(folder)
        let (answer, reports) = try await look(folder, asFolder: true, deep: true, asking: Self.properties)
        guard answer.status == 207 else {
            // Servers disagree on how to refuse a file with a slash behind it
            if [301, 302, 307, 308, 400, 403, 404, 405, 409].contains(answer.status), try await stat(folder).kind != .folder {
                throw FileSystemError(.wrongKind, at: location)
            }
            throw error(answer, at: location, isReading: true)
        }
        let base = address.names(of: folder)
        var entries: [FileEntry] = [], seen: Set<RemoteName> = [], left = 0, own: Report?
        for (names, report) in reports {
            guard let names else { left += 1; continue }
            if names.count == base.count, Self.mayBe(names, base) {
                own = own ?? report
                continue
            }
            guard names.count == base.count + 1, Self.mayBe(names.dropLast(), base), let name = names.last, seen.insert(name).inserted else {
                left += 1
                continue
            }
            // Gone while the server was listing
            if report.status == 404 || report.status == 410 { continue }
            entries.append(entry(report, at: folder.appending(name)))
        }
        guard let own else { throw FileSystemError(.serverFailure, at: location, detail: Message.anotherAddress) }
        // 507 here means that the server stopped before the end
        if let status = own.status, !(200..<300).contains(status) { throw Self.error(status, at: location) }
        guard own.isFolder != false else { throw FileSystemError(.wrongKind, at: location) }
        return ListPage(entries: entries, unsafeNames: left)
    }

    func space(at target: RemoteLocation) async throws -> StorageSpace? {
        let report = try await report(on: target, asking: Self.quota)
        guard let free = report.freeBytes else { return nil }
        let (total, isTooMuch) = free.addingReportingOverflow(report.usedBytes ?? 0)
        return StorageSpace(available: free, total: report.usedBytes == nil || isTooMuch ? nil : total)
    }

    // MARK: Entries

    private func entry(_ report: Report, at target: RemoteLocation) -> FileEntry {
        let kind: FileEntry.Kind
        if let status = report.status, !(200..<300).contains(status) {
            kind = .other   // It has a name, and the server tells nothing more
        } else {
            kind = report.isFolder ?? report.address.hasSuffix("/") ? .folder : .file
        }
        let isFile = kind == .file
        return FileEntry(location: .remote(target), kind: kind, size: isFile ? report.size : nil, modified: report.modified, created: report.created,
                         isHidden: target.name?.value.utf8.first == UInt8(ascii: "."), version: isFile ? version(report) : nil)
    }

    /// The ETag, or else size and date. A folder has none: what a server gives for one says nothing certain about its content.
    ///
    /// Apache calls a tag weak while the file is younger than a second, because its tag counts in seconds and another edit
    /// could still get the same one, and strong after that. A tag once seen as weak stays weak here: the doubt is about the
    /// content it was given for, and a version that turned into another one would look like an edit.
    private func version(_ report: Report) -> ContentVersion? {
        guard let tag = report.tag, tag.utf8.count <= 1024 else {
            guard let size = report.size, let modified = report.modified else { return nil }
            return ContentVersion(token: "\(size)@\(Int64(modified.timeIntervalSince1970))", strength: .weak)
        }
        let isWeak = tag.hasPrefix("W/")
        let token = isWeak ? String(tag.dropFirst(2)) : tag
        let strength: ContentVersion.Strength = state.withLock { state in
            if isWeak || !Self.isTag(token) {
                if state.weakTags.insert(token).inserted { state.weakTagsInOrder.append(token) }
                if state.weakTagsInOrder.count > 50_000 {
                    state.weakTags.subtract(state.weakTagsInOrder.prefix(25_000))
                    state.weakTagsInOrder.removeFirst(25_000)
                }
                return .weak
            }
            return state.weakTags.contains(token) ? .weak : .strong
        }
        return ContentVersion(token: token, strength: strength)
    }

    /// In quotes, and nothing in it that could end the header or the quotes
    static func isTag(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return bytes.count >= 2 && bytes.first == UInt8(ascii: "\"") && bytes.last == UInt8(ascii: "\"")
            && bytes.dropFirst().dropLast().allSatisfy { $0 > 32 && $0 < 127 && $0 != UInt8(ascii: "\"") && $0 != UInt8(ascii: "\\") }
    }

    /// Whether an ETag header speaks of this version
    static func matches(_ header: String, _ version: ContentVersion) -> Bool {
        (header.hasPrefix("W/") ? String(header.dropFirst(2)) : header) == version.token
    }

    // MARK: Errors

    func error(_ answer: Answer, at location: FileLocation, isReading: Bool = false) -> FileSystemError {
        // A web page, or a server that never heard of the method
        if isReading, answer.isSuccess || answer.status == 405 || answer.status == 501 {
            return FileSystemError(.unsupported, at: location, detail: Message.notWebDAV)
        }
        // Only a plain number of seconds. A date depends on two clocks.
        let wait = answer.header("Retry-After").flatMap { Int($0) }.map { Duration.seconds(min(max(0, $0), 3600)) }
        return Self.error(answer.status, at: location, isChange: !isReading, retryAfter: wait)
    }

    static func error(_ status: Int, at location: FileLocation, isChange: Bool = false, retryAfter: Duration? = nil) -> FileSystemError {
        let code: FileSystemError.Code
        var effect = FileSystemError.Effect.none, detail = "HTTP \(status)"
        switch status {
        case 300..<400: (code, detail) = (.serverFailure, Message.elsewhere)
        case 401: code = .authenticationRequired
        case 402, 403, 423: code = .permissionDenied
        case 404, 409, 410: code = .notFound
        case 405, 415, 501: code = .unsupported
        case 408: code = .timedOut
        case 412: code = .changed
        case 413: code = .fileTooLarge
        case 414: code = .invalidName
        case 429: code = .throttled
        // "Come back later" when it says when, and otherwise a server that is down for now. It did nothing in either case.
        case 503: code = retryAfter == nil ? .serverFailure : .throttled
        case 507: code = .quotaExceeded
        default:
            code = .serverFailure
            // A server that failed, or a proxy that lost sight of it, may have done some of the work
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
