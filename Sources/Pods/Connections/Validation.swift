import Foundation
import NSpaceContracts

// Private concern: which values are safe to keep and to hand to a protocol later. A control character could smuggle a second
// FTP command, a leading dash an option for ssh, and a pasted URL a password that would end up in the connections file.

extension SavedConnection {
    /// Every reason this connection cannot be saved, in form order. Empty = it can.
    public var problems: [ConnectionProblem] {
        var found: [ConnectionProblem] = []
        func check(_ failed: Bool, _ problem: ConnectionProblem) { if failed { found.append(problem) } }

        let blankName = name.allSatisfy(\.isWhitespace)
        check(blankName, .nameMissing)
        check(!blankName && name.hasControlCharacter, .nameInvalid)

        let hostIsOptional = kind == .s3
        check(host.isEmpty && !hostIsOptional, .hostMissing)
        check(!host.isEmpty && !Self.isHost(host), .hostInvalid)
        if let port { check(!(1...65_535).contains(port), .portInvalid) }

        check(user.isEmpty && kind == .sftp, .userMissing)
        // "name:password" is how a password gets pasted into a user field
        check(user.hasControlCharacter || user.hasPrefix("-") || user.contains(":"), .userInvalid)
        check(!Self.isPath(initialPath, kind: kind), .pathInvalid)

        switch options {
        case .sftp(let sftp) where sftp.authentication == .key:
            check(sftp.identityPath.isEmpty, .identityMissing)
            check(!sftp.identityPath.isEmpty && !Self.isLocalPath(sftp.identityPath), .identityInvalid)
        case .smb(let smb):
            check(smb.share.isEmpty, .shareMissing)
            check(smb.share.hasControlCharacter || smb.share.contains { "/\\:".contains($0) }, .shareInvalid)
            check(smb.domain.hasControlCharacter || smb.domain.contains { "/\\:@".contains($0) }, .domainInvalid)
        case .s3(let s3):
            check(s3.region.isEmpty && host.isEmpty, .regionMissing)
            check(!Self.isSlug(s3.region, extra: "-"), .regionInvalid)
            check(!Self.isSlug(s3.bucket, extra: "-._"), .bucketInvalid)
        case .sftp, .ftp, .ftps, .webdav:
            break
        }
        return found
    }

    private static func isHost(_ host: String) -> Bool {
        if host.contains(":") {
            // An IPv6 address, with an interface after % for a link-local one
            let parts = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            var address = in6_addr()
            guard inet_pton(AF_INET6, String(parts[0]), &address) == 1 else { return false }
            return parts.count == 1 || (!parts[1].isEmpty && isSlug(String(parts[1]), extra: ""))
        }
        guard host.utf8.count <= 253, !host.hasPrefix("-"), !host.hasPrefix(".") else { return false }
        // Letters of any script: a provider converts international names
        return host.unicodeScalars.allSatisfy { $0.properties.isAlphabetic || $0.properties.generalCategory == .nonspacingMark
            || ("0"..."9").contains($0) || $0 == "-" || $0 == "." || $0 == "_" }
    }

    private static func isPath(_ path: String, kind: ConnectionKind) -> Bool {
        guard !path.isEmpty else { return true }
        guard !path.hasControlCharacter else { return false }
        return switch kind {
        case .s3: !path.contains("?")
        // A share link's query can hold a token
        case .webdav: path.hasPrefix("/") && !path.contains("?")
        case .sftp: path.hasPrefix("/") || path == "~" || path.hasPrefix("~/")
        case .ftp, .ftps, .smb: path.hasPrefix("/")
        }
    }

    /// Also what keeps the text of a key from being saved as its path
    private static func isLocalPath(_ path: String) -> Bool {
        !path.hasControlCharacter && (path.hasPrefix("/") || path.hasPrefix("~/")) && path.utf8.count < 1024
    }

    private static func isSlug(_ text: String, extra: String) -> Bool {
        text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }
    }
}

extension String {
    var hasControlCharacter: Bool {
        unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .lineSeparator
            || $0.properties.generalCategory == .paragraphSeparator }
    }
}

extension ServerIdentity {
    /// The SHA-256 as people compare it: base64 without padding for a host key, as ssh prints it, and hex pairs for a certificate
    public var fingerprint: String {
        switch kind {
        case .sshHostKey: "SHA256:" + sha256.base64EncodedString().replacingOccurrences(of: "=", with: "")
        case .tlsCertificate: sha256.map { String(format: "%02X", $0) }.joined(separator: ":")
        }
    }

    public var endpoint: ServerEndpoint { ServerEndpoint(host: host, port: port) }
}

// MARK: - File format

extension SavedConnection: Codable {
    private enum Key: String, CodingKey { case id, name, folderID, host, port, user, initialPath, kind, options }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: Key.self)
        let options: ConnectionOptions = switch try box.decode(ConnectionKind.self, forKey: .kind) {
        case .sftp: .sftp(try box.decode(SFTPOptions.self, forKey: .options))
        case .ftp: .ftp(try box.decode(FTPOptions.self, forKey: .options))
        case .ftps: .ftps(try box.decode(FTPSOptions.self, forKey: .options))
        case .webdav: .webdav(try box.decode(WebDAVOptions.self, forKey: .options))
        case .smb: .smb(try box.decode(SMBOptions.self, forKey: .options))
        case .s3: .s3(try box.decode(S3Options.self, forKey: .options))
        }
        self.init(id: try box.decode(ConnectionID.self, forKey: .id),
                  name: try box.decode(String.self, forKey: .name),
                  folderID: try box.decodeIfPresent(UUID.self, forKey: .folderID),
                  host: try box.decode(String.self, forKey: .host),
                  port: try box.decodeIfPresent(Int.self, forKey: .port),
                  user: try box.decode(String.self, forKey: .user),
                  initialPath: try box.decode(String.self, forKey: .initialPath),
                  options: options)
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.container(keyedBy: Key.self)
        try box.encode(id, forKey: .id)
        try box.encode(name, forKey: .name)
        try box.encodeIfPresent(folderID, forKey: .folderID)
        try box.encode(host, forKey: .host)
        try box.encodeIfPresent(port, forKey: .port)
        try box.encode(user, forKey: .user)
        try box.encode(initialPath, forKey: .initialPath)
        try box.encode(kind, forKey: .kind)
        switch options {
        case .sftp(let options): try box.encode(options, forKey: .options)
        case .ftp(let options): try box.encode(options, forKey: .options)
        case .ftps(let options): try box.encode(options, forKey: .options)
        case .webdav(let options): try box.encode(options, forKey: .options)
        case .smb(let options): try box.encode(options, forKey: .options)
        case .s3(let options): try box.encode(options, forKey: .options)
        }
    }
}
