import Foundation
import NSpaceContracts
import NSpaceSSH

// Private concern: folders, links, dates, moves, copies and deletes. The server's "failure" says nothing about the reason, so
// after one the items are looked at.

extension SFTPFileSystem {
    func makeFolder(_ folder: FileLocation, _ path: Data) async throws -> FileEntry {
        let session = try await session(at: folder)
        let status = try await session.send(.mkdir, changes: true) {
            $0.add(path)
            $0.add(Attributes())
        }.changed(at: folder)
        guard status.code == ServerStatus.ok else { throw await explainCreate(status, folder, path, session) }
        return try await session.resultingEntry(path, folder)
    }

    func makeLink(_ link: FileLocation, _ path: Data, target: String) async throws -> FileEntry {
        let session = try await session(at: link)
        try await checkTarget(path, link, .createNew, session)
        let status = try await session.send(.symlink, changes: true) {
            // The draft has these the other way round. OpenSSH mixed them up, and everyone followed.
            $0.add(target)
            $0.add(path)
        }.changed(at: link)
        guard status.code == ServerStatus.ok else { throw await explainCreate(status, link, path, session) }
        return try await session.resultingEntry(path, link)
    }

    private func explainCreate(_ status: ServerStatus, _ location: FileLocation, _ path: Data, _ session: Session) async -> FileSystemError {
        let error = status.error(at: location)
        // Whoever has a permission problem hears of that. Anything else may be a name that is taken.
        if error.code != .permissionDenied, session.isAlive, (try? await session.attributes(path, location)) != nil {
            return FileSystemError(.alreadyExists, at: location)
        }
        if status.code == ServerStatus.badMessage { return FileSystemError(.invalidName, at: location) }
        return await explainMissingParent(error, ServerPath.parent(path), location, session)
    }

    func setDate(_ date: Date, of item: FileLocation, _ path: Data) async throws -> FileEntry {
        let session = try await session(at: item)
        guard let seconds = UInt32(exactly: date.timeIntervalSince1970.rounded(.down)) else { throw FileSystemError(.unsupported, at: item) }
        let now = try await session.attributes(path, item)
        let isLink = now.type == FileType.link
        // The plain request would date what the link points to
        guard !isLink || session.extensions.lsetstat else { throw FileSystemError(.unsupported, at: item) }
        let wanted = Attributes(accessed: now.accessed ?? seconds, modified: seconds)
        let answer = isLink ? session.extended("lsetstat@openssh.com", changes: true) {
            $0.add(path)
            $0.add(wanted)
        } : session.send(.setstat, changes: true) {
            $0.add(path)
            $0.add(wanted)
        }
        let status = try await answer.changed(at: item)
        guard status.code == ServerStatus.ok else { throw status.error(at: item) }
        return try await session.resultingEntry(path, item)
    }

    // MARK: Move

    func moveItem(_ item: FileLocation, _ path: Data, to target: FileLocation, _ destination: Data,
                  _ disposition: WriteDisposition) async throws -> FileEntry {
        let session = try await session(at: item)
        let source = try await session.attributes(path, item)
        if path == destination { return try await session.entry(path, item, source) }
        guard let existing = try await session.existing(destination, target) else {
            try await rename(item, path, to: target, destination, session)
            return try await session.resultingEntry(destination, target)
        }
        if try await isOtherSpelling(item, path, of: target, destination) {
            try await respell(item, path, to: target, destination, session)
            return try await session.resultingEntry(destination, target)
        }
        try await checkTarget(destination, target, disposition, session)
        guard source.type != FileType.folder, existing.type != FileType.folder else { throw FileSystemError(.wrongKind, at: target) }
        if session.extensions.posixRename {
            let status = try await session.posixRename(path, destination).changed(at: item)
            guard status.code == ServerStatus.ok else { throw status.error(at: item) }
        } else {
            let status = try await session.send(.remove, changes: true) { $0.add(destination) }.changed(at: target)
            guard status.code == ServerStatus.ok else { throw status.error(at: target) }
            do {
                try await rename(item, path, to: target, destination, session)
            } catch {
                // The old target is gone, and the item is where it was, if anywhere
                let error = error as? FileSystemError
                throw FileSystemError(error?.code ?? .interrupted, at: item, effect: .unknown, detail: error?.detail)
            }
        }
        return try await session.resultingEntry(destination, target)
    }

    /// To a free name
    private func rename(_ item: FileLocation, _ path: Data, to target: FileLocation, _ destination: Data, _ session: Session) async throws {
        let status = try await session.rename(path, destination).changed(at: item)
        guard status.code != ServerStatus.ok else { return }
        // The item was there a moment ago
        if status.code == ServerStatus.noSuchFile {
            throw await explainMissingParent(FileSystemError(.notFound, at: target), ServerPath.parent(destination), target, session)
        }
        // A folder below itself, by way of a link
        if status.code == ServerStatus.badMessage { throw FileSystemError(.invalidRequest, at: target) }
        if status.code == ServerStatus.failure {
            if try await session.existing(destination, target) != nil { throw FileSystemError(.alreadyExists, at: target) }
            // Two disks of one server: the caller then copies
            if let from = try await session.spaceIfKnown(ServerPath.parent(path), item),
               let to = try await session.spaceIfKnown(ServerPath.parent(destination), target), from.fileSystem != to.fileSystem {
                throw FileSystemError(.unsupported, at: item)
            }
        }
        throw status.error(at: item)
    }

    /// Whether the target is the item itself, found under a name with other letter case or accents. SFTP gives no inode, so
    /// the folder is asked for its names: with two items it holds both.
    private func isOtherSpelling(_ item: FileLocation, _ path: Data, of target: FileLocation, _ destination: Data) async throws -> Bool {
        guard ServerPath.parent(path) == ServerPath.parent(destination), let one = item.remote, let other = target.remote,
              one.overlapKey == other.overlapKey, let folder = target.parent, let last = other.components.last,
              let name = ServerName.bytes(last) else { return false }
        return try await !holds(name, in: folder, ServerPath.parent(destination))
    }

    private func respell(_ item: FileLocation, _ path: Data, to target: FileLocation, _ destination: Data, _ session: Session) async throws {
        if session.extensions.posixRename {
            let status = try await session.posixRename(path, destination).changed(at: item)
            guard status.code == ServerStatus.ok else { throw status.error(at: item) }
            return
        }
        // The other rename finds the new name taken, by the item itself. So it goes by way of a third name.
        let name = ".nspace-partial-\(UUID().uuidString)", between = ServerPath.child(ServerPath.parent(path), Data(name.utf8))
        let first = try await session.rename(path, between).changed(at: item)
        guard first.code == ServerStatus.ok else { throw first.error(at: item) }
        let place = RemoteName(name).flatMap { name in target.remote?.parent.map { FileLocation.remote($0.appending(name)) } } ?? item
        do {
            let second = try await session.rename(between, destination).changed(at: place)
            guard second.code != ServerStatus.ok else { return }
            let back = try await session.rename(between, path).changed(at: place)
            guard back.code == ServerStatus.ok else { throw back.error(at: place) }
            throw second.error(at: item)
        } catch let error as FileSystemError where error.location == place {
            throw FileSystemError(error.code, at: place, effect: .unknown, detail: error.detail)
        } catch is CancellationError {
            throw FileSystemError(.interrupted, at: place, effect: .unknown)
        }
    }

    // MARK: Copy

    func copyFile(_ file: FileLocation, _ path: Data, to target: FileLocation, _ destination: Data,
                  _ disposition: WriteDisposition) async throws -> FileEntry {
        let session = try await session(at: file)
        guard session.extensions.copyData else { throw FileSystemError(.unsupported, at: file) }
        let source = try await session.attributes(path, file)
        guard source.type == FileType.file else { throw FileSystemError(.wrongKind, at: file) }
        guard let size = source.size.flatMap(Int64.init(exactly:)) else { throw FileSystemError(.unsupported, at: file) }
        guard path != destination else { throw FileSystemError(.invalidRequest, at: target) }
        let staged = try await StagedFile.open(for: target, destination, disposition, size: size, like: source, session)
        do {
            if case .replace = disposition, try await isOtherSpelling(file, path, of: target, destination) {
                // It exists, or `replace` would have a free name, which is no harm either
                if try await session.existing(destination, target) != nil { throw FileSystemError(.invalidRequest, at: target) }
            }
            let handle = try await session.open(.open, at: file) {
                $0.add(path)
                $0.add(OpenFlags.read)
                $0.add(Attributes())
            }
            defer { _ = session.close(handle) }
            try await copyContent(of: file, handle, to: staged, size: size, session)
            let now = try await session.send(.fstat) { $0.add(handle) }.attributes(at: file)
            guard now.version == source.version else { throw FileSystemError(.changed, at: file) }
            return try await staged.place(size: size, modified: source.modified.map { Date(timeIntervalSince1970: Double($0)) })
        } catch {
            // When that fails, its error counts: what may be left on the server matters more than why
            try await staged.discard()
            throw error
        }
    }

    /// In parts: the server answers nothing else while it copies one, and a cancel counts between two
    private func copyContent(of file: FileLocation, _ handle: Data, to staged: StagedFile, size: Int64, _ session: Session) async throws {
        let part: Int64 = 8 << 20
        for offset in stride(from: 0, to: size, by: Int64.Stride(part)) {
            try await session.extended("copy-data") {
                $0.add(handle)
                $0.add(UInt64(offset))
                $0.add(UInt64(min(part, size - offset)))
                $0.add(staged.handle)
                $0.add(UInt64(offset))
            }.done(at: file)
        }
    }

    // MARK: Delete

    func deleteItem(_ item: FileLocation, _ path: Data, expecting version: ContentVersion?) async throws {
        let session = try await session(at: item)
        let found = try await session.attributes(path, item)
        if let version, version != found.version { throw FileSystemError(.changed, at: item) }
        let isFolder = found.type == FileType.folder
        let status = try await session.send(isFolder ? .rmdir : .remove, changes: true) { $0.add(path) }.changed(at: item)
        guard status.code != ServerStatus.ok else { return }
        if isFolder, status.code == ServerStatus.failure {
            // Names that are not shown count too
            let listing = try await openFolder(item, path)
            defer { listing.close() }
            let (names, unsafe) = try await listing.next(1)
            if !names.isEmpty || unsafe > 0 { throw FileSystemError(.folderNotEmpty, at: item) }
        }
        throw status.error(at: item)
    }
}
