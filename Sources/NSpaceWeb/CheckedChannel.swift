import CryptoKit
import Darwin
import Foundation
import NSpaceContracts
import Security

// The only place in NSpace that opens a socket to a server. `pod-lint-swift.sh` sees to that. It is for protocols that URLSession
// does not speak (FTP), and has the rules of `CheckedSession`, so no provider can go round them: the socket is not handed out.
//
// - Without encryption, a server on the local network is reached at the address that was checked, and any other needs the user.
// - With encryption, macOS checks the certificate. One it does not trust needs the user, once for each connection. TLS 1.2 is the
//   least. Before the handshake nothing can be sent but the words that ask for it, so neither a password nor a name can slip out.
// - A second channel (the data connection of FTP) goes to the address of the first, whatever the server says, and is encrypted if
//   the first one is. It has to show the same certificate, or prove by the resumed session that it is the same server.
//
// TLS is Secure Transport over a socket, not Network.framework. Many FTP servers refuse a data connection that does not resume the
// TLS session of the control connection. Network.framework keeps its sessions by port, so there it never does; Secure Transport is
// told which session to resume. What that costs is TLS 1.3. See docs/design/virtual-file-system.md, 4.4.

/// What a channel goes to, and how it is protected
package struct ChannelServer: Sendable {
    package enum Protection: Sendable {
        case none
        /// Encrypted from the first byte
        case fromTheStart
        /// Encrypted once the server agreed to this line, which is all that is ever sent before
        case after(request: String)
    }

    package let connection: ConnectionID
    /// As the connection has it: the user knows the server by it
    package let name: String
    package let port: Int
    package let protection: Protection
    /// `name` as it is looked up, without the characters of other scripts
    let host: String

    /// nil for a name or port that cannot be those of a server
    package init?(connection: ConnectionID, name: String, port: Int, protection: Protection) {
        guard !name.isEmpty, (1...65_535).contains(port),
              name.unicodeScalars.allSatisfy({ !"/\\@?#[] \"<>".unicodeScalars.contains($0) && $0.value > 32 && $0.value != 127 }) else { return nil }
        if name.contains(":") {
            host = name.lowercased()
        } else {
            guard let url = URL(string: "ftp://\(name)"), url.port == nil, let host = url.host(percentEncoded: true), !host.isEmpty, !host.contains("%") else { return nil }
            self.host = host.lowercased()
        }
        self.connection = connection
        self.name = name
        self.port = port
        self.protection = protection
    }
}

package final class CheckedChannel: @unchecked Sendable {
    /// What the channels of one connection share
    private struct Context: Sendable {
        let server: ChannelServer
        let trust: any ServerTrust
        /// The one that was checked, and the one a second channel goes to
        let address: String
        /// New for each first channel. Only channels with the same one resume each other's TLS session.
        let session: Data
    }

    private let context: Context
    /// SHA-256 of the certificate the first channel accepted. A channel that has it accepts no other and asks nobody.
    private let pinned: Data?
    private let socket: Socket
    /// Blocking calls run here, one after the other, and never on a thread of Swift
    private let queue = DispatchQueue(label: "nspace.web.channel", qos: .userInitiated)
    // Used on the queue only
    private var secure: (any SecureLayer)?
    private var accepted: Data?
    private var buffer = Data()
    private var isAtEnd = false
    private var hasGoodbye = false

    private init(_ context: Context, pinned: Data?, socket: Socket) {
        self.context = context
        self.pinned = pinned
        self.socket = socket
    }

    deinit { socket.close() }

    // MARK: Opening

    /// Connects, and asks the user where that is needed. With `.fromTheStart` it is encrypted on return. Throws a `WireFailure`, and
    /// `.clearText` before anything is sent.
    package static func open(to server: ChannelServer, trust: any ServerTrust, within limit: Duration) async throws -> CheckedChannel {
        try await open(to: server, trust: trust, within: limit, resolve: LocalNetwork.addresses)
    }

    static func open(to server: ChannelServer, trust: any ServerTrust, within limit: Duration, resolve: LocalNetwork.Resolve) async throws -> CheckedChannel {
        if case .none = server.protection {
            var failed: Set<String> = []
            while true {
                switch await LocalNetwork.way(to: server.host, avoiding: failed, resolve: resolve) {
                case .direct(let address):
                    // Every address had its turn
                    guard failed.insert(address).inserted else { throw WireFailure.unreachable }
                    do { return try await connect(to: address, server, trust, limit) } catch WireFailure.unreachable {}
                case .ask:
                    guard await trust.allowsClearText(host: server.name, port: server.port, for: server.connection) else { throw WireFailure.clearText }
                    try Task.checkCancellation()
                    return try await connectToAny(of: await resolve(server.host), server, trust, limit)
                case .nowhere:
                    try Task.checkCancellation()
                    throw WireFailure.unreachable
                }
            }
        }
        let channel = try await connectToAny(of: await resolve(server.host), server, trust, limit)
        if case .fromTheStart = server.protection { try await channel.secure(within: limit) }
        return channel
    }

    private static func connectToAny(of addresses: [String], _ server: ChannelServer, _ trust: any ServerTrust, _ limit: Duration) async throws -> CheckedChannel {
        try Task.checkCancellation()
        for address in addresses.prefix(8) {
            do { return try await connect(to: address, server, trust, limit) } catch WireFailure.unreachable {}
        }
        throw WireFailure.unreachable
    }

    private static func connect(to address: String, _ server: ChannelServer, _ trust: any ServerTrust, _ limit: Duration) async throws -> CheckedChannel {
        let context = Context(server: server, trust: trust, address: address, session: Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }))
        let channel = CheckedChannel(context, pinned: nil, socket: try Socket(for: address))
        try await channel.run { try $0.socket.connect(to: address, port: server.port, within: limit) }
        return channel
    }

    /// A second channel, to another port of the same address. When this one is encrypted, nothing can be sent or read on the
    /// second before `secure`.
    package func companion(port: Int, within limit: Duration) async throws -> CheckedChannel {
        guard (1...65_535).contains(port) else { throw WireFailure.elsewhere }
        let accepted = try await run { $0.accepted }
        guard isPlain || accepted != nil else { throw WireFailure.clearText }
        let channel = CheckedChannel(context, pinned: accepted, socket: try Socket(for: context.address))
        try await channel.run { [address = context.address] in try $0.socket.connect(to: address, port: port, within: limit) }
        return channel
    }

    /// Whether `secure` is still due, or done
    package var isEncrypted: Bool { !isPlain }
    private var isPlain: Bool { if case .none = context.server.protection { true } else { false } }

    // MARK: Encryption

    /// Begins TLS. The time the user takes to look at a certificate does not count.
    package func secure(within limit: Duration) async throws {
        try await run {
            guard !$0.isPlain, $0.secure == nil else { throw WireFailure.closed }
            // Text that came before the encryption was not from the server for certain, and would pass for its first encrypted answer
            guard $0.buffer.isEmpty else { throw WireFailure.malformed }
            let layer: any SecureLayer.Type = SecureTransport.self
            $0.secure = try layer.init(over: $0.socket, host: $0.context.server.host, session: $0.context.session)
        }
        var certificate: SecTrust?
        while true {
            let step = try await run { try $0.secure?.handshake(within: limit) }
            switch step {
            case .certificate(let shown)?:
                guard certificate == nil else { throw WireFailure.untrusted }
                certificate = shown
                try await check(shown)
            case .done?:
                return try await run { channel in
                    if channel.accepted == nil {
                        // Resumed, so no certificate was shown: the keys of the session prove that it is the same server.
                        // A first channel has no session to resume.
                        guard let pinned = channel.pinned else { throw WireFailure.untrusted }
                        channel.accepted = pinned
                    }
                }
            case nil: throw WireFailure.closed
            }
        }
    }

    private func check(_ certificate: SecTrust) async throws {
        let shown = Certificate(trust: certificate)
        guard let leaf = shown.leaf else { throw WireFailure.untrusted }
        let sha256 = Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
        if let pinned {
            guard sha256 == pinned else { throw WireFailure.untrusted }
        } else if !(await isTrustedByTheSystem(shown)) {
            let server = context.server
            let label = UntrustedText.display(String((SecCertificateCopySubjectSummary(leaf) as String? ?? "").prefix(200)))
            let identity = ServerIdentity(kind: .tlsCertificate, host: server.name, port: server.port, label: label, sha256: sha256)
            guard await context.trust.isTrusted(identity, for: server.connection) else { throw WireFailure.untrusted }
        }
        try await run { $0.accepted = sha256 }
    }

    /// macOS may have to ask a certificate authority, which blocks
    private func isTrustedByTheSystem(_ certificate: Certificate) async -> Bool {
        await withCheckedContinuation { wake in
            DispatchQueue.global(qos: .userInitiated).async { [host = context.server.host] in
                let policy = SecPolicyCreateSSL(true, host as CFString)
                wake.resume(returning: SecTrustSetPolicies(certificate.trust, policy) == errSecSuccess && SecTrustEvaluateWithError(certificate.trust, nil))
            }
        }
    }

    // MARK: Bytes

    /// Returns when the system has taken all of them
    package func send(_ data: Data, within limit: Duration) async throws {
        try await run { channel in
            if let secure = channel.secure, channel.accepted != nil { return try secure.send(data, within: limit) }
            switch channel.context.server.protection {
            case .none: break
            case .after(let request) where channel.pinned == nil && channel.secure == nil && data == Data((request + "\r\n").utf8): break
            case .after, .fromTheStart: throw WireFailure.clearText
            }
            try channel.socket.send(data, within: limit)
        }
    }

    /// The next bytes, or nil at the end
    package func receive(upTo count: Int, within limit: Duration) async throws -> Data? {
        try await run { channel in
            guard try channel.fill(within: limit) else { return nil }
            let part = Data(channel.buffer.prefix(count))
            channel.buffer = part.count == channel.buffer.count ? Data() : Data(channel.buffer.dropFirst(count))
            return part
        }
    }

    /// The next line without its end, or nil when the other side closed. `.tooLong` above the limit.
    package func receiveLine(atMost longest: Int, within limit: Duration) async throws -> Data? {
        try await run { channel in
            let start = SuspendingClock.now
            var searched = 0
            while true {
                if let end = channel.buffer.dropFirst(searched).firstIndex(of: UInt8(ascii: "\n")) {
                    let length = end - channel.buffer.startIndex
                    guard length <= longest else { throw WireFailure.tooLong }
                    var line = Data(channel.buffer.prefix(length))
                    if line.last == UInt8(ascii: "\r") { line.removeLast() }
                    channel.buffer = Data(channel.buffer.dropFirst(length + 1))
                    return line
                }
                searched = channel.buffer.count
                guard searched <= longest else { throw WireFailure.tooLong }
                // For the whole line: a byte now and then does not buy more time
                let left = limit - (SuspendingClock.now - start)
                guard left > .zero else { throw WireFailure.silent }
                guard try channel.fill(within: left, evenIfNotEmpty: true) else {
                    guard channel.buffer.isEmpty else { throw WireFailure.broken }
                    return nil
                }
            }
        }
    }

    /// On the queue. False at the end.
    private func fill(within limit: Duration, evenIfNotEmpty: Bool = false) throws -> Bool {
        if !buffer.isEmpty, !evenIfNotEmpty { return true }
        guard !isAtEnd else { return false }
        let part: Data?
        if let secure, accepted != nil {
            part = try secure.receive(within: limit)
            if part == nil { hasGoodbye = secure.saidGoodbye }
        } else {
            switch context.server.protection {
            case .none: part = try socket.receive(within: limit)
            case .after where pinned == nil && secure == nil: part = try socket.receive(within: limit)
            case .after, .fromTheStart: throw WireFailure.clearText
            }
        }
        guard let part else {
            isAtEnd = true
            return false
        }
        buffer += part
        return true
    }

    /// Whether the end that was read is one the server meant. Encrypted, anyone on the way can close the connection, but only the
    /// server can say goodbye. Without encryption nothing tells the two apart.
    package func endWasMeant() async throws -> Bool { try await run { $0.isAtEnd && ($0.isPlain || $0.hasGoodbye) } }

    /// Whether nothing came that was not read, and the server has not closed. To be asked before something is sent.
    package func isQuiet() async -> Bool { (try? await run { $0.buffer.isEmpty && !$0.isAtEnd && $0.socket.isQuiet }) ?? false }

    /// No more bytes from this side. The other one can still send.
    package func finish(within limit: Duration) async throws {
        try await run {
            try $0.secure?.finish(within: limit)
            try $0.socket.finish()
        }
    }

    /// At once, from anywhere. A call that waits ends with `.closed`.
    package func close() { socket.close() }

    /// A cancelled task closes the channel: what was sent or read of it is then unknown
    private func run<T>(_ work: @escaping @Sendable (CheckedChannel) throws -> T) async throws -> T {
        try Task.checkCancellation()
        let result: Result<Moved<T>, any Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { wake in queue.async { wake.resume(returning: Result { Moved(value: try work(self)) }) } }
        } onCancel: {
            close()
        }
        do { return try result.get().value } catch WireFailure.closed where Task.isCancelled { throw CancellationError() }
    }
}

/// Handed over from the queue to the caller, and used by one of them at a time
private struct Moved<T>: @unchecked Sendable { let value: T }

// MARK: - The socket

/// Bytes over TCP. The calls block their thread for as long as they are allowed to, and end when it is closed.
final class Socket: @unchecked Sendable {
    private let descriptor: Descriptor
    /// Written to when the socket closes, which wakes a call that waits
    private let alarm: (listen: Descriptor, ring: Descriptor)
    private let lock = NSLock()
    private var isClosed = false

    private final class Descriptor: Sendable {
        let number: Int32
        init(_ number: Int32) { self.number = number }
        deinit { Darwin.close(number) }
    }

    private static let chunk = 1 << 16
    private let family: Int32

    init(for address: String) throws {
        family = address.contains(":") ? AF_INET6 : AF_INET
        var pair: [Int32] = [0, 0]
        guard pipe(&pair) == 0 else { throw WireFailure.unreachable }
        alarm = (Descriptor(pair[0]), Descriptor(pair[1]))
        let number = Darwin.socket(family, SOCK_STREAM, 0)
        guard number >= 0 else { throw WireFailure.unreachable }
        descriptor = Descriptor(number)
        for number in pair + [number] { _ = fcntl(number, F_SETFD, FD_CLOEXEC) }
        var on: Int32 = 1
        setsockopt(number, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(number, SOL_SOCKET, SO_KEEPALIVE, &on, 4)
        setsockopt(number, IPPROTO_TCP, TCP_NODELAY, &on, 4)
        _ = fcntl(number, F_SETFL, O_NONBLOCK)
    }

    /// Only to an address, so that nothing is looked up a second time
    func connect(to address: String, port: Int, within limit: Duration) throws {
        var hints = addrinfo(), first: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = family
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        guard getaddrinfo(address, String(port), &hints, &first) == 0, let first else { throw WireFailure.unreachable }
        defer { freeaddrinfo(first) }
        try checkOpen()
        if Darwin.connect(descriptor.number, first.pointee.ai_addr, first.pointee.ai_addrlen) != 0 {
            guard errno == EINPROGRESS || errno == EINTR else { throw WireFailure.unreachable }
            do { try wait(for: POLLOUT, until: .now + limit) } catch WireFailure.silent { throw WireFailure.unreachable }
            var error: Int32 = 0, size = socklen_t(4)
            guard getsockopt(descriptor.number, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw WireFailure.unreachable }
        }
    }

    func close() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            var byte: UInt8 = 0
            _ = Darwin.write(alarm.ring.number, &byte, 1)
            // The number itself is given back when nobody can use it any more
            shutdown(descriptor.number, SHUT_RDWR)
        }
    }

    private func checkOpen() throws { if lock.withLock({ isClosed }) { throw WireFailure.closed } }

    /// Of a clock that stops while the Mac sleeps, or every wait would have ended on waking
    private func wait(for events: Int32, until deadline: SuspendingClock.Instant) throws {
        while true {
            try checkOpen()
            var polls = [pollfd(fd: descriptor.number, events: Int16(events), revents: 0), pollfd(fd: alarm.listen.number, events: Int16(POLLIN), revents: 0)]
            let left = deadline - .now
            guard left > .zero else { throw WireFailure.silent }
            let count = poll(&polls, 2, Int32(min(left / .milliseconds(1), 60_000).rounded(.up)))
            if count < 0, errno != EINTR { throw WireFailure.broken }
            try checkOpen()
            if count > 0, polls[0].revents != 0 { return }
        }
    }

    /// What there is, or nil when nothing is there yet. Empty at the end.
    func receiveNow(upTo count: Int) throws -> Data? {
        try checkOpen()
        var part = Data(count: count)
        let received = part.withUnsafeMutableBytes { recv(descriptor.number, $0.baseAddress, count, 0) }
        if received >= 0 { return Data(part.prefix(received)) }
        guard errno == EAGAIN || errno == EINTR else {
            try checkOpen()
            throw WireFailure.broken
        }
        return nil
    }

    func receive(within limit: Duration) throws -> Data? {
        let deadline = SuspendingClock.now + limit
        while true {
            if let part = try receiveNow(upTo: Self.chunk) { return part.isEmpty ? nil : part }
            try waitToReceive(until: deadline)
        }
    }

    func waitToReceive(until deadline: SuspendingClock.Instant) throws { try wait(for: POLLIN, until: deadline) }

    /// The limit is for silence: it starts again whenever the other side takes something
    func send(_ data: Data, within limit: Duration) throws {
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                try checkOpen()
                let count = Darwin.send(descriptor.number, bytes.baseAddress! + sent, min(bytes.count - sent, 1 << 18), 0)
                if count > 0 {
                    sent += count
                } else if errno == EAGAIN || errno == EINTR {
                    try wait(for: POLLOUT, until: .now + limit)
                } else {
                    try checkOpen()
                    throw WireFailure.broken
                }
            }
        }
    }

    var isQuiet: Bool {
        var one = pollfd(fd: descriptor.number, events: Int16(POLLIN), revents: 0)
        return !lock.withLock { isClosed } && poll(&one, 1, 0) == 0
    }

    func finish() throws {
        try checkOpen()
        guard shutdown(descriptor.number, SHUT_WR) == 0 else { throw WireFailure.broken }
    }
}

// MARK: - TLS

enum HandshakeStep {
    /// To be accepted before the next call, which goes on
    case certificate(SecTrust)
    case done
}

/// Without this protocol each use would warn that Secure Transport is deprecated, and hide other warnings. Why it is used all the
/// same is said above. All calls come from the queue of the channel.
protocol SecureLayer: AnyObject {
    init(over socket: Socket, host: String, session: Data) throws
    func handshake(within limit: Duration) throws -> HandshakeStep
    func send(_ data: Data, within limit: Duration) throws
    /// nil at the end
    func receive(within limit: Duration) throws -> Data?
    var saidGoodbye: Bool { get }
    func finish(within limit: Duration) throws
}

private final class SecureTransport: SecureLayer {
    private let context: SSLContext
    private let socket: Socket
    private var limit = Duration.zero
    /// Why the socket failed, since an `OSStatus` says less
    private var failure: (any Error)?
    private(set) var saidGoodbye = false
    /// The other side closed. Secure Transport calls that an abort when no goodbye came before.
    private var isEnded = false

    /// Forward secrecy only. The two with CBC are for older servers.
    private static let ciphers: [SSLCipherSuite] = [
        TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384, TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256, TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256,
        TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384, TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256, TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256,
        TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA384, TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA256,
    ].map { SSLCipherSuite($0) }

    @available(macOS, deprecated: 10.15)
    init(over socket: Socket, host: String, session: Data) throws {
        self.socket = socket
        guard let context = SSLCreateContext(nil, .clientSide, .streamType) else { throw WireFailure.notSecure }
        self.context = context
        var results = [
            SSLSetIOFuncs(context, { layer, bytes, count in
                Unmanaged<SecureTransport>.fromOpaque(layer).takeUnretainedValue().read(bytes, count)
            }, { layer, bytes, count in
                Unmanaged<SecureTransport>.fromOpaque(layer).takeUnretainedValue().write(bytes, count)
            }),
            SSLSetConnection(context, Unmanaged.passUnretained(self).toOpaque()),
            SSLSetProtocolVersionMin(context, .tlsProtocol12),
            SSLSetProtocolVersionMax(context, .tlsProtocol12),
            SSLSetEnabledCiphers(context, Self.ciphers, Self.ciphers.count),
            // NSpace looks at the certificate itself, before it sends its half of the keys
            SSLSetSessionOption(context, .breakOnServerAuth, true),
            session.withUnsafeBytes { SSLSetPeerID(context, $0.baseAddress, $0.count) },
        ]
        // An address is no name, and some servers refuse one that is sent as such
        var four = in_addr()
        if !host.contains(":"), inet_pton(AF_INET, host, &four) != 1 { results.append(SSLSetPeerDomainName(context, host, host.utf8.count)) }
        guard results.allSatisfy({ $0 == errSecSuccess }) else { throw WireFailure.notSecure }
    }

    /// What there is. Asking for less than the layer wants is no error: it comes again.
    private func read(_ bytes: UnsafeMutableRawPointer, _ count: UnsafeMutablePointer<Int>) -> OSStatus {
        let wanted = count.pointee
        count.pointee = 0
        do {
            while count.pointee < wanted {
                guard let part = try socket.receiveNow(upTo: wanted - count.pointee) else { return errSSLWouldBlock }
                guard !part.isEmpty else {
                    isEnded = true
                    return errSSLClosedNoNotify
                }
                part.withUnsafeBytes { (bytes + count.pointee).copyMemory(from: $0.baseAddress!, byteCount: part.count) }
                count.pointee += part.count
            }
            return errSecSuccess
        } catch {
            failure = error
            return errSSLClosedAbort
        }
    }

    /// Waits until all is gone. Secure Transport keeps what "would block", and whether it did is hard to tell apart.
    private func write(_ bytes: UnsafeRawPointer, _ count: UnsafeMutablePointer<Int>) -> OSStatus {
        do {
            try socket.send(Data(bytes: bytes, count: count.pointee), within: limit)
            return errSecSuccess
        } catch {
            failure = error
            count.pointee = 0
            return errSSLClosedAbort
        }
    }

    private func reason(_ other: WireFailure) -> any Error { failure ?? other }

    @available(macOS, deprecated: 10.15)
    func handshake(within limit: Duration) throws -> HandshakeStep {
        self.limit = limit
        let deadline = SuspendingClock.now + limit
        while true {
            switch SSLHandshake(context) {
            case errSecSuccess: return .done
            case errSSLWouldBlock: try socket.waitToReceive(until: deadline)
            case errSSLPeerAuthCompleted:
                var trust: SecTrust?
                guard SSLCopyPeerTrust(context, &trust) == errSecSuccess, let trust else { throw WireFailure.untrusted }
                return .certificate(trust)
            case errSSLClosedNoNotify, errSSLClosedGraceful, errSSLClosedAbort: throw reason(.broken)
            default: throw reason(.notSecure)
            }
        }
    }

    @available(macOS, deprecated: 10.15)
    func send(_ data: Data, within limit: Duration) throws {
        self.limit = limit
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                var count = 0
                guard SSLWrite(context, bytes.baseAddress! + sent, bytes.count - sent, &count) == errSecSuccess, count > 0 else { throw reason(.broken) }
                sent += count
            }
        }
    }

    @available(macOS, deprecated: 10.15)
    func receive(within limit: Duration) throws -> Data? {
        self.limit = limit
        let deadline = SuspendingClock.now + limit
        var part = Data(count: 1 << 16)
        while true {
            var count = 0
            let status = part.withUnsafeMutableBytes { SSLRead(context, $0.baseAddress!, $0.count, &count) }
            // Bytes that came with an end or an error count first. The end comes again with the next call.
            if count > 0 { return Data(part.prefix(count)) }
            switch status {
            case errSecSuccess: continue
            case errSSLWouldBlock: try socket.waitToReceive(until: deadline)
            case errSSLClosedGraceful:
                saidGoodbye = true
                return nil
            case errSSLClosedNoNotify where isEnded, errSSLClosedAbort where isEnded: return nil
            default: throw reason(.broken)
            }
        }
    }

    @available(macOS, deprecated: 10.15)
    func finish(within limit: Duration) throws {
        self.limit = limit
        guard SSLClose(context) == errSecSuccess else { throw reason(.broken) }
    }
}
