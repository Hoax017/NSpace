import Foundation
import NSpaceContracts

/// An address the user typed or pasted, such as sftp://me@example.com:2222/srv. Without a protocol it is SFTP.
///
/// A password in it never reaches `connection`: it comes out on its own, so that the app can offer to move it to the Keychain
/// and refuse the address otherwise. An address that could hide one elsewhere is refused.
public struct ConnectionAddress: Sendable {
    /// To complete and check with `problems`: an S3 address has no region, for example
    public let connection: SavedConnection
    public let password: Secret?
    /// The typed text without the password, to put in place of it on the screen
    public let textWithoutPassword: String

    public init(parsing text: String) throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme: String, rest: Substring
        if let mark = text.range(of: "://") {
            scheme = text[..<mark.lowerBound].lowercased()
            rest = text[mark.upperBound...]
        } else {
            scheme = "sftp"
            rest = text[...]
        }
        let authority = rest.prefix { !"/?#".contains($0) }
        let tail = rest.dropFirst(authority.count)
        // A share link's query can hold a token. An @ further on means a password with a / in it, cut in two.
        guard !tail.contains(where: { "?#@".contains($0) }) else { throw Self.unusable }

        let at = authority.lastIndex(of: "@")
        let login = (at.map { authority[..<$0] } ?? "").split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let user = try Self.decoded(login.first ?? "")
        let secret = login.count > 1 ? try Self.decoded(login[1]) : ""
        password = secret.isEmpty ? nil : Secret(secret)
        textWithoutPassword = login.count > 1 ? "\(scheme)://\(login[0])@\(authority[authority.index(after: at!)...])\(tail)" : text

        let (host, port) = try Self.server(at.map { authority[authority.index(after: $0)...] } ?? authority)
        var path = try Self.decoded(tail)
        let options: ConnectionOptions
        var server = host
        switch scheme {
        case "sftp", "ssh":
            options = .sftp(SFTPOptions())
            if path == "/~" || path.hasPrefix("/~/") { path.removeFirst() }
        case "ftp": options = .ftp(FTPOptions())
        case "ftps": options = .ftps(FTPSOptions(implicit: true))
        case "ftpes": options = .ftps(FTPSOptions())
        case "https", "davs", "webdavs": options = .webdav(WebDAVOptions())
        case "http", "dav", "webdav": options = .webdav(WebDAVOptions(usesTLS: false))
        case "smb":
            let parts = path.split(separator: "/", maxSplits: 1)
            options = .smb(SMBOptions(share: parts.first.map(String.init) ?? ""))
            path = parts.count > 1 ? "/" + parts[1] : parts.count == 1 && path.hasSuffix("/") ? "/" : ""
        case "s3":
            options = .s3(S3Options(bucket: host))
            server = ""
        default: throw Self.unusable
        }
        connection = SavedConnection(name: host, host: server, port: port, user: user, initialPath: path, options: options)
    }

    /// Whether a saved connection is what the address means. An address without a user means any of them.
    public func isMet(by saved: SavedConnection) -> Bool {
        guard connection.kind == saved.kind, connection.user.isEmpty || connection.user == saved.user else { return false }
        if case .s3(let wanted) = connection.options, case .s3(let has) = saved.options {
            return has.bucket.isEmpty || has.bucket == wanted.bucket
        }
        if case .smb(let wanted) = connection.options, case .smb(let has) = saved.options,
           !has.share.isEmpty, wanted.share.lowercased() != has.share.lowercased() { return false }
        // Another part of the same web server is another place, which this connection cannot reach
        let typed = connection.initialPath.split(separator: "/").map(String.init)
        guard typed.isEmpty || typed.starts(with: saved.rootNames) else { return false }
        return connection.isEncrypted == saved.isEncrypted
            && ServerEndpoint(host: connection.host, port: connection.effectivePort) == ServerEndpoint(host: saved.host, port: saved.effectivePort)
    }

    /// The path of the address on a connection that meets it. nil when the address has none.
    public func path(on saved: SavedConnection) -> String? {
        if case .s3(let wanted) = connection.options, case .s3(let has) = saved.options, has.bucket.isEmpty {
            return "/" + wanted.bucket + connection.initialPath
        }
        // A connection to all shares of a server has the share as the first part of a path, like a bucket
        if case .smb(let wanted) = connection.options, case .smb(let has) = saved.options, has.share.isEmpty, !wanted.share.isEmpty {
            return "/" + wanted.share + connection.initialPath
        }
        let root = saved.rootNames
        guard !root.isEmpty else { return connection.initialPath.isEmpty ? nil : connection.initialPath }
        let typed = connection.initialPath.split(separator: "/")
        return typed.isEmpty ? nil : "/" + typed.dropFirst(root.count).joined(separator: "/")
    }

    /// The address of a place, to copy: neither the account nor a secret is in it, and `init(parsing:)` reads it back.
    /// nil for the list of buckets of S3, which has no address.
    public static func text(of place: RemoteLocation, on saved: SavedConnection) -> String? {
        var names = saved.rootNames + place.components.map(\.name.value)
        var host = saved.host
        let scheme: String
        switch saved.options {
        case .sftp: scheme = "sftp"
        case .ftp: scheme = "ftp"
        case .ftps(let ftps): scheme = ftps.implicit ? "ftps" : "ftpes"
        case .webdav(let webdav): scheme = webdav.usesTLS ? "https" : "http"
        case .smb(let smb):
            scheme = "smb"
            if !smb.share.isEmpty { names.insert(smb.share, at: 0) }
        case .s3(let s3):
            scheme = "s3"
            host = s3.bucket
            if host.isEmpty {
                guard !names.isEmpty else { return nil }
                host = names.removeFirst()
            }
        }
        var server = host.contains(":") ? "[\(host.replacingOccurrences(of: "%", with: "%25"))]" : encoded(host)
        if saved.kind != .s3, let port = saved.port, port != saved.options.defaultPort { server += ":\(port)" }
        // The root of a share ends with a slash: without it, the address would mean the place where the connection starts
        return "\(scheme)://\(server)/" + names.map(encoded).joined(separator: "/") + (saved.kind == .smb && place.isRoot ? "/" : "")
    }

    /// Everything but letters, digits and "-._~", so that no name can pass for another part of the address
    private static func encoded(_ text: String) -> String {
        text.utf8.map { byte in
            let isPlain = switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "~"): true
            default: false
            }
            return isPlain ? String(UnicodeScalar(byte)) : String(format: "%%%02X", byte)
        }.joined()
    }

    private static func server(_ text: Substring) throws -> (host: String, port: Int?) {
        var host = text, port: Substring?
        if text.first == "[" {
            guard let end = text.firstIndex(of: "]") else { throw unusable }
            host = text[text.index(after: text.startIndex)..<end]
            let after = text[text.index(after: end)...]
            guard after.isEmpty || after.first == ":" else { throw unusable }
            port = after.isEmpty ? nil : after.dropFirst()
        } else if let colon = text.firstIndex(of: ":") {
            host = text[..<colon]
            port = text[text.index(after: colon)...]
        }
        guard !host.isEmpty else { throw unusable }
        guard let port, !port.isEmpty else { return (try decoded(host), nil) }
        guard let number = Int(port), (1...65_535).contains(number) else { throw unusable }
        return (try decoded(host), number)
    }

    private static func decoded(_ text: Substring) throws -> String {
        guard let plain = String(text).removingPercentEncoding else { throw unusable }
        return plain
    }

    /// Quotes nothing: what could not be read may hold a password
    private static var unusable: ConnectionError {
        ConnectionError(.invalid([.hostInvalid]), "This address cannot be used.", class: .logic)
    }
}
