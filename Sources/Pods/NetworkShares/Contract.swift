import Foundation
import NSpaceContracts

// NetworkShares pod's sole public contract surface (Axiom 3): SMB shares, which macOS mounts and NSpace only asks for.
// There is no SMB code here. A mounted share is a folder of this Mac. Decisions: docs/design/virtual-file-system.md, 4.5.

/// Which share, on which server, for whom. Only this reaches macOS, and its address is always smb:// and never holds an account.
public struct ShareTarget: Sendable, Hashable {
    public enum Account: Sendable, Hashable {
        /// Only because the user chose it
        case guest
        /// `domain` is empty for none
        case user(String, domain: String)
        /// macOS asks for the name and the password in its own dialog
        case ask
    }

    public let host: String
    public let port: Int?
    /// Empty: macOS shows the shares of the server in its own dialog
    public let share: String
    public let account: Account
    public let url: URL

    /// nil when this cannot be an address
    public init?(host: String, port: Int? = nil, share: String = "", account: Account) {
        guard !host.isEmpty, !share.utf8.contains(where: { $0 == UInt8(ascii: "/") || $0 == 0 }), share != ".", share != ".." else { return nil }
        let server = (host.contains(":") ? "[\(host.replacingOccurrences(of: "%", with: "%25"))]" : Self.encoded(host)) + (port.map { ":\($0)" } ?? "")
        guard let url = URL(string: "smb://\(server)/\(Self.encoded(share))"),
              url.scheme == "smb", url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        self.host = host
        self.port = port
        self.share = share
        self.account = account
        self.url = url
    }

    /// Everything but letters, digits and "-._~", so that no name can pass for another part of the address
    private static func encoded(_ text: String) -> String {
        var plain = CharacterSet(charactersIn: "a"..."z")
        plain.formUnion(CharacterSet(charactersIn: "A"..."Z"))
        plain.formUnion(CharacterSet(charactersIn: "0"..."9"))
        plain.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: plain) ?? ""
    }
}

/// One entry of macOS's table of mounted volumes. Reading the table asks no server and no disk, so it cannot hang.
public struct Mount: Sendable, Hashable {
    public let path: String
    /// "apfs", "smbfs"
    public let type: String
    /// What is mounted, for example "//me@server/share"
    public let source: String
    /// Not on this Mac: anything that touches a file on it can wait for a server
    public let isNetwork: Bool
    /// Free bytes when macOS last heard of them
    public let available: Int64

    public init(path: String, type: String, source: String, isNetwork: Bool, available: Int64 = 0) {
        self.path = path
        self.type = type
        self.source = source
        self.isNetwork = isNetwork
        self.available = available
    }

    /// By the text of the path alone
    public func holds(_ other: String) -> Bool { other == path || other.hasPrefix(path.hasSuffix("/") ? path : path + "/") }

    public static func all() -> [Mount] { readMountTable() }

    /// The network volume a path is on, or nil for one of this Mac. A link that leads to a share is not seen.
    public static func network(at path: String, in table: [Mount] = Mount.all()) -> Mount? {
        table.filter { $0.holds(path) }.max { $0.path.utf8.count < $1.path.utf8.count }.flatMap { $0.isNetwork ? $0 : nil }
    }
}

/// A mounted SMB share, whoever mounted it
public struct MountedShare: Sendable, Hashable {
    public let mountPoint: String
    public let host: String
    public let port: Int?
    public let share: String
    /// Below the share, when only a part of it is mounted
    public let folder: String
    /// nil when macOS does not say
    public let user: String?
    public let domain: String

    /// nil for a volume of another kind
    public init?(_ mount: Mount) {
        guard mount.type == "smbfs", mount.source.hasPrefix("//") else { return nil }
        func plain(_ text: some StringProtocol) -> String { String(text).removingPercentEncoding ?? String(text) }
        let parts = mount.source.dropFirst(2).split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count > 1, !parts[1].isEmpty else { return nil }
        let at = parts[0].lastIndex(of: "@")
        let login = (at.map { parts[0][..<$0] } ?? "").prefix { $0 != ":" }.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        user = login.last.flatMap { $0.isEmpty ? nil : plain($0) }
        domain = login.count > 1 ? plain(login[0]) : ""
        var server = at.map { parts[0][parts[0].index(after: $0)...] } ?? parts[0]
        var port: Int?
        if let colon = server.lastIndex(of: ":"), !server[colon...].contains("]"),
           server.first == "[" || server.firstIndex(of: ":") == colon, let number = Int(server[server.index(after: colon)...]) {
            port = number
            server = server[..<colon]
        }
        if server.first == "[", server.last == "]" { server = server.dropFirst().dropLast() }
        mountPoint = mount.path
        host = plain(server)
        self.port = port
        share = plain(parts[1])
        folder = parts.count > 2 ? plain(parts[2]) : ""
    }

    public var isGuest: Bool { user?.uppercased() == "GUEST" }

    /// Whether this is the share meant, for the account meant
    public enum Fit: Sendable, Equatable { case no, yes, otherAccount }

    /// By name: whether two names lead to one server is not looked up. macOS notices that by itself when it mounts.
    public func fit(_ target: ShareTarget) -> Fit {
        guard folder.isEmpty, share.lowercased() == target.share.lowercased() else { return .no }
        return serverFit(target)
    }

    /// The same without the share
    public func serverFit(_ target: ShareTarget) -> Fit {
        guard Self.plainHost(host) == Self.plainHost(target.host), port ?? 445 == target.port ?? 445 else { return .no }
        guard let user else { return .yes }
        switch target.account {
        case .ask: return .yes
        case .guest: return isGuest ? .yes : .otherAccount
        case .user(let name, let wanted):
            let isSameDomain = wanted.isEmpty || domain.isEmpty || wanted.lowercased() == domain.lowercased()
            return user.lowercased() == name.lowercased() && isSameDomain ? .yes : .otherAccount
        }
    }

    /// The Finder mounts a server it found on the network as "nas._smb._tcp.local", whose name is most often "nas.local"
    private static func plainHost(_ host: String) -> String {
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        let service = "._smb._tcp.local"
        return name.hasSuffix(service) ? name.dropLast(service.count) + ".local" : name
    }
}

/// No message names a server, a share, an account or a file, so it can go to a log. `Reason` can hold the name of an app.
public struct ShareError: ClassifiedError, LocalizedError, Equatable {
    public enum Reason: Sendable, Equatable {
        /// The user closed a dialog
        case declined
        case wrongPassword
        case guestRefused
        case notAllowed
        case accountRestricted
        case passwordExpired
        case unreachable
        case notAnswering
        case shareMissing
        case noShares
        /// No way to sign in, or no version of SMB, that both sides accept
        case nothingInCommon
        case alreadyMounted
        /// The share is mounted for somebody else, whose rights would then apply
        case otherAccount
        case notConnected
        case folderMissing
        /// A link on the server that leads off the share
        case leadsOut
        /// Files on it are open, in this app when macOS says which
        case busy(app: String?)
        case unmountFailed
        /// macOS's number
        case failed(Int)
    }

    public let reason: Reason
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }

    public init(_ reason: Reason) { self.init(reason, Self.message(for: reason)) }

    private init(_ reason: Reason, _ message: LocalizedStringResource) {
        var english = message
        english.locale = Locale(identifier: "en")
        self.reason = reason
        errorClass = reason == .unreachable || reason == .notAnswering ? .transient : .external
        localizedDescription = String(localized: message)
        technicalDescription = String(localized: english)
    }

    private static func message(for reason: Reason) -> LocalizedStringResource {
        switch reason {
        case .declined: "The share was not connected, because the sign-in was cancelled."
        case .wrongPassword: "The server refused the name or the password."
        case .guestRefused: "The server does not let guests in."
        case .notAllowed: "This account may not use the share."
        case .accountRestricted: "The server has locked or restricted this account."
        case .passwordExpired: "The password of this account has expired. It has to be changed on the server first."
        case .unreachable: "The server cannot be reached."
        case .notAnswering: "The server of this share does not answer."
        case .shareMissing: "The server has no share with this name."
        case .noShares: "The server has no share for this account."
        case .nothingInCommon: "This Mac and the server have no way to sign in, or no version of SMB, in common."
        case .alreadyMounted: "The share is already mounted. The sidebar shows it under Locations."
        case .otherAccount: "The share is already mounted with another account. Disconnect it first, or use that account."
        case .notConnected: "This share is not connected."
        case .folderMissing: "The share has no such folder."
        case .leadsOut: "This address leads to a place that is not on the share."
        case .busy: "Files on the share are still open."
        case .unmountFailed: "macOS could not disconnect the share."
        case .failed(let code): "macOS could not mount the share (error \(String(code)))."
        }
    }
}

public struct OpenedShare: Sendable, Equatable {
    public let mountPoint: String
    /// It was there already, mounted by the Finder or an earlier NSpace
    public let wasMounted: Bool
}

/// What an address leads to on a share. The path is one of this Mac.
public enum ShareItem: Sendable, Equatable {
    case folder(String)
    case file(String)
}

/// What macOS does for NSpace. Tests have one of their own, so that they never mount a real share.
public protocol ShareSystem: Sendable {
    /// Asks no server
    func mounts() -> [Mount]
    /// Returns where it is mounted, or throws a `ShareError`. Ends at once when the task is cancelled.
    /// `mayAsk`: macOS may show its own dialogs, for the account or to choose shares
    func mount(_ target: ShareTarget, password: Secret?, mayAsk: Bool) async throws -> [String]
    /// Without `force` it is refused while a file is open. May take as long as the server does.
    func unmount(_ mountPoint: String, force: Bool) async throws
    /// Looks at the disk, so it may never come back when the server is gone
    func look(_ names: [String], on mountPoint: String) async throws -> ShareItem
}
