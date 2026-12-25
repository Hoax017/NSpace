import CryptoKit
import Foundation
import NSpaceContracts
import Security

// The only place in NSpace that makes a URLSession. `pod-lint-swift.sh` sees to that.
//
// The app has an App Transport Security exception, because macOS offers none for the servers a user types. So what macOS would
// refuse is decided here, for each request, and no provider can go round it: the URLSession is not handed out.
//
// - https: macOS checks the certificate. One it does not trust needs the user, once for each connection.
// - http to a server on the local network goes to the address that was checked, not to its name. See `LocalNetwork`.
// - http to any other server needs the user, even without a password.
// - No redirect is followed. A provider that wants to go on asks again here, where another server than its own is refused, and so
//   is http for a connection that has https.

/// The server of a connection
package struct WebServer: Sendable {
    package let connection: ConnectionID
    /// As the connection has it: the user knows the server by it
    package let name: String
    package let port: Int
    package let isSecure: Bool
    /// Whether a host, in the form `plain` gives it, is this server
    private let isOwn: @Sendable (String) -> Bool

    package init(connection: ConnectionID, name: String, port: Int, isSecure: Bool, isOwn: @escaping @Sendable (String) -> Bool) {
        self.connection = connection
        self.name = name
        self.port = port
        self.isSecure = isSecure
        self.isOwn = isOwn
    }

    /// The host of the URL when a request may be made for it
    func host(of url: URL) -> String? {
        guard url.scheme?.lowercased() == (isSecure ? "https" : "http"), url.port ?? (isSecure ? 443 : 80) == port,
              url.user() == nil, url.password() == nil, let host = url.host(percentEncoded: true).map(Self.plain), isOwn(host) else { return nil }
        return host
    }

    func isOwn(_ space: URLProtectionSpace) -> Bool { space.port == port && isOwn(Self.plain(space.host)) }

    /// Lowercase, and an IPv6 address as the system writes it: "fe80::1%en0" for "[fe80::1%25en0]"
    package static func plain(_ host: String) -> String {
        host.lowercased().trimmingCharacters(in: ["[", "]"]).replacingOccurrences(of: "%25", with: "%")
    }
}

final class CheckedSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let server: WebServer
    private let trust: any ServerTrust
    private let resolve: LocalNetwork.Resolve
    /// Weak, and set once before the first request
    private weak var owner: (any CheckedSessionOwner)?
    private let queue = OperationQueue()
    private let lock = NSLock()
    // Guarded by the lock
    private var sessions: [Bool: URLSession] = [:]
    private var isClosed = false
    /// Local addresses that did not answer. The next request tries another one of the same name.
    private var failed: Set<String> = []

    init(_ server: WebServer, trust: any ServerTrust, resolve: @escaping LocalNetwork.Resolve = LocalNetwork.addresses) {
        self.server = server
        self.trust = trust
        self.resolve = resolve
        queue.maxConcurrentOperationCount = 1
    }

    func attach(_ owner: any CheckedSessionOwner) { self.owner = owner }

    /// A task for the request, not started. Throws before anything is sent when the request may not go out.
    func task(for request: URLRequest) async throws -> URLSessionDataTask {
        guard let url = request.url, let host = server.host(of: url) else { throw WireFailure.elsewhere }
        var request = request, isDirect = false
        if server.isSecure {
            isDirect = LocalNetwork.isLocalAddress(host)
        } else {
            switch await LocalNetwork.way(to: host, avoiding: lock.withLock { failed }, resolve: resolve) {
            case .direct(let address):
                guard let pinned = Self.request(request, to: address) else { throw WireFailure.elsewhere }
                (request, isDirect) = (pinned, true)
            case .ask:
                guard await trust.allowsClearText(host: server.name, port: server.port, for: server.connection) else { throw WireFailure.clearText }
            case .nowhere:
                try Task.checkCancellation()
                throw WireFailure.unreachable
            }
        }
        try Task.checkCancellation()
        return try lock.withLock {
            // URLSession crashes when it is asked for a task after its end
            guard !isClosed else { throw WireFailure.closed }
            return session(isDirect: isDirect).dataTask(with: request)
        }
    }

    func close() {
        let all = lock.withLock {
            isClosed = true
            return sessions.values
        }
        for session in all { session.invalidateAndCancel() }
    }

    /// Only under the lock
    private func session(isDirect: Bool) -> URLSession {
        if let session = sessions[isDirect] { return session }
        let settings = URLSessionConfiguration.ephemeral
        settings.urlCache = nil
        settings.urlCredentialStorage = nil
        settings.httpCookieStorage = nil
        settings.httpCookieAcceptPolicy = .never
        settings.httpShouldSetCookies = false
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        settings.waitsForConnectivity = false
        // What App Transport Security would ask for
        settings.tlsMinimumSupportedProtocolVersion = .TLSv12
        // `Exchange` does the waiting: a reader who takes a pause must not look like a silent server
        settings.timeoutIntervalForRequest = 7 * 24 * 3600
        settings.timeoutIntervalForResource = 365 * 24 * 3600
        // Open files hold a connection each. The gate of a provider limits the requests, and a limit here would make the two wait for each other.
        settings.httpMaximumConnectionsPerHost = 64
        settings.httpAdditionalHeaders = ["User-Agent": "NSpace", "Accept-Language": "en", "Accept-Encoding": "identity"]
        // A proxy would be the server that is connected to, and it may be anywhere
        if isDirect { settings.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: settings, delegate: self, delegateQueue: queue)
        sessions[isDirect] = session
        return session
    }

    // MARK: The address

    /// The same request, sent to the address that was checked. The server still reads its own name.
    static func request(_ request: URLRequest, to address: String) -> URLRequest? {
        guard let text = request.url?.absoluteString, let slashes = text.range(of: "://") else { return nil }
        let rest = text[slashes.upperBound...], authority = rest.prefix { !"/?#".contains($0) }
        let host = authority.last == "]" ? authority : authority.lastIndex(of: ":").map { authority[..<$0] } ?? authority
        let port = authority[host.endIndex...]
        let written = address.contains(":") ? "[\(address.replacingOccurrences(of: "%", with: "%25"))]" : address
        guard let url = URL(string: "http://" + written + port + rest[authority.endIndex...]) else { return nil }
        var request = request
        request.url = url
        if request.value(forHTTPHeaderField: "Host") == nil { request.setValue(String(authority), forHTTPHeaderField: "Host") }
        return request
    }

    // MARK: Certificates and redirects

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let certificate = space.serverTrust else {
            // A client certificate, or the user's Kerberos ticket: nobody asked NSpace to show either
            return completionHandler(.rejectProtectionSpace, nil)
        }
        // macOS may have to ask a certificate authority, which blocks
        let check = Certificate(trust: certificate)
        let isOurs = server.isOwn(space)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            if check.isTrustedByTheSystem { return completionHandler(.useCredential, URLCredential(trust: check.trust)) }
            // An exception is for this server. A proxy in between gets none.
            guard isOurs, let leaf = check.leaf else { return completionHandler(.cancelAuthenticationChallenge, nil) }
            let identity = ServerIdentity(kind: .tlsCertificate, host: server.name, port: server.port,
                                          label: UntrustedText.display(String((SecCertificateCopySubjectSummary(leaf) as String? ?? "").prefix(200))),
                                          sha256: Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)))
            Task {
                owner?.isAsking(true)
                let isAccepted = await trust.isTrusted(identity, for: server.connection)
                owner?.isAsking(false)
                completionHandler(isAccepted ? .useCredential : .cancelAuthenticationChallenge, isAccepted ? URLCredential(trust: check.trust) : nil)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // The 401 then comes as an answer, and the provider deals with it. The default would send a Kerberos ticket along.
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

    // MARK: For the owner

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData sent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        owner?.sent(task)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        completionHandler(owner?.received(response, for: dataTask) == true ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { owner?.received(data, for: dataTask) }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if !server.isSecure, let url = task.originalRequest?.url, let host = url.host(percentEncoded: true).map(WebServer.plain) {
            lock.withLock {
                if (error as? URLError)?.code == .cannotConnectToHost {
                    // Failed before: every address had its turn, and the round begins again
                    if failed.contains(host) { failed = [host] } else { failed.insert(host) }
                } else if error == nil {
                    failed.remove(host)
                }
            }
        }
        owner?.ended(task, error)
    }
}

/// Used on one queue after the other, never on two at once
private struct Certificate: @unchecked Sendable {
    let trust: SecTrust
    var isTrustedByTheSystem: Bool { SecTrustEvaluateWithError(trust, nil) }
    var leaf: SecCertificate? { (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first }
}

/// Gets the events of its tasks, on one queue. `received(data)` may block it, which stops the network.
protocol CheckedSessionOwner: AnyObject, Sendable {
    func sent(_ task: URLSessionTask)
    /// False ends the task
    func received(_ response: URLResponse, for task: URLSessionTask) -> Bool
    func received(_ data: Data, for task: URLSessionTask)
    func ended(_ task: URLSessionTask, _ error: (any Error)?)
    /// The user is asked about a certificate, or has answered
    func isAsking(_ begins: Bool)
}
