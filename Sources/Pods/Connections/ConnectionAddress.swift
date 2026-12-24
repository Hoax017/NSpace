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
            path = parts.count > 1 ? "/" + parts[1] : ""
        case "s3":
            options = .s3(S3Options(bucket: host))
            server = ""
        default: throw Self.unusable
        }
        connection = SavedConnection(name: host, host: server, port: port, user: user, initialPath: path, options: options)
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
