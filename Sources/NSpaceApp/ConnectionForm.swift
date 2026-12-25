import Connections
import NSpaceContracts
import Foundation

/// What the connection sheet holds while the user types, free of AppKit. Options of every kind are kept side by side, so that
/// switching the kind and back loses nothing. Secrets stay here only until the sheet closes.
struct ConnectionForm {
    /// Kept when editing, so the saved secrets still belong to it
    let id: ConnectionID
    var kind: ConnectionKind = .sftp
    var name = ""
    var folderID: UUID?
    var host = ""
    var port = ""
    var user = ""
    var initialPath = ""
    var sftp = SFTPOptions()
    var ftp = FTPOptions()
    var ftps = FTPSOptions()
    var webdav = WebDAVOptions()
    var smb = SMBOptions()
    var s3 = S3Options()
    var secrets: [CredentialKind: String] = [:]
    /// Saved secrets the user asked to forget
    var forgotten: Set<CredentialKind> = []

    init(folderID: UUID? = nil) {
        id = ConnectionID()
        self.folderID = folderID
    }

    init(_ connection: SavedConnection) {
        id = connection.id
        kind = connection.kind
        name = connection.name
        folderID = connection.folderID
        host = connection.host
        port = connection.port.map(String.init) ?? ""
        user = connection.user
        initialPath = connection.initialPath
        switch connection.options {
        case .sftp(let options): sftp = options
        case .ftp(let options): ftp = options
        case .ftps(let options): ftps = options
        case .webdav(let options): webdav = options
        case .smb(let options): smb = options
        case .s3(let options): s3 = options
        }
    }

    var options: ConnectionOptions {
        switch kind {
        case .sftp: .sftp(SFTPOptions(authentication: sftp.authentication, identityPath: Self.trimmed(sftp.identityPath)))
        case .ftp: .ftp(ftp)
        case .ftps: .ftps(ftps)
        case .webdav: .webdav(webdav)
        case .smb: .smb(SMBOptions(share: Self.trimmed(smb.share), domain: Self.trimmed(smb.domain), guest: smb.guest))
        case .s3: .s3(S3Options(region: Self.trimmed(s3.region), bucket: Self.trimmed(s3.bucket), pathStyle: s3.pathStyle, usesTLS: s3.usesTLS))
        }
    }

    /// The name falls back to the server's, and an empty port to the usual one
    var connection: SavedConnection {
        let options = options
        let host = Self.trimmed(host), name = Self.trimmed(name)
        return SavedConnection(id: id, name: name.isEmpty ? host : name, folderID: folderID, host: host, port: Int(Self.trimmed(port)),
                               user: Self.trimmed(user), initialPath: Self.trimmed(initialPath), options: options)
    }

    var problems: [ConnectionProblem] {
        var problems = connection.problems
        // Saying that the server is missing is enough
        if problems.contains(.hostMissing) { problems.removeAll { $0 == .nameMissing } }
        let port = Self.trimmed(port)
        if !port.isEmpty, Int(port) == nil { problems.append(.portInvalid) }
        return problems
    }

    /// Only what the user typed or asked to forget. Passwords are taken as typed, spaces included.
    var secretChanges: [CredentialKind: SecretChange] {
        var changes: [CredentialKind: SecretChange] = [:]
        for kind in options.secretKinds {
            if let text = secrets[kind], !text.isEmpty {
                changes[kind] = .set(Secret(text))
            } else if forgotten.contains(kind) {
                changes[kind] = .remove
            }
        }
        return changes
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// What an SSH configuration would add: hosts already saved, and hosts NSpace cannot use, are left out and counted
struct SSHImportPlan: Equatable {
    var new: [SavedConnection] = []
    var known = 0
    var unusable = 0
    var isPartial = false

    init(_ config: SSHConfig, existing: [SavedConnection], localUser: String) {
        func key(_ connection: SavedConnection) -> String {
            "\(connection.kind) \(connection.user) \(connection.host.lowercased()) \(connection.effectivePort)"
        }
        var seen = Set(existing.map(key))
        isPartial = config.isPartial
        for host in config.hosts {
            let connection = host.connection(localUser: localUser)
            if !connection.problems.isEmpty { unusable += 1 }
            else if !seen.insert(key(connection)).inserted { known += 1 }
            else { new.append(connection) }
        }
    }
}

/// Texts about connections
enum ConnectionText {
    /// S3 calls its password and token by other names
    static func secretKey(_ secret: CredentialKind, for kind: ConnectionKind) -> String {
        kind == .s3 ? "connections.secret.s3.\(secret.rawValue)" : "connections.secret.\(secret.rawValue)"
    }

    static func kind(_ kind: ConnectionKind) -> String { L10n.t("connections.kind.\(kind.rawValue)") }

    static func problem(_ problem: ConnectionProblem) -> String { L10n.t("connections.problem.\(problem.rawValue)") }

    /// me@example.com:2222, with the port only when it is not the usual one
    static func address(_ connection: SavedConnection) -> String {
        var host = connection.host
        if host.isEmpty, case .s3(let options) = connection.options { host = options.region }
        if let port = connection.port, port != connection.options.defaultPort {
            host = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        }
        return connection.user.isEmpty ? host : "\(connection.user)@\(host)"
    }

    static func endpoint(host: String, port: Int) -> String { UntrustedText.display(host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)") }

    static func reason(_ error: any Error) -> String {
        guard let error = error as? ConnectionError else { return error.localizedDescription }
        let why = switch error.reason {
        case .keychainDenied: L10n.t("connections.error.keychainDenied")
        case .keychainLocked: L10n.t("connections.error.keychainLocked")
        case .invalid(let problems): problems.map(problem).joined(separator: "\n")
        default: error.localizedDescription
        }
        return error.connectionWasSaved ? L10n.t("connections.error.savedWithoutSecrets") + "\n" + why : why
    }
}
