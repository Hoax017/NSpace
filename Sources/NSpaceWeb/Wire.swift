import Foundation
import NSpaceContracts

// Private concern: one request and its answer over URLSession, with nothing kept on disk and no more than a few chunks in memory.
//
// Seen on macOS 26 and relied on, with a test for each: URLSession sends a GET again by itself when the connection breaks, but no
// request that changes something. A content coding is undone even when none was asked for. A redirect is followed only if the
// delegate says so. A delegate that does not return stops the network, while `suspend` and `resume` in quick succession get lost: the
// task then hangs, or fills the memory as fast as the server can send.

/// Why an exchange ended without a whole answer
package enum WireFailure: Error, Equatable {
    /// The request never left
    case unreachable
    case untrusted
    case broken
    case silent
    case tooLong
    case malformed
    case closed
    case notSecure
    /// macOS lets an app use http only when its Info.plist says so
    case notAllowed
    /// Nobody agreed that it may go out unencrypted
    case clearText
    /// To another server than the one of the connection, or from https to http
    case elsewhere

    /// `isChange` is true when the request could have changed something that the user can see
    package func error(at location: FileLocation, isChange: Bool) -> FileSystemError {
        let effect: FileSystemError.Effect = isChange ? .unknown : .none
        return switch self {
        case .unreachable: FileSystemError(.offline, at: location)
        case .untrusted: FileSystemError(.untrustedServer, at: location)
        case .clearText: FileSystemError(.untrustedServer, at: location, detail: Message.clearText)
        case .elsewhere: FileSystemError(.invalidRequest, at: location)
        case .notSecure: FileSystemError(.serverFailure, at: location, detail: Message.notSecure)
        case .notAllowed: FileSystemError(.unsupported, at: location, detail: Message.notAllowed)
        case .broken, .closed: FileSystemError(.interrupted, at: location, effect: effect)
        case .silent: FileSystemError(.timedOut, at: location, effect: effect)
        case .tooLong, .malformed: FileSystemError(.serverFailure, at: location, effect: effect, detail: Message.unreadable)
        }
    }
}

// MARK: - The session

package final class Wire: Sendable {
    private let session: CheckedSession
    private let traffic = Traffic()

    /// A wire takes any number of exchanges, but only one with a body that is streamed: its reader holds up the whole wire.
    package convenience init(_ server: WebServer, trust: any ServerTrust) { self.init(CheckedSession(server, trust: trust)) }

    init(_ session: CheckedSession) {
        self.session = session
        session.attach(traffic)
    }

    /// Checks the server first, which can take as long as the user needs to answer. Throws a `WireFailure` when nothing may be sent.
    package func send(_ request: URLRequest, body: BodyPipe? = nil, keeping rule: Exchange.Body) async throws -> Exchange {
        var request = request
        if let body { request.httpBodyStream = body.input }
        let exchange = Exchange(task: try await session.task(for: request), rule: rule, pipe: body)
        traffic.add(exchange)
        exchange.begin()
        return exchange
    }

    package func close() {
        traffic.closeAll()
        session.close()
    }

    // The session keeps its delegate until it is told to stop
    deinit { close() }
}

/// Hands each event to its exchange
private final class Traffic: CheckedSessionOwner, @unchecked Sendable {
    private let lock = NSLock()
    private var exchanges: [ObjectIdentifier: Exchange] = [:]
    /// Certificates the user is being asked about
    private var questions = 0

    func add(_ exchange: Exchange) {
        let isAsking = lock.withLock {
            exchanges[exchange.key] = exchange
            return questions > 0
        }
        if isAsking { exchange.hold(true) }
    }

    /// The time the user takes to read a fingerprint is not the server's silence
    func isAsking(_ begins: Bool) {
        let (all, isOver) = lock.withLock {
            questions += begins ? 1 : -1
            return (Array(exchanges.values), questions == 0)
        }
        for exchange in all { exchange.hold(!isOver) }
    }

    func closeAll() {
        let all = lock.withLock { Array(exchanges.values) }
        for exchange in all { exchange.stop(.closed) }
    }

    private func exchange(_ task: URLSessionTask) -> Exchange? { lock.withLock { exchanges[ObjectIdentifier(task)] } }

    func sent(_ task: URLSessionTask) { exchange(task)?.sent() }

    func received(_ response: URLResponse, for task: URLSessionTask) -> Bool {
        guard let response = response as? HTTPURLResponse, let exchange = exchange(task) else { return false }
        exchange.received(response)
        return true
    }

    func received(_ data: Data, for task: URLSessionTask) { exchange(task)?.received(data) }

    func ended(_ task: URLSessionTask, _ error: (any Error)?) {
        lock.withLock { exchanges.removeValue(forKey: ObjectIdentifier(task)) }?.ended(error)
    }
}

// MARK: - One request

package final class Exchange: @unchecked Sendable {
    package enum Body: Equatable, Sendable {
        /// Up to so many bytes, and an error above
        case collect(Int)
        /// Pulled by a reader. The network waits while it does not pull.
        case stream
        /// Only the head counts
        case ignore
    }

    /// The task lives as long as its exchange, so no other one gets the same key meanwhile
    let key: ObjectIdentifier
    private let task: URLSessionDataTask
    private let pipe: BodyPipe?
    private let lock = NSCondition()

    // Guarded by the lock
    private var rule: Body
    private var head: HTTPURLResponse?
    private var chunks: [Data] = []
    private var held = 0
    private var ignored = 0
    private var whenOver: (@Sendable () -> Void)?
    private var end: Result<Void, WireFailure>?
    /// URLSession is done with it, which comes a little after an end from our side
    private var hasEnded = false
    private var changes = 0
    /// Of a clock that stops while the Mac sleeps, or every request would have timed out on waking
    private var lastSign = SuspendingClock.now
    private var isHeld = false
    private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Above it the network has to wait
    private static let mostHeld = 1 << 20

    fileprivate init(task: URLSessionDataTask, rule: Body, pipe: BodyPipe?) {
        key = ObjectIdentifier(task)
        self.task = task
        self.rule = rule
        self.pipe = pipe
    }

    fileprivate func begin() {
        pipe?.onChange = { [weak self] in self?.sent() }
        task.resume()
    }

    // MARK: Events

    /// Runs the change, and wakes whoever waits
    private func change(_ body: () -> Void) {
        let awake = lock.withLock {
            body()
            changes += 1
            lastSign = .now
            lock.broadcast()
            defer { waiting = [:] }
            return waiting.values
        }
        for wake in awake { wake.resume() }
    }

    fileprivate func sent() { change {} }
    /// While held, silence has no limit
    fileprivate func hold(_ isHeld: Bool) { change { self.isHeld = isHeld } }

    fileprivate func received(_ response: HTTPURLResponse) {
        change { head = response }
        if lock.withLock({ rule == .ignore }) { stopSoon() }
    }

    /// Nobody wants the body, but a short one is worth taking: the connection can then be used again
    package func abandon() {
        change {
            rule = .ignore
            ignored += held
            held = 0
            chunks = []
        }
        stopSoon()
    }

    /// Nobody is there any more to notice a body that never ends
    private func stopSoon() { DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in self?.stop() } }

    fileprivate func received(_ data: Data) {
        change {
            guard end == nil else { return }
            switch rule {
            case .ignore:
                ignored += data.count
                if ignored > 1 << 16 { finish(.success(())) }
            case .collect(let limit):
                chunks.append(data)
                held += data.count
                if held > limit {
                    chunks = []
                    finish(.failure(.tooLong))
                }
            case .stream:
                chunks.append(data)
                held += data.count
            }
        }
        // On the queue of the delegate, which is a thread of its own and not one of Swift's
        lock.withLock { while rule == .stream, end == nil, held > Self.mostHeld { lock.wait() } }
    }

    /// Runs the body when the connection is free again, at once if it is
    package func afterwards(_ body: @escaping @Sendable () -> Void) {
        let isOver = lock.withLock {
            if !hasEnded { whenOver = body }
            return hasEnded
        }
        if isOver { body() }
    }

    fileprivate func ended(_ error: (any Error)?) {
        change {
            hasEnded = true
            if end == nil { end = error.map { .failure(Self.failure($0)) } ?? .success(()) }
        }
        pipe?.close()
        lock.withLock { () -> (@Sendable () -> Void)? in
            defer { whenOver = nil }
            return whenOver
        }?()
    }

    /// Ends it from our side
    package func stop(_ failure: WireFailure = .closed) {
        change { if end == nil { finish(.failure(failure)) } }
    }

    /// Only under the lock
    private func finish(_ result: Result<Void, WireFailure>) {
        end = result
        task.cancel()
    }

    private static func failure(_ error: any Error) -> WireFailure {
        guard let error = error as? URLError else { return .broken }
        return switch error.code {
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet, .internationalRoamingOff, .dataNotAllowed,
             .callIsActive: .unreachable
        case .appTransportSecurityRequiresSecureConnection: .notAllowed
        // We cancel only after noting why, so this one is a certificate that was refused
        case .cancelled, .userCancelledAuthentication, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid: .untrusted
        case .secureConnectionFailed, .clientCertificateRejected, .clientCertificateRequired: .notSecure
        case .timedOut: .silent
        case .badServerResponse, .cannotParseResponse, .cannotDecodeRawData, .cannotDecodeContentData, .httpTooManyRedirects: .malformed
        case .dataLengthExceedsMaximum: .tooLong
        default: .broken
        }
    }

    // MARK: Waiting

    /// Returns what `look` finds, as soon as it finds something. Ends the exchange when the task is cancelled, or after `limit`
    /// without a sign of life.
    private func wait<T>(_ limit: Duration, until deadline: SuspendingClock.Instant? = nil, _ look: () throws -> T?) async throws -> T {
        let start = SuspendingClock.now
        while true {
            if Task.isCancelled {
                stop()
                throw CancellationError()
            }
            let (found, seen, silentSince) = try lock.withLock { (try look(), changes, max(lastSign, start)) }
            if let found { return found }
            let until = lock.withLock { isHeld } ? .now + .seconds(60) : min(silentSince + limit, deadline ?? silentSince + limit)
            guard until > .now else {
                stop(.silent)
                throw WireFailure.silent
            }
            await next(after: seen, until: until)
        }
    }

    private func next(after seen: Int, until: SuspendingClock.Instant) async {
        let key = UUID()
        let seconds = max(0, (until - .now) / .seconds(1))
        let timer = DispatchWorkItem { [weak self] in self?.wake(key) }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
                let isLate = lock.withLock {
                    if changes != seen || Task.isCancelled { return true }
                    waiting[key] = wake
                    return false
                }
                if isLate { return wake.resume() }
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds + 0.001, execute: timer)
            }
        } onCancel: {
            wake(key)
        }
        timer.cancel()
    }

    private func wake(_ key: UUID) { lock.withLock { waiting.removeValue(forKey: key) }?.resume() }

    // MARK: The answer

    package func answerHead(within limit: Duration) async throws -> HTTPURLResponse {
        try await wait(limit) {
            if let head { return head }
            if case .failure(let failure)? = end { throw failure }
            if end != nil { throw WireFailure.malformed }
            return nil
        }
    }

    /// The whole body, for `.collect`
    package func answerBody(within limit: Duration, atMost total: Duration) async throws -> Data {
        try await wait(limit, until: .now + total) {
            switch end {
            case nil: return nil
            case .success?: return Data(chunks.joined())
            case .failure(let failure)?: throw failure
            }
        }
    }

    /// The next bytes, or nil at the end of the answer. For `.stream`.
    package func next(upTo count: Int, within limit: Duration) async throws -> Data? {
        let part: Data = try await wait(limit) {
            if let first = chunks.first {
                let part = first.prefix(count)
                if part.count == first.count { chunks.removeFirst() } else { chunks[0] = first.dropFirst(count) }
                held -= part.count
                lock.broadcast()
                return Data(part)
            }
            switch end {
            case nil: return nil
            case .success?: return Data()
            case .failure(let failure)?: throw failure
            }
        }
        return part.isEmpty ? nil : part
    }

    // MARK: The request body

    /// Returns when the bytes are on their way, or with the answer when the server does not want to hear the rest
    package func send(_ data: Data, within limit: Duration) async throws -> HTTPURLResponse? {
        guard let pipe, !data.isEmpty else { return nil }
        pipe.offer(data)
        return try await wait(limit) { () -> HTTPURLResponse?? in
            if let head { return .some(head) }
            if case .failure(let failure)? = end { throw failure }
            if end != nil { throw WireFailure.malformed }
            return pipe.isEmpty ? .some(nil) : nil
        }
    }

    package func finishSending() { pipe?.finish() }
}

// MARK: - The body of an upload

/// Two joined streams: what is offered on one side is read by URLSession on the other, and no more than one chunk waits
package final class BodyPipe: NSObject, StreamDelegate, @unchecked Sendable {
    let input: InputStream
    private let output: OutputStream
    private let queue = DispatchQueue(label: "nspace.web.upload")
    private let lock = NSLock()
    private var rest = Data()
    private var isLast = false
    private var isClosed = false
    /// Set before the first byte
    var onChange: (@Sendable () -> Void)?

    package override init() {
        var input: InputStream?, output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 1 << 18, inputStream: &input, outputStream: &output)
        self.input = input!
        self.output = output!
        super.init()
        self.output.delegate = self
        CFWriteStreamSetDispatchQueue(self.output, queue)
        self.output.open()
    }

    deinit { shut() }

    var isEmpty: Bool { lock.withLock { rest.isEmpty } }

    func offer(_ data: Data) {
        lock.withLock { rest = data }
        queue.async { [weak self] in self?.pump() }
    }

    /// No more bytes. The server sees the end once those before it have gone.
    func finish() {
        lock.withLock { isLast = true }
        queue.async { [weak self] in self?.pump() }
    }

    /// Only once the request is over: an end of the stream before that would pass for the end of the file
    func close() { queue.async { self.shut() } }

    private func shut() {
        let isFirst = lock.withLock {
            defer { isClosed = true }
            return !isClosed
        }
        guard isFirst else { return }
        output.delegate = nil
        CFWriteStreamSetDispatchQueue(output, nil)
        output.close()
    }

    package func stream(_ stream: Stream, handle event: Stream.Event) {
        // When the other side is gone, the exchange has ended or is about to, and says why
        if event == .hasSpaceAvailable { pump() }
    }

    /// On the queue only
    private func pump() {
        while true {
            let part = lock.withLock { isClosed ? Data() : rest.prefix(1 << 16) }
            guard !part.isEmpty, output.hasSpaceAvailable else { break }
            let count = part.withUnsafeBytes { output.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: part.count) }
            guard count > 0 else { break }
            lock.withLock { rest = count == rest.count ? Data() : rest.dropFirst(count) }
        }
        onChange?()
        if lock.withLock({ isLast && rest.isEmpty }) { shut() }
    }
}
