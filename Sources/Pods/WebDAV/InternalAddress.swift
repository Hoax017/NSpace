import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: from a location to the address of a request, and from the address in an answer back to a name.
// Requests are only ever built here, from the connection's own origin and checked names. An address that a server sends is
// read for the name in it and is never contacted.

struct Address: Sendable {
    let connection: ConnectionID
    let isSecure: Bool
    /// As it is written in a URL: lowercase, without the brackets of an IPv6 address
    let host: String
    let port: Int
    /// As the connection has it, for the user: `host` can be another spelling
    let name: String
    /// "https://example.com:8443", without a path
    let origin: String
    /// The names of the folder that is the root of the connection
    let base: [RemoteName]

    init(_ profile: ConnectionProfile) throws {
        connection = profile.id
        name = profile.host
        isSecure = profile.options["tls"] != "false"
        // A host that could end the authority, or hold a second one, would send the password to somebody else
        guard !profile.host.isEmpty, profile.host.unicodeScalars.allSatisfy({ !"/\\@?#[] \"<>".unicodeScalars.contains($0) && $0.value > 32 && $0.value != 127 })
        else { throw FileSystemError(.invalidRequest) }
        let isIPv6 = profile.host.contains(":")
        let written = isIPv6 ? "[\(profile.host.replacingOccurrences(of: "%", with: "%25"))]" : profile.host
        let standardPort = isSecure ? 443 : 80
        port = profile.port ?? standardPort
        guard (1...65_535).contains(port) else { throw FileSystemError(.invalidRequest) }
        let text = "\(isSecure ? "https" : "http")://\(written)" + (port == standardPort ? "" : ":\(port)")
        guard let url = URL(string: text), let host = url.host(percentEncoded: true), !host.isEmpty,
              url.user() == nil, url.password() == nil, url.path().isEmpty, (url.port ?? standardPort) == port else {
            throw FileSystemError(.invalidRequest)
        }
        self.host = host.lowercased()
        origin = url.absoluteString
        base = try (profile.options["initialPath"] ?? "").split(separator: "/").map {
            guard let name = RemoteName(String($0)) else { throw FileSystemError(.invalidRequest) }
            return name
        }
    }

    /// For the checks before each request
    var server: WebServer {
        WebServer(connection: connection, name: name, port: port, isSecure: isSecure) { [own = WebServer.plain(host)] in $0 == own }
    }

    // MARK: Out

    func names(of location: RemoteLocation) -> [RemoteName] { base + location.components.map(\.name) }

    /// The path as it goes into the request. Every byte that is not a plain letter, digit or one of -._~ is encoded, once.
    func path(of location: RemoteLocation, asFolder: Bool) -> String {
        let path = names(of: location).map { "/" + Self.encoded($0) }.joined()
        return path.isEmpty ? "/" : path + (asFolder ? "/" : "")
    }

    func text(of location: RemoteLocation, asFolder: Bool) -> String { origin + path(of: location, asFolder: asFolder) }

    static func encoded(_ name: RemoteName) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for byte in name.value.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"):
                result.append(byte)
            default:
                result += [UInt8(ascii: "%"), digits[Int(byte >> 4)], digits[Int(byte & 15)]]
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    // MARK: In

    /// The names in an address from an answer, decoded once. nil when it points to another host, is relative, or holds
    /// anything that is not a plain list of names: an encoded slash, "..", a query, bytes that are not UTF-8.
    ///
    /// http and https, and the port, may differ from ours: a server behind a proxy does not know what the client typed.
    /// It makes no difference, because no request goes there.
    func names(inAddress text: String) -> [RemoteName]? {
        var path = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if !path.hasPrefix("/") {
            let lower = path.prefix(8).lowercased()
            guard let scheme = ["https://", "http://"].first(where: lower.hasPrefix) else { return nil }
            path = path.dropFirst(scheme.count)
            let authority = path.prefix { $0 != "/" }
            guard Self.host(in: authority) == host else { return nil }
            path = path.dropFirst(authority.count)
            if path.isEmpty { path = "/" }
        }
        // Bytes, not characters: "/" followed by a combining accent is one character
        var parts = path.utf8.dropFirst().split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true { parts.removeLast() }
        var names: [RemoteName] = []
        for part in parts {
            guard let name = Self.decoded(part) else { return nil }
            names.append(name)
        }
        return names
    }

    private static func host(in authority: Substring) -> String? {
        guard !authority.contains("@") else { return nil }
        if authority.first == "[" { return authority.firstIndex(of: "]").map { authority[authority.index(after: authority.startIndex)..<$0].lowercased() } }
        return authority.prefix { $0 != ":" }.lowercased()
    }

    private static func decoded(_ part: Substring.UTF8View) -> RemoteName? {
        var bytes: [UInt8] = []
        var rest = part[...]
        while let byte = rest.popFirst() {
            switch byte {
            case UInt8(ascii: "%"):
                guard let high = rest.popFirst().flatMap(hex), let low = rest.popFirst().flatMap(hex) else { return nil }
                bytes.append(high << 4 | low)
            case UInt8(ascii: "?"), UInt8(ascii: "#"):
                return nil
            default:
                bytes.append(byte)
            }
        }
        return String(validating: bytes, as: UTF8.self).flatMap(RemoteName.init)
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}

extension RemoteName {
    /// Two names a server may take for one. Same folding as `RemoteLocation.overlapKey`.
    func mayEqual(_ other: RemoteName) -> Bool {
        self == other || value.precomposedStringWithCanonicalMapping.lowercased() == other.value.precomposedStringWithCanonicalMapping.lowercased()
    }
}
