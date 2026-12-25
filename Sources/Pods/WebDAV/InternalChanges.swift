import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: requests that change something. Each is sent once. What stands in the way is looked at just before, and the
// server is asked to check it again in the same step where it can.

enum Change: String {
    case move = "MOVE", copy = "COPY"
}

extension Client {
    /// Sends the change under conditions that hold for what is at the target now, so that nothing is replaced unseen.
    ///
    /// - A free name: `Overwrite: F`, which every WebDAV server has to respect.
    /// - A file to replace: `Overwrite: T` with an `If` header for its ETag, even when the caller does not care which version it
    ///   is. That closes the gap in which a folder could take the name, and `Overwrite: T` would delete it with all it holds.
    /// - A tag the server refuses although it still gives it (Go's WebDAV library does so): without the condition, right after a look.
    ///
    /// `isReplacing` learns, before the change is sent, whether a file is in the way.
    func put(_ change: Change, _ source: RemoteLocation, asFolder: Bool, at target: RemoteLocation, _ disposition: WriteDisposition,
             isReplacing: Locked<Bool>? = nil) async throws {
        let location = FileLocation.remote(target)
        var refused: ContentVersion?
        for _ in 0..<4 {
            var headers = ["Destination": address.text(of: target, asFolder: asFolder), "Overwrite": "F"]
            if change == .copy { headers["Depth"] = "0" }
            var existing: FileEntry?
            if case .replace(let expected) = disposition {
                // A free name is not an error, whatever the caller expected there
                existing = try await statIfThere(target)
                if let existing {
                    try Self.check(existing, expected)
                    // A folder never takes the place of a file
                    guard !asFolder else { throw FileSystemError(.wrongKind, at: location) }
                    headers["Overwrite"] = "T"
                    if let version = existing.version, !facts.misreadsConditions, Self.isTag(version.token) {
                        if version.token == refused?.token {
                            if version.strength == .strong { note { $0.misreadsConditions = true } }
                        } else {
                            refused = version
                            headers["If"] = "<\(address.text(of: target, asFolder: false))> ([\(version.strength == .weak ? "W/" : "")\(version.token)])"
                        }
                    }
                }
            }
            isReplacing?.withLock { $0 = existing != nil }
            let answer = try await send(change.rawValue, source, asFolder: asFolder, headers: headers, isChange: true)
            switch answer.status {
            case 200, 201, 204: return
            case 412:
                if case .createNew = disposition { throw FileSystemError(.alreadyExists, at: location) }
                continue
            case 207:
                // Some of it could not be done, and the rest was
                throw FileSystemError(.serverFailure, at: location, effect: .unknown, detail: "HTTP 207")
            case 404: throw FileSystemError(.notFound, at: .remote(source))
            default: throw error(answer, at: location)
            }
        }
        // It changes faster than we can look
        throw FileSystemError(.changed, at: location)
    }

    /// What a replacement may take the place of
    static func check(_ existing: FileEntry, _ expected: ContentVersion?) throws {
        guard existing.kind == .file else { throw FileSystemError(.wrongKind, at: existing.location) }
        guard expected == nil || expected?.token == existing.version?.token else { throw FileSystemError(.changed, at: existing.location) }
    }

    // MARK: Folders and deletion

    func createFolder(_ folder: RemoteLocation) async throws -> FileEntry {
        let location = FileLocation.remote(folder)
        guard !folder.isRoot else { throw FileSystemError(.alreadyExists, at: location) }
        let answer = try await send("MKCOL", folder, asFolder: true, isChange: true)
        guard answer.isSuccess, answer.status != 207 else {
            // Servers disagree on the number for a name that is taken
            if (400..<500).contains(answer.status), try await statIfThere(folder) != nil { throw FileSystemError(.alreadyExists, at: location) }
            throw error(answer, at: location)
        }
        return await result(at: folder) ?? FileEntry(location: location, kind: .folder, isHidden: folder.name?.value.hasPrefix(".") ?? false)
    }

    func delete(_ item: RemoteLocation, recursively: Bool, expecting expected: ContentVersion?) async throws {
        let location = FileLocation.remote(item)
        guard !item.isRoot else { throw FileSystemError(.invalidRequest, at: location) }
        var refused: ContentVersion?
        for _ in 0..<4 {
            let found = try await stat(item)
            guard expected == nil || expected?.token == found.version?.token else { throw FileSystemError(.changed, at: location) }
            if found.kind == .folder, !recursively {
                // The server would delete everything. Items left out of a listing count too.
                let page = try await list(item)
                guard page.entries.isEmpty, page.unsafeNames == 0 else { throw FileSystemError(.folderNotEmpty, at: location) }
            }
            var headers: [String: String] = [:]
            // If-Match compares strongly, so a weak tag would never match. Without `expected` it still protects what was looked at.
            if let version = found.version, version.strength == .strong, version != refused {
                headers["If-Match"] = version.token
                refused = version
            }
            let answer = try await send("DELETE", item, asFolder: found.kind == .folder, headers: headers, isChange: true)
            switch answer.status {
            case 412: continue
            case 207: throw FileSystemError(.permissionDenied, at: location, effect: .unknown, detail: "HTTP 207")
            case 200..<300: return
            default: throw error(answer, at: location)
            }
        }
        throw FileSystemError(.changed, at: location)
    }

    /// What is there after a change that succeeded. nil when the server does not say: the change is made all the same, and an
    /// error would claim otherwise.
    func result(at target: RemoteLocation) async -> FileEntry? {
        do {
            return try await stat(target)
        } catch {
            return nil
        }
    }

    // MARK: Move and copy

    func move(_ item: RemoteLocation, to target: RemoteLocation, _ disposition: WriteDisposition) async throws -> FileEntry {
        let from = FileLocation.remote(item), to = FileLocation.remote(target)
        guard !item.isRoot else { throw FileSystemError(.invalidRequest, at: from) }
        guard !target.isRoot else { throw FileSystemError(.alreadyExists, at: to) }
        if item == target { return try await stat(item) }
        let source = try await stat(item)
        let isFolder = source.kind == .folder

        // Below itself, or below another spelling of itself
        if target.components.count > item.components.count {
            let above = RemoteLocation(connection: target.connection, components: Array(target.components.prefix(item.components.count)))
            if try await isOnePlace(item, above) { throw FileSystemError(.invalidRequest, at: to) }
        }
        if try await isOnePlace(item, target) {
            // The item stands in its own way, and `Overwrite: T` could delete it before it moves
            guard item.name != target.name else { return source }
            try await respell(item, to: target, isFolder: isFolder)
        } else {
            try await put(.move, item, asFolder: isFolder, at: target, disposition)
        }
        return await result(at: target) ?? Self.unseen(source, at: target)
    }

    func copy(_ file: RemoteLocation, to target: RemoteLocation, _ disposition: WriteDisposition) async throws -> FileEntry {
        let to = FileLocation.remote(target)
        guard !target.isRoot else { throw FileSystemError(.alreadyExists, at: to) }
        let source = try await stat(file)
        guard source.kind == .file else { throw FileSystemError(.wrongKind, at: .remote(file)) }
        if try await isOnePlace(file, target) { throw FileSystemError(disposition == .createNew ? .alreadyExists : .invalidRequest, at: to) }
        try await put(.copy, file, asFolder: false, at: target, disposition)
        return await result(at: target) ?? Self.unseen(source, at: target)
    }

    /// An entry for what must be there, without what only the server can know
    static func unseen(_ entry: FileEntry, at target: RemoteLocation) -> FileEntry {
        FileEntry(location: .remote(target), kind: entry.kind, size: entry.size, isHidden: target.name?.value.hasPrefix(".") ?? false)
    }

    /// Whether two paths lead to one item because the server does not tell letter case or accents apart. Where they differ, a folder
    /// that lists both spellings holds two items.
    private func isOnePlace(_ a: RemoteLocation, _ b: RemoteLocation) async throws -> Bool {
        if a == b { return true }
        guard a.components.count == b.components.count, zip(a.components, b.components).allSatisfy({ $0.name.mayEqual($1.name) }) else { return false }
        for index in a.components.indices where a.components[index] != b.components[index] {
            let names = Set(try await list(RemoteLocation(connection: a.connection, components: Array(a.components.prefix(index)))).entries.compactMap { $0.location.remote?.name })
            if names.contains(a.components[index].name), names.contains(b.components[index].name) { return false }
            // The new name is free here, and the server says so itself when it is not
        }
        return true
    }

    /// A rename that only changes the spelling. Where the server finds the new name taken, by the item itself, it goes through a
    /// third name.
    private func respell(_ item: RemoteLocation, to target: RemoteLocation, isFolder: Bool) async throws {
        do {
            try await put(.move, item, asFolder: isFolder, at: target, .createNew)
        } catch let error as FileSystemError where error.code == .alreadyExists || error.code == .permissionDenied {
            let between = Self.staged(beside: target)
            try await put(.move, item, asFolder: isFolder, at: between, .createNew)
            do {
                try await put(.move, between, asFolder: isFolder, at: target, .createNew)
            } catch {
                do {
                    _ = try await inOwnTime(patience.cleaning) { try await self.put(.move, between, asFolder: isFolder, at: item, .createNew) }
                } catch {
                    // Not lost, but under a name nobody knows, so the error says where
                    throw FileSystemError(.serverFailure, at: .remote(between), effect: .unknown)
                }
                throw error
            }
        }
    }

    /// A name for content that is not in place yet, in the same folder so that moving it is only a rename
    static func staged(beside target: RemoteLocation) -> RemoteLocation {
        (target.parent ?? target).appending(RemoteName(sanitizing: ".nspace-partial-\(UUID().uuidString)"))
    }
}
