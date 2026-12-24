import Foundation
import NSpaceContracts

// Private concern: from a location to the bytes of a path on the server and back, and from an answer to an entry or an error

enum ServerPath {
    static let root = Data("/".utf8)

    static func child(_ folder: Data, _ name: Data) -> Data { folder == root ? folder + name : folder + root + name }

    static func parent(_ path: Data) -> Data {
        guard let slash = path.lastIndex(of: UInt8(ascii: "/")), slash > path.startIndex else { return root }
        return Data(path[..<slash])
    }
}

/// A name a server may send that is not UTF-8 keeps its bytes in the id, and its name is only for the eye
enum ServerName {
    private static let prefix = "bytes:"

    /// nil for a name that cannot be one component of a path
    static func component(_ bytes: Data) -> RemoteLocation.Component? {
        guard isSafe(bytes) else { return nil }
        if let text = String(validating: bytes, as: UTF8.self) { return RemoteName(text).map { .init(name: $0) } }
        return RemoteName(String(decoding: bytes, as: UTF8.self)).map { .init(name: $0, id: ItemID(rawValue: prefix + bytes.base64EncodedString())) }
    }

    /// Locations are also read back from saved sessions, so an id is checked like a name from the server.
    /// nil unless it is exactly what `component` makes.
    static func bytes(_ component: RemoteLocation.Component) -> Data? {
        guard let id = component.id else { return Data(component.name.value.utf8) }
        guard id.rawValue.hasPrefix(prefix), let bytes = Data(base64Encoded: String(id.rawValue.dropFirst(prefix.count))),
              self.component(bytes) == component else { return nil }
        return bytes
    }

    static func isSafe(_ bytes: Data) -> Bool {
        !bytes.isEmpty && bytes != Data(".".utf8) && bytes != Data("..".utf8) && !bytes.contains(0) && !bytes.contains(UInt8(ascii: "/"))
    }
}

extension SFTPFileSystem {
    func path(_ location: FileLocation) throws -> Data {
        guard let remote = location.remote, remote.connection == connection else { throw FileSystemError(.invalidRequest, at: location) }
        return try remote.components.reduce(ServerPath.root) {
            guard let name = ServerName.bytes($1) else { throw FileSystemError(.invalidRequest, at: location) }
            return ServerPath.child($0, name)
        }
    }

    /// For an item about to be made
    func newPath(_ location: FileLocation) throws -> Data {
        let path = try path(location)
        guard let last = location.remote?.components.last, let bytes = ServerName.bytes(last) else {
            throw FileSystemError(.alreadyExists, at: location)     // The root
        }
        guard bytes.count <= 255 else { throw FileSystemError(.invalidName, at: location) }
        return path
    }

    func session(at location: FileLocation) async throws -> Session {
        do { return try await connector.session() } catch let error as FileSystemError { throw error.located(location) }
    }

    func findStartingFolder(_ start: String) async throws -> FileLocation {
        let rootLocation = FileLocation.remote(RemoteLocation(connection: connection))
        let session = try await session(at: rootLocation)
        var path: Data
        if start.isEmpty || start == "~" || start.hasPrefix("~/") {
            let answer = session.send(.realpath) { $0.add(".") }
            guard case .names(let names) = try await answer.reply(at: rootLocation), let home = names.first?.name else {
                throw FileSystemError(.serverFailure, at: rootLocation)
            }
            path = home + Data(start.dropFirst().utf8)
        } else {
            path = Data(start.utf8)
        }
        guard path.first == UInt8(ascii: "/") else { throw FileSystemError(.invalidRequest, at: rootLocation) }
        let components = try path.split(separator: UInt8(ascii: "/")).filter { $0 != Data(".".utf8) }.map {
            guard let component = ServerName.component(Data($0)) else { throw FileSystemError(.invalidRequest, at: rootLocation) }
            return component
        }
        return .remote(RemoteLocation(connection: connection, components: components))
    }
}

// MARK: - Entries

extension Attributes {
    var version: ContentVersion? {
        guard let modified else { return nil }
        // A folder's own size says nothing, and servers count it differently
        if type == FileType.folder { return ContentVersion(token: "d-\(modified)", strength: .weak) }
        return size.map { ContentVersion(token: "\($0)-\(modified)", strength: .weak) }
    }

    func entry(_ location: FileLocation, target: String? = nil) -> FileEntry {
        let kind: FileEntry.Kind = switch type {
        case FileType.folder: .folder
        case FileType.file: .file
        case FileType.link: .symlink(target: target)
        default: .other
        }
        return FileEntry(location: location, kind: kind, size: kind == .folder ? nil : size.flatMap(Int64.init(exactly:)),
                         modified: modified.map { Date(timeIntervalSince1970: Double($0)) },
                         isHidden: location.remote?.name?.value.utf8.first == UInt8(ascii: "."), version: version)
    }
}

extension Session {
    /// The item itself, never what a link points to
    func attributes(_ path: Data, _ location: FileLocation, _ cancellation: Promise<Reply>.Cancellation = .stopsWaiting) async throws -> Attributes {
        try await send(.lstat) { $0.add(path) }.attributes(at: location, cancellation)
    }

    /// nil when the name is free
    func existing(_ path: Data, _ location: FileLocation) async throws -> Attributes? {
        do { return try await attributes(path, location) } catch let error as FileSystemError where error.code == .notFound { return nil }
    }

    func entry(_ path: Data, _ location: FileLocation, _ known: Attributes? = nil) async throws -> FileEntry {
        let attributes = if let known { known } else { try await self.attributes(path, location) }
        guard attributes.type == FileType.link else { return attributes.entry(location) }
        return attributes.entry(location, target: try await readLink(path).linkTarget(at: location))
    }

    func readLink(_ path: Data) -> Answer { send(.readlink) { $0.add(path) } }

    /// The item a change just made. The change stands even if it cannot be read back, and the error says so.
    func resultingEntry(_ path: Data, _ location: FileLocation) async throws -> FileEntry {
        do {
            return try await entry(path, location)
        } catch let error as FileSystemError {
            throw FileSystemError(error.code, at: location, effect: .unknown, detail: error.detail)
        }
    }

    func space(_ path: Data, _ location: FileLocation) async throws -> DiskSpace? {
        guard extensions.statvfs else { return nil }
        switch try await extended("statvfs@openssh.com", { $0.add(path) }).reply(at: location) {
        case .extended(let body): return DiskSpace(body)
        case .status(let status) where status.code == ServerStatus.unsupported || status.code == ServerStatus.failure: return nil
        case .status(let status): throw status.error(at: location)
        default: throw FileSystemError(.serverFailure, at: location)
        }
    }

    /// Looks where nobody waits for a second opinion: nil when the server does not say
    func spaceIfKnown(_ path: Data, _ location: FileLocation) async throws -> DiskSpace? {
        do { return try await space(path, location) } catch is FileSystemError { return nil }
    }

    func close(_ handle: Data) -> Answer { send(.close) { $0.add(handle) } }

    /// Opens a file or a folder. When the caller stops waiting, the handle is closed as soon as it comes.
    func open(_ type: PacketType, at location: FileLocation, orElse undo: @escaping @Sendable (Session) -> Void = { _ in },
              _ fill: (inout PacketBuilder) -> Void) async throws -> Data {
        let answer = send(type, fill)
        do {
            guard case .handle(let handle) = try await answer.reply(at: location).orThrow(at: location) else {
                throw FileSystemError(.serverFailure, at: location)
            }
            return handle
        } catch is CancellationError {
            answer.whenDone { [weak self] in
                guard let self, case .success(.handle(let handle)) = $0 else { return }
                _ = close(handle)
                undo(self)
            }
            throw CancellationError()
        }
    }
}

// MARK: - Answers and errors

extension FileSystemError {
    /// The same error, with a place when it has none
    func located(_ place: FileLocation) -> FileSystemError {
        location != nil ? self : FileSystemError(code, at: place, effect: effect, retryAfter: retryAfter, detail: detail)
    }
}

extension ServerStatus {
    /// 9 and above belong to later versions of the protocol. Some servers send them anyway.
    func error(at location: FileLocation) -> FileSystemError {
        let code: FileSystemError.Code = switch self.code {
        case 2, 10: .notFound
        case 3, 12: .permissionDenied
        case 6, 7: .interrupted
        case 8: .unsupported
        case 11: .alreadyExists
        case 14, 15: .quotaExceeded
        case 18: .folderNotEmpty
        case 20: .invalidName
        default: .serverFailure
        }
        // OpenSSH only repeats the code in words
        let isPlain = message.isEmpty || ["failure", "no such file", "permission denied", "bad message", "operation unsupported"].contains(message.lowercased())
        return FileSystemError(code, at: location, detail: isPlain ? nil : message)
    }
}

extension Reply {
    /// Turns an error the server reports into one to throw. "OK" passes.
    func orThrow(at location: FileLocation) throws -> Reply {
        if case .status(let status) = self, status.code != ServerStatus.ok { throw status.error(at: location) }
        return self
    }
}

/// A change is waited for a moment longer, since it was sent and its outcome matters
private let changeGrace = Promise<Reply>.Cancellation.stopsAfter(.seconds(1))

extension Promise where Value == Reply {
    func reply(at location: FileLocation, _ cancellation: Cancellation = .stopsWaiting) async throws -> Reply {
        do { return try await value(cancellation) } catch let error as FileSystemError { throw error.located(location) }
    }

    func attributes(at location: FileLocation, _ cancellation: Cancellation = .stopsWaiting) async throws -> Attributes {
        guard case .attributes(let attributes) = try await reply(at: location, cancellation).orThrow(at: location) else {
            throw FileSystemError(.serverFailure, at: location)
        }
        return attributes
    }

    /// The status of a change. A refusal is a status too: only a lost answer throws here.
    func changed(at location: FileLocation) async throws -> ServerStatus {
        guard case .status(let status) = try await reply(at: location, changeGrace) else {
            throw FileSystemError(.serverFailure, at: location, effect: .unknown)
        }
        return status
    }

    /// For what must have worked
    func done(at location: FileLocation, _ cancellation: Cancellation = .stopsWaiting) async throws {
        guard case .status = try await reply(at: location, cancellation).orThrow(at: location) else {
            throw FileSystemError(.serverFailure, at: location)
        }
    }

    /// nil when the server does not tell, or when the target is not text
    func linkTarget(at location: FileLocation) async throws -> String? {
        guard case .names(let names) = try await reply(at: location), names.count == 1 else { return nil }
        return String(validating: names[0].name, as: UTF8.self)
    }
}
