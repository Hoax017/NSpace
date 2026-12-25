import Connections
import FTP
import NetworkShares
import NSpaceContracts
import S3
import SFTP
import WebDAV

/// Which file system opens which kind of connection. A protocol adds its line to `app` and nothing else in the app changes:
/// Connect, the sidebar, the address field and saved tabs follow. A kind without a line stays disabled, and says why.
struct RemoteProviders: Sendable {
    /// Called once per connection, on the main actor: it must return at once. The provider connects when it is first used,
    /// asks the trust before it sends a secret, and takes secrets from the source only.
    typealias Make = @Sendable (ConnectionProfile, any CredentialSource, any ServerTrust) throws -> any FileSystemProvider

    static let app = RemoteProviders([
        (.sftp, { SFTPFileSystem(profile: $0, credentials: $1, trust: $2) }),
        (.ftp, { try FTP(profile: $0, credentials: $1, trust: $2) }),
        (.ftps, { try FTP(profile: $0, credentials: $1, trust: $2) }),
        (.s3, { try S3(profile: $0, credentials: $1, trust: $2) }),
        (.webdav, { try WebDAV(profile: $0, credentials: $1, trust: $2) }),
    ], shares: NetworkShares())

    /// SMB has no provider: macOS mounts the share, whose files are then on this Mac. See `ConnectionCenter+Shares.swift`.
    let shares: NetworkShares?
    private let makers: [ConnectionKind: Make]

    init(_ makers: [(ConnectionKind, Make)], shares: NetworkShares? = nil) {
        self.makers = Dictionary(uniqueKeysWithValues: makers)
        self.shares = shares
    }

    subscript(kind: ConnectionKind) -> Make? { makers[kind] }

    /// Why a connection of this kind cannot be opened, or nil when it can
    func refusal(of kind: ConnectionKind) -> String? {
        makers[kind] == nil && (kind != .smb || shares == nil) ? L10n.f("connections.connect.unavailable", ConnectionText.kind(kind)) : nil
    }
}
