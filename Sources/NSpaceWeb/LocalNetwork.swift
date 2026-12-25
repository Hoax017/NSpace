import Darwin
import Foundation

/// Which servers count as local, where plain http needs no question. When in doubt a server is not local.
///
/// A name alone proves nothing: whoever answers the look-up decides where it leads. So a name has to be one that no public server
/// can have, *and* every address it leads to has to be local, *and* the request then goes to one of these addresses and not to the
/// name, or a second look-up could give another answer. A public name with a private address does not count: on a strange network
/// that is how a server in between would get a password without a question.
public enum LocalNetwork {
    /// The names only this Mac or its network gives out: "localhost" and what is below it (RFC 6761), and those of Bonjour
    public static func isLocalName(_ host: String) -> Bool {
        let name = bare(host)
        return name == "localhost" || name.hasSuffix(".localhost") || name.hasSuffix(".local") && name.count > ".local".count
    }

    /// Whether the text is itself a local address, written in the usual way. Shorthands such as "10.1" or "0x0a000001" are not:
    /// two programs can read them differently.
    public static func isLocalAddress(_ text: String) -> Bool {
        let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        var four = in_addr(), six = in6_addr()
        if parts.count == 1, inet_pton(AF_INET, text, &four) == 1 {
            // "010.0.0.1" is 10.0.0.1 to inet_pton, and 8.0.0.1 to getaddrinfo
            var usual = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &four, &usual, socklen_t(usual.count)) != nil, strcmp(usual, text) == 0 else { return false }
            return withUnsafeBytes(of: &four) { isLocal(ipv4: Array($0)) }
        }
        guard inet_pton(AF_INET6, String(parts[0]), &six) == 1 else { return false }
        return withUnsafeBytes(of: &six) { isLocal(ipv6: Array($0)) }
    }

    private static func isLocal(ipv4 b: [UInt8]) -> Bool {
        b[0] == 127 || b[0] == 10 || b[0] == 172 && (16...31).contains(b[1]) || b[0] == 192 && b[1] == 168 || b[0] == 169 && b[1] == 254
    }

    /// Loopback, fe80::/10 and fc00::/7. An IPv4 address in disguise (::ffff:10.0.0.1, 64:ff9b::/96) is none of these.
    private static func isLocal(ipv6 b: [UInt8]) -> Bool {
        b[0] == 0xFE && b[1] & 0xC0 == 0x80 || b[0] & 0xFE == 0xFC || b.dropLast().allSatisfy { $0 == 0 } && b[15] == 1
    }

    static func bare(_ host: String) -> String {
        let name = host.lowercased()
        return name.hasSuffix(".") ? String(name.dropLast()) : name
    }

    /// Where a request without encryption may go
    enum Way: Equatable, Sendable {
        /// To this address, whatever the name leads to later
        case direct(String)
        /// Only if the user agrees
        case ask
        case nowhere
    }

    /// Every address a name leads to. Empty when it leads nowhere.
    typealias Resolve = @Sendable (String) async -> [String]

    static func way(to host: String, avoiding failed: Set<String> = [], resolve: Resolve = addresses) async -> Way {
        if isLocalAddress(host) { return .direct(host) }
        guard isLocalName(host) else { return .ask }
        let found = await resolve(host)
        guard !found.isEmpty else { return .nowhere }
        guard found.allSatisfy(isLocalAddress) else { return .ask }
        // IPv4 first, and an address that did not answer last
        let sorted = found.filter { !$0.contains(":") } + found.filter { $0.contains(":") }
        return .direct(sorted.first { !failed.contains($0) } ?? sorted[0])
    }

    /// Asks macOS. A look-up cannot be stopped, so a cancelled task does not wait for its end.
    static let addresses: Resolve = { host in
        let answer = Once<[String]>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { wake in
                answer.wait(wake)
                DispatchQueue.global(qos: .userInitiated).async { answer.give(lookUp(host)) }
            }
        } onCancel: {
            answer.give([])
        }
    }

    private static func lookUp(_ host: String) -> [String] {
        var hints = addrinfo(), first: UnsafeMutablePointer<addrinfo>?
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host, nil, &hints, &first) == 0 else { return [] }
        defer { freeaddrinfo(first) }
        var found: [String] = []
        for entry in sequence(first: first, next: { $0?.pointee.ai_next }) {
            guard let entry else { break }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(entry.pointee.ai_addr, entry.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else {
                return []       // An address that cannot be read could be any
            }
            let address = String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if !found.contains(address) { found.append(address) }
        }
        return found
    }
}

/// The first answer counts
private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var wake: CheckedContinuation<Value, Never>?
    private var value: Value?

    func wait(_ wake: CheckedContinuation<Value, Never>) {
        let known = lock.withLock {
            if value == nil { self.wake = wake }
            return value
        }
        if let known { wake.resume(returning: known) }
    }

    func give(_ new: Value) {
        let waiting = lock.withLock {
            guard value == nil else { return nil as CheckedContinuation<Value, Never>? }
            value = new
            defer { wake = nil }
            return wake
        }
        waiting?.resume(returning: new)
    }
}
