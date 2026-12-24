import CryptoKit
import Foundation
import NSpaceContracts
import Security

// Private concern: one request and its answer over URLSession, with nothing kept on disk and no more than a few chunks in memory.
//
// Seen on macOS 26 and relied on, with a test for each: URLSession sends a GET again by itself when the connection breaks, but no
// request that changes something. A suspended task stops reading from the network. A content coding is undone even when none was
// asked for. A redirect is followed only if the delegate says so.

/// Everything that is waited for has an end, even when the server says nothing
public struct WebDAVPatience: Sendable {
    /// Nothing at all from the server, while an answer or more bytes are due
    public var silence: Duration
    /// The server's own work: moving or deleting a large folder, storing an upload whose last byte has arrived
    public var work: Duration
    /// Clearing up after an upload that ended early
    public var cleaning: Duration

    public init(silence: Duration = .seconds(60), work: Duration = .seconds(900), cleaning: Duration = .seconds(10)) {
        self.silence = silence
        self.work = work
        self.cleaning = cleaning
    }
}

/// Why an exchange ended without a whole answer
enum WireFailure: Error, Equatable {
    /// The request never left
    case unreachable
    case untrusted
    case broken
    case silent
    case tooLong
    case malformed
    case closed
    case notSecure

    /// `isChange` is true when the request could have changed something that the user can see
    func error(at location: FileLocation, isChange: Bool) -> FileSystemError {
        let effect: FileSystemError.Effect = isChange ? .unknown : .none
        return switch self {
        case .unreachable: FileSystemError(.offline, at: location)
        case .untrusted: FileSystemError(.untrustedServer, at: location)
        case .notSecure: FileSystemError(.serverFailure, at: location, detail: "TLS")
        case .broken, .closed: FileSystemError(.interrupted, at: location, effect: effect)
        case .silent: FileSystemError(.timedOut, at: location, effect: effect)
        case .tooLong: FileSystemError(.serverFailure, at: location, effect: effect, detail: "The answer is too long")
        case .malformed: FileSystemError(.serverFailure, at: location, effect: effect, detail: "The answer cannot be read")
        }
    }
}

// MARK: - The session

final class Wire: Sendable {
    private let session: URLSession
    private let traffic: Traffic

    init(host: String, port: Int, connection: ConnectionID, trust: any ServerTrust) {
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.urlCredentialStorage = nil
        settings.httpCookieStorage = nil
        settings.httpCookieAcceptPolicy = .never
        settings.httpShouldSetCookies = false
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        settings.waitsForConnectivity = false
        // `Exchange` does the waiting: a reader who takes a pause must not look like a silent server
        settings.timeoutIntervalForRequest = 7 * 24 * 3600
        settings.timeoutIntervalForResource = 365 * 24 * 3600
        // Open files hold a connection each. The gate in `Client` limits the requests, and a limit here would make the two wait for each other.
        settings.httpMaximumConnectionsPerHost = 64
        settings.httpAdditionalHeaders = ["User-Agent": "NSpace", "Accept-Language": "en", "Accept-Encoding": "identity"]
        traffic = Traffic(host: host, port: port, connection: connection, trust: trust)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: settings, delegate: traffic, delegateQueue: queue)
    }

    func send(_ request: URLRequest, body: BodyPipe? = nil, keeping rule: Exchange.Body) -> Exchange {
        var request = request
        if let body { request.httpBodyStream = body.input }
        let exchange = Exchange(task: session.dataTask(with: request), rule: rule, pipe: body)
        traffic.add(exchange)
        exchange.begin()
        return exchange
    }

    func close() {
        traffic.closeAll()
        session.invalidateAndCancel()
    }

    // The session keeps its delegate until it is told to stop
    deinit { close() }
}

/// The delegate: hands each event to its exchange, and decides on certificates, redirects and sign-in
private final class Traffic: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let connection: ConnectionID
    private let trust: any ServerTrust
    private let lock = NSLock()
    private var exchanges: [Int: Exchange] = [:]

    init(host: String, port: Int, connection: ConnectionID, trust: any ServerTrust) {
        self.host = host
        self.port = port
        self.connection = connection
        self.trust = trust
    }

    func add(_ exchange: Exchange) { lock.withLock { exchanges[exchange.key] = exchange } }

    func closeAll() {
        let all = lock.withLock { Array(exchanges.values) }
        for exchange in all { exchange.stop(.closed) }
    }

    private func exchange(_ task: URLSessionTask) -> Exchange? { lock.withLock { exchanges[task.taskIdentifier] } }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let certificate = space.serverTrust else {
            // A client certificate, or the user's Kerberos ticket: nobody asked NSpace to show either
            return completionHandler(.rejectProtectionSpace, nil)
        }
        // macOS may have to ask a certificate authority, which blocks
        let check = Certificate(trust: certificate)
        let isOurs = space.host.lowercased() == host.trimmingCharacters(in: ["[", "]"]) && space.port == port
        DispatchQueue.global(qos: .userInitiated).async { [connection, trust, host, port] in
            if check.isTrustedByTheSystem { return completionHandler(.useCredential, URLCredential(trust: check.trust)) }
            // An exception is for this server. A proxy in between gets none.
            guard isOurs, let leaf = check.leaf else { return completionHandler(.cancelAuthenticationChallenge, nil) }
            let identity = ServerIdentity(kind: .tlsCertificate, host: host, port: port,
                                          label: UntrustedText.display(String((SecCertificateCopySubjectSummary(leaf) as String? ?? "").prefix(200))),
                                          sha256: Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)))
            Task {
                let isAccepted = await trust.isTrusted(identity, for: connection)
                completionHandler(isAccepted ? .useCredential : .cancelAuthenticationChallenge, isAccepted ? URLCredential(trust: check.trust) : nil)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // The 401 then comes as an answer, and `SignIn` deals with it. The default would send a Kerberos ticket along.
        completionHandler(.rejectProtectionSpace, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        // What was sent is gone from memory
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, willCacheResponse proposed: CachedURLResponse,
                    completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData sent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        exchange(task)?.sent()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, let exchange = exchange(dataTask) else { return completionHandler(.cancel) }
        exchange.received(response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { exchange(dataTask)?.received(data) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.withLock { exchanges.removeValue(forKey: task.taskIdentifier) }?.ended(error)
    }
}

/// Used on one queue after the other, never on two at once
private struct Certificate: @unchecked Sendable {
    let trust: SecTrust
    var isTrustedByTheSystem: Bool { SecTrustEvaluateWithError(trust, nil) }
    var leaf: SecCertificate? { (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first }
}

// MARK: - One request

final class Exchange: @unchecked Sendable {
    enum Body: Equatable {
        /// Up to so many bytes, and an error above
        case collect(Int)
        /// Pulled by a reader. The network waits while it does not pull.
        case stream
        /// Only the head counts
        case ignore
    }

    let key: Int
    private let task: URLSessionDataTask
    private let pipe: BodyPipe?
    private let lock = NSLock()

    // Guarded by the lock
    private var rule: Body
    private var head: HTTPURLResponse?
    private var chunks: [Data] = []
    private var held = 0
    private var ignored = 0
    private var isSuspended = false
    private var end: Result<Void, WireFailure>?
    private var changes = 0
    private var lastSign = ContinuousClock.now
    private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Above it the network has to wait, and it goes on below a quarter of it
    private static let mostHeld = 1 << 20

    fileprivate init(task: URLSessionDataTask, rule: Body, pipe: BodyPipe?) {
        key = task.taskIdentifier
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
            defer { waiting = [:] }
            return waiting.values
        }
        for wake in awake { wake.resume() }
    }

    fileprivate func sent() { change {} }

    fileprivate func received(_ response: HTTPURLResponse) {
        change { head = response }
        if lock.withLock({ rule == .ignore }) { stopSoon() }
    }

    /// Nobody wants the body, but a short one is worth taking: the connection can then be used again
    func abandon() {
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
                if held > Self.mostHeld, !isSuspended {
                    isSuspended = true
                    task.suspend()
                }
            }
        }
    }

    fileprivate func ended(_ error: (any Error)?) {
        change {
            guard end == nil else { return }
            end = error.map { .failure(Self.failure($0)) } ?? .success(())
        }
        pipe?.close()
    }

    /// Ends it from our side
    func stop(_ failure: WireFailure = .closed) {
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
             .callIsActive, .appTransportSecurityRequiresSecureConnection: .unreachable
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
    private func wait<T>(_ limit: Duration, until deadline: ContinuousClock.Instant? = nil, _ look: () throws -> T?) async throws -> T {
        let start = ContinuousClock.now
        while true {
            if Task.isCancelled {
                stop()
                throw CancellationError()
            }
            let (found, seen, silentSince) = try lock.withLock { (try look(), changes, max(lastSign, start)) }
            if let found { return found }
            let until = min(silentSince + limit, deadline ?? silentSince + limit)
            guard until > .now else {
                stop(.silent)
                throw WireFailure.silent
            }
            await next(after: seen, until: until)
        }
    }

    private func next(after seen: Int, until: ContinuousClock.Instant) async {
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

    func answerHead(within limit: Duration) async throws -> HTTPURLResponse {
        try await wait(limit) {
            if let head { return head }
            if case .failure(let failure)? = end { throw failure }
            if end != nil { throw WireFailure.malformed }
            return nil
        }
    }

    /// The whole body, for `.collect`
    func answerBody(within limit: Duration, atMost total: Duration) async throws -> Data {
        try await wait(limit, until: .now + total) {
            switch end {
            case nil: return nil
            case .success?: return Data(chunks.joined())
            case .failure(let failure)?: throw failure
            }
        }
    }

    /// The next bytes, or nil at the end of the answer. For `.stream`.
    func next(upTo count: Int, within limit: Duration) async throws -> Data? {
        let part: Data = try await wait(limit) {
            if let first = chunks.first {
                let part = first.prefix(count)
                if part.count == first.count { chunks.removeFirst() } else { chunks[0] = first.dropFirst(count) }
                held -= part.count
                if isSuspended, held < Self.mostHeld / 4 {
                    isSuspended = false
                    lastSign = .now
                    task.resume()
                }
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
    func send(_ data: Data, within limit: Duration) async throws -> HTTPURLResponse? {
        guard let pipe, !data.isEmpty else { return nil }
        pipe.offer(data)
        return try await wait(limit) { () -> HTTPURLResponse?? in
            if let head { return .some(head) }
            if case .failure(let failure)? = end { throw failure }
            if end != nil { throw WireFailure.malformed }
            return pipe.isEmpty ? .some(nil) : nil
        }
    }

    func finishSending() { pipe?.finish() }
}

// MARK: - The body of an upload

/// Two joined streams: what is offered on one side is read by URLSession on the other, and no more than one chunk waits
final class BodyPipe: NSObject, StreamDelegate, @unchecked Sendable {
    let input: InputStream
    private let output: OutputStream
    private let queue = DispatchQueue(label: "nspace.webdav.upload")
    private let lock = NSLock()
    private var rest = Data()
    private var isLast = false
    private var isClosed = false
    /// Set before the first byte
    var onChange: (@Sendable () -> Void)?

    override init() {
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

    func stream(_ stream: Stream, handle event: Stream.Event) {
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
