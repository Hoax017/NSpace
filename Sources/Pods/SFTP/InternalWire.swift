import Foundation

// Private concern: the packets of SFTP version 3 (draft-ietf-secsh-filexfer-02) and OpenSSH's extensions to it (PROTOCOL).
// Everything read here comes from the server and may be made up: no length or count is believed before the bytes are there.

enum PacketType: UInt8 {
    case initialize = 1, version = 2
    case open = 3, close = 4, read = 5, write = 6, lstat = 7, fstat = 8, setstat = 9, fsetstat = 10
    case opendir = 11, readdir = 12, remove = 13, mkdir = 14, rmdir = 15, realpath = 16, stat = 17, rename = 18
    case readlink = 19, symlink = 20
    case status = 101, handle = 102, data = 103, name = 104, attributes = 105
    case extended = 200, extendedReply = 201
}

enum OpenFlags {
    static let read: UInt32 = 0x01, write: UInt32 = 0x02, create: UInt32 = 0x08, exclusive: UInt32 = 0x20
}

/// The file type inside `Attributes.permissions`. The numbers are POSIX's, whatever the server runs on.
enum FileType {
    static let mask: UInt32 = 0o170000, folder: UInt32 = 0o040000, file: UInt32 = 0o100000, link: UInt32 = 0o120000
}

struct Attributes: Sendable, Equatable {
    var size: UInt64?
    var permissions: UInt32?
    var accessed: UInt32?
    var modified: UInt32?

    var type: UInt32? {
        guard let type = permissions.map({ $0 & FileType.mask }), type != 0 else { return nil }
        return type
    }
}

struct PacketBuilder {
    private(set) var bytes = Data()

    mutating func add(_ value: UInt8) { bytes.append(value) }
    mutating func add(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) } }
    mutating func add(_ value: UInt64) { withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) } }
    mutating func add(_ value: Data) {
        add(UInt32(value.count))
        bytes.append(value)
    }
    mutating func add(_ value: String) { add(Data(value.utf8)) }

    /// Size, owner and extended attributes are never sent
    mutating func add(_ attributes: Attributes) {
        let hasDates = attributes.accessed != nil && attributes.modified != nil
        add(UInt32((attributes.permissions != nil ? 0x4 : 0) | (hasDates ? 0x8 : 0)))
        if let permissions = attributes.permissions { add(permissions) }
        if hasDates, let accessed = attributes.accessed, let modified = attributes.modified {
            add(accessed)
            add(modified)
        }
    }
}

/// Reads one packet from front to back. nil means that the packet is shorter than it says.
struct PacketParser {
    private let bytes: Data
    private var position: Int

    init(_ bytes: Data) {
        self.bytes = bytes
        position = bytes.startIndex
    }

    var isAtEnd: Bool { position == bytes.endIndex }

    mutating func take(_ count: Int) -> Data? {
        guard count >= 0, count <= bytes.endIndex - position else { return nil }
        defer { position += count }
        return Data(bytes[position..<position + count])
    }

    mutating func byte() -> UInt8? { take(1)?.first }
    mutating func uint32() -> UInt32? { take(4)?.reduce(0) { $0 << 8 | UInt32($1) } }
    mutating func uint64() -> UInt64? { take(8)?.reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func string() -> Data? { uint32().flatMap { take(Int($0)) } }

    mutating func attributes() -> Attributes? {
        // An unknown flag means fields of unknown length, so nothing after it could be read
        guard let flags = uint32(), flags & ~0x8000_000F == 0 else { return nil }
        var result = Attributes()
        if flags & 0x1 != 0 {
            guard let size = uint64() else { return nil }
            result.size = size
        }
        if flags & 0x2 != 0 { guard take(8) != nil else { return nil } }    // Owner and group
        if flags & 0x4 != 0 {
            guard let permissions = uint32() else { return nil }
            result.permissions = permissions
        }
        if flags & 0x8 != 0 {
            guard let accessed = uint32(), let modified = uint32() else { return nil }
            result.accessed = accessed
            result.modified = modified
        }
        if flags & 0x8000_0000 != 0 {
            guard let count = uint32() else { return nil }
            // A made-up count ends with the packet
            for _ in 0..<count { guard string() != nil, string() != nil else { return nil } }
        }
        return result
    }
}

struct ServerStatus: Sendable, Equatable {
    static let ok: UInt32 = 0, endOfFile: UInt32 = 1, noSuchFile: UInt32 = 2, failure: UInt32 = 4
    static let badMessage: UInt32 = 5, unsupported: UInt32 = 8

    let code: UInt32
    let message: String
}

struct ListedName: Sendable, Equatable {
    let name: Data
    /// The first character of the `ls -l` line, for a server that leaves the type out of the attributes
    let typeLetter: UInt8?
    let attributes: Attributes
}

enum Reply: Sendable, Equatable {
    case status(ServerStatus)
    case handle(Data)
    case data(Data)
    case names([ListedName])
    case attributes(Attributes)
    case extended(Data)

    /// `body` is what follows the request number. nil when it is not a well-formed answer.
    init?(type: UInt8, body: Data) {
        var parser = PacketParser(body)
        switch PacketType(rawValue: type) {
        case .status:
            guard let code = parser.uint32() else { return nil }
            // Some old servers leave the message out
            self = .status(ServerStatus(code: code, message: parser.string().map { String(decoding: $0.prefix(1000), as: UTF8.self) } ?? ""))
        case .handle:
            // The protocol allows 256 bytes
            guard let handle = parser.string(), !handle.isEmpty, handle.count <= 256 else { return nil }
            self = .handle(handle)
        case .data:
            guard let data = parser.string() else { return nil }
            self = .data(data)
        case .name:
            guard let count = parser.uint32() else { return nil }
            var names: [ListedName] = []
            for _ in 0..<count {
                guard let name = parser.string(), let long = parser.string(), let attributes = parser.attributes() else { return nil }
                names.append(ListedName(name: name, typeLetter: long.first, attributes: attributes))
            }
            self = .names(names)
        case .attributes:
            guard let attributes = parser.attributes() else { return nil }
            self = .attributes(attributes)
        case .extendedReply:
            self = .extended(body)
        default:
            return nil
        }
    }
}

/// What the server offers beyond version 3. Only the version of an extension that is known here counts.
struct Extensions: Sendable, Equatable {
    var posixRename = false, statvfs = false, fsync = false, lsetstat = false, limits = false, copyData = false

    init() {}

    /// `body` follows the version number. nil when it is malformed.
    init?(_ body: Data) {
        var parser = PacketParser(body)
        while !parser.isAtEnd {
            guard let name = parser.string(), let version = parser.string() else { return nil }
            switch (String(decoding: name, as: UTF8.self), String(decoding: version, as: UTF8.self)) {
            case ("posix-rename@openssh.com", "1"): posixRename = true
            case ("statvfs@openssh.com", "2"): statvfs = true
            case ("fsync@openssh.com", "1"): fsync = true
            case ("lsetstat@openssh.com", "1"): lsetstat = true
            case ("limits@openssh.com", "1"): limits = true
            case ("copy-data", "1"): copyData = true
            default: break
            }
        }
    }
}

/// Space on the server's disk, from statvfs@openssh.com
struct DiskSpace: Sendable {
    let available: Int64
    let total: Int64
    let fileSystem: UInt64

    init?(_ body: Data) {
        var parser = PacketParser(body)
        var fields: [UInt64] = []
        for _ in 0..<11 {
            guard let value = parser.uint64() else { return nil }
            fields.append(value)
        }
        // Block size, fragment size, blocks, free, available, files, free, available, id, flags, longest name
        func bytes(_ blocks: UInt64) -> Int64 {
            let (result, overflow) = blocks.multipliedReportingOverflow(by: fields[1] != 0 ? fields[1] : fields[0])
            return overflow ? .max : Int64(clamping: result)
        }
        total = bytes(fields[2])
        available = min(bytes(fields[4]), total)
        fileSystem = fields[8]
    }
}
