import Foundation

// Where an item is: on this Mac, or on a remote connection. Design and reasons: docs/design/virtual-file-system.md.
// The two are separate cases on purpose. A remote path has no `URL` and no `path` string, so it cannot reach a
// FileManager call by accident: "/etc/hosts" on a server must never be read or deleted on this Mac.

/// Text from a server, made safe to show. Control and direction characters become visible: they can fake a line,
/// or show "exe.pdf" for "fdp.exe".
public enum UntrustedText {
    public static func display(_ text: String) -> String { replacingDeceptive(in: text, with: "\u{FFFD}") }

    static func replacingDeceptive(in text: String, with substitute: Unicode.Scalar) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { isDeceptive($0) ? substitute : $0 }))
    }

    private static func isDeceptive(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x2069: true
        default: false
        }
    }
}

// MARK: - Names

/// One file name as a server gave it, safe to use as a single path component.
/// It is never empty, "." or "..", and never holds "/" or NUL, so joining it to a folder cannot leave that folder.
/// Compared byte by byte: a Linux server can hold both spellings of "é", which `String` treats as equal.
public struct RemoteName: Sendable, Hashable, Codable {
    public let value: String

    /// nil when the text cannot be one path component
    public init?(_ value: String) {
        guard !value.isEmpty, value != ".", value != "..",
              !value.utf8.contains(where: { $0 == 0 || $0 == UInt8(ascii: "/") }) else { return nil }
        self.value = value
    }

    /// The closest safe name, for a service that addresses items by id and allows any title.
    /// The item stays reachable only through the `ItemID` next to it: never use this where the name is the address.
    public init(sanitizing title: String) {
        let kept = String(String.UnicodeScalarView(title.unicodeScalars.map { $0 == "/" || $0 == "\0" ? "_" : $0 }))
        value = kept.isEmpty ? "_" : (kept == "." || kept == ".." ? kept.replacingOccurrences(of: ".", with: "_") : kept)
    }

    /// For the screen
    public var display: String { UntrustedText.display(value) }

    /// For a file written on this Mac: no control or direction characters, and at most 255 bytes with the extension kept.
    /// Two remote names can give the same local name, so the caller still checks for a conflict.
    public var local: String {
        let clean = UntrustedText.replacingDeceptive(in: value, with: "_")
        let limit = 255
        guard clean.utf8.count > limit else { return clean }
        let ext = (clean as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 32 ? "" : ".\(ext)"
        var stem = String(clean.dropLast(suffix.count))
        while stem.utf8.count + suffix.utf8.count > limit { stem.removeLast() }
        // One character can be longer than the limit on its own, and the stem is then empty
        return stem.isEmpty ? "_\(suffix)" : stem + suffix
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.value.utf8.elementsEqual(rhs.value.utf8) }
    public func hash(into hasher: inout Hasher) { hasher.combine(Array(value.utf8)) }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let name = Self(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a file name")
        }
        self = name
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// The provider's own handle for an item, when the name is not enough: a Google Drive file id, an S3 key holding an
/// empty segment, the raw bytes of a name that is not UTF-8. Only the provider that made it can read it. Never a secret.
public struct ItemID: Sendable, Hashable, Codable, RawRepresentable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.rawValue.utf8.elementsEqual(rhs.rawValue.utf8) }
    public func hash(into hasher: inout Hasher) { hasher.combine(Array(rawValue.utf8)) }
}

// MARK: - Locations

/// Identifies one saved connection. Random, so it says nothing about the server or the account.
public struct ConnectionID: Sendable, Hashable, Codable {
    public let value: UUID
    public init(_ value: UUID = UUID()) { self.value = value }

    public init(from decoder: any Decoder) throws { value = try decoder.singleValueContainer().decode(UUID.self) }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// A path on a connection. No components means the root of the connection.
public struct RemoteLocation: Sendable, Hashable, Codable {
    public struct Component: Sendable, Hashable, Codable {
        public let name: RemoteName
        public let id: ItemID?

        public init(name: RemoteName, id: ItemID? = nil) {
            self.name = name
            self.id = id
        }
    }

    public let connection: ConnectionID
    public let components: [Component]

    public init(connection: ConnectionID, components: [Component] = []) {
        self.connection = connection
        self.components = components
    }

    public var isRoot: Bool { components.isEmpty }
    public var name: RemoteName? { components.last?.name }

    /// nil at the root
    public var parent: RemoteLocation? {
        isRoot ? nil : RemoteLocation(connection: connection, components: Array(components.dropLast()))
    }

    public func appending(_ name: RemoteName, id: ItemID? = nil) -> RemoteLocation {
        RemoteLocation(connection: connection, components: components + [Component(name: name, id: id)])
    }

    /// The place a typed path names, seen from here: "docs/a", "..", or from the root of the connection with a leading "/".
    /// nil when a part of it cannot be a name.
    public func following(_ path: String) -> RemoteLocation? {
        // Split as bytes: "/" followed by a combining accent is one character
        let bytes = path.utf8
        var place = bytes.first == UInt8(ascii: "/") ? RemoteLocation(connection: connection) : self
        for part in bytes.split(separator: UInt8(ascii: "/")) {
            switch String(decoding: part, as: UTF8.self) {
            case ".": continue
            case "..": place = place.parent ?? place
            case let text:
                guard let name = RemoteName(text) else { return nil }
                place = place.appending(name)
            }
        }
        return place
    }

    /// For the screen only. The connection's name is shown next to it, so this is never taken for a local path.
    public var displayPath: String { "/" + components.map(\.name.display).joined(separator: "/") }

    /// Spelling used to ask "may these two be the same item?", for locks and for "a folder into itself".
    /// Case and accents are folded and ids left out, so it can answer yes for two items, which only makes one wait.
    /// It never starts with "/", so it cannot equal the key of a local path.
    public var overlapKey: String {
        (["remote:\(connection.value.uuidString)"] + components.map {
            $0.name.value.precomposedStringWithCanonicalMapping.lowercased()
        }).joined(separator: "/")
    }

    /// Whether this is `folder` or may lie inside it, judged by `overlapKey`
    public func mayOverlap(folder: RemoteLocation) -> Bool {
        // Bytes, not characters: "/" followed by a combining accent is one character, and `hasPrefix` would miss it
        let own = overlapKey, above = folder.overlapKey
        return own.utf8.elementsEqual(above.utf8) || own.utf8.starts(with: (above + "/").utf8)
    }
}

/// An absolute path on this Mac. Two spellings of one path are equal; links and letter case are not looked at.
public struct LocalLocation: Sendable, Hashable {
    public let url: URL

    /// nil unless the URL is a file on this Mac
    public init?(_ url: URL) {
        guard url.isFileURL, url.path.utf8.first == UInt8(ascii: "/"), !url.path.utf8.contains(0),
              [nil, "", "localhost"].contains(url.host(percentEncoded: false)) else { return nil }
        self.url = url
    }

    fileprivate init(unchecked url: URL) { self.url = url }

    public var path: String { url.standardizedFileURL.path }

    /// Equal URLs are the common case, and comparing them spares two standardized paths
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.url == rhs.url || lhs.path == rhs.path }
    public func hash(into hasher: inout Hasher) { hasher.combine(path) }
}

/// Any place the app can show.
public enum FileLocation: Sendable, Hashable {
    case local(LocalLocation)
    case remote(RemoteLocation)

    /// nil unless the URL is a file on this Mac. There is no way to make a remote location from a URL.
    public init?(fileURL: URL) {
        guard let local = LocalLocation(fileURL) else { return nil }
        self = .local(local)
    }

    /// The only way to a path that system calls accept. nil for a remote item: the caller has to decide what to do then.
    public var localURL: URL? {
        if case .local(let local) = self { local.url } else { nil }
    }

    public var remote: RemoteLocation? {
        if case .remote(let remote) = self { remote } else { nil }
    }

    /// nil at a root
    public var parent: FileLocation? {
        switch self {
        case .local(let local):
            local.path == "/" ? nil : FileLocation(fileURL: local.url.deletingLastPathComponent().standardizedFileURL)
        case .remote(let remote):
            remote.parent.map(FileLocation.remote)
        }
    }

    /// Name for the screen. nil at the root of a connection, where the connection's own name is shown.
    public var displayName: String? {
        switch self {
        case .local(let local): local.path == "/" ? "/" : local.url.lastPathComponent
        case .remote(let remote): remote.name?.display
        }
    }
}

/// From a URL to a location is always safe. There is no way back but `localURL`, which is nil for a remote item.
extension FileLocation {
    /// For a URL the caller knows to be a file of this Mac. Use `init(fileURL:)` for one that comes from outside.
    public init(onThisMac url: URL) {
        if let location = FileLocation(fileURL: url) {
            self = location
            return
        }
        precondition(url.isFileURL, "Not a file of this Mac")
        // A host or a NUL is all that is left to object to. The host is no part of a path here. A URL with a NUL has no
        // path at all, so its encoded text stands in: that only names a missing item, where "" could become a folder.
        let path = url.path.isEmpty || url.path.utf8.contains(0) ? url.path(percentEncoded: true) : url.path
        self = .local(LocalLocation(unchecked: URL(fileURLWithPath: path.hasPrefix("/") ? path : "/" + path)))
    }
}

/// Saved in sessions, bookmarks and history. It holds the connection's random id and never a host, account or secret.
extension FileLocation: Codable {
    private enum CodingKeys: String, CodingKey { case local, remote }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let remote = try container.decodeIfPresent(RemoteLocation.self, forKey: .remote) {
            self = .remote(remote)
            return
        }
        let path = try container.decode(String.self, forKey: .local)
        // Checked before a URL is made: a relative path would silently become one under the working folder
        guard path.utf8.first == UInt8(ascii: "/"), let location = FileLocation(fileURL: URL(fileURLWithPath: path)) else {
            throw DecodingError.dataCorruptedError(forKey: .local, in: container, debugDescription: "Not an absolute path")
        }
        self = location
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .local(let local): try container.encode(local.path, forKey: .local)
        case .remote(let remote): try container.encode(remote, forKey: .remote)
        }
    }
}
