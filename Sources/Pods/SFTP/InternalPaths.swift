import Foundation
import NSpaceContracts
import NSpaceSSH

// Private concern: from a location to the bytes of a path on the server and back, and from an answer to an entry or an error

extension SFTPFileSystem {
    func path(_ location: FileLocation) throws -> Data {
        guard let remote = location.remote, remote.connection == connection else { throw FileSystemError(.invalidRequest, at: location) }
        guard let path = remote.serverPath else { throw FileSystemError(.invalidRequest, at: location) }
        return path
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

    func find(_ path: String, from root: FileLocation) async throws -> FileLocation {
        var start = RemoteLocation(connection: connection), rest = path
        if !path.hasPrefix("/") {
            let answer = try await session(at: root).send(.realpath) { $0.add(".") }
            guard case .names(let names) = try await answer.reply(at: root), let home = names.first?.name,
                  home.first == UInt8(ascii: "/") else { throw FileSystemError(.serverFailure, at: root) }
            let components = try home.split(separator: UInt8(ascii: "/")).map {
                guard let component = ServerName.component(Data($0)) else { throw FileSystemError(.serverFailure, at: root) }
                return component
            }
            start = RemoteLocation(connection: connection, components: components)
            if path == "~" || path.hasPrefix("~/") { rest = String(path.dropFirst(2)) }
        }
        guard let place = start.following(rest) else { throw FileSystemError(.invalidName, at: root) }
        return .remote(place)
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
