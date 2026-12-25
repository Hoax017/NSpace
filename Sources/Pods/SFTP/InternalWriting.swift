import Foundation
import NSpaceContracts
import NSpaceSSH

// Private concern: files on their way to a final name. The content goes to a temporary name in the same folder, and the
// last step is one rename. A name without that prefix is therefore always a whole file.

/// What stands at the target, once the disposition allows going on. nil when the name is free.
@discardableResult
func checkTarget(_ path: Data, _ location: FileLocation, _ disposition: WriteDisposition, _ session: Session) async throws -> Attributes? {
    guard let found = try await session.existing(path, location) else { return nil }
    guard case .replace(let expected) = disposition else { throw FileSystemError(.alreadyExists, at: location) }
    guard found.type != FileType.folder else { throw FileSystemError(.wrongKind, at: location) }
    if let expected, expected != found.version { throw FileSystemError(.changed, at: location) }
    return found
}

/// A file under its temporary name. One caller at a time.
final class StagedFile: @unchecked Sendable {
    /// Long enough for a slow line to take what is queued before the request to remove the file
    private static let cleanupLimit: Duration = .seconds(15)

    let session: Session
    let handle: Data
    let target: FileLocation
    private let targetPath: Data
    private let path: Data
    private let disposition: WriteDisposition
    /// Under the temporary name
    let location: FileLocation

    private var isClosed = false
    /// Nothing is left under the temporary name
    private var isGone = false
    /// The old file is gone and this is all there is
    private var isOnlyCopy = false
    private var placing: Answer?

    private init(_ session: Session, handle: Data, path: Data, location: FileLocation, target: FileLocation, targetPath: Data,
                 disposition: WriteDisposition) {
        self.session = session
        self.handle = handle
        self.path = path
        self.location = location
        self.target = target
        self.targetPath = targetPath
        self.disposition = disposition
    }

    /// Someone forgot `abort`. The connection may live on, so at least try.
    deinit { if !isGone, !isOnlyCopy, placing == nil { remove() } }

    static func open(for target: FileLocation, _ targetPath: Data, _ disposition: WriteDisposition, size: Int64?, like source: Attributes? = nil,
                     _ session: Session) async throws -> StagedFile {
        let existing = try await checkTarget(targetPath, target, disposition, session)
        let folder = ServerPath.parent(targetPath)
        if let size, let space = try await session.spaceIfKnown(folder, target), space.available < size {
            throw FileSystemError(.quotaExceeded, at: target)
        }
        let name = ".nspace-partial-\(UUID().uuidString)", path = ServerPath.child(folder, Data(name.utf8))
        guard let remoteName = RemoteName(name), let parent = target.remote?.parent else { throw FileSystemError(.invalidRequest, at: target) }
        // From the first byte no more readable than the file it replaces, or was copied from
        let permissions = (existing?.type == FileType.file ? existing : source)?.permissions.map { $0 & 0o777 | 0o200 }
        do {
            let handle = try await session.open(.open, at: target, orElse: { $0.discard(path) }) {
                $0.add(path)
                $0.add(OpenFlags.write | OpenFlags.create | OpenFlags.exclusive)
                $0.add(Attributes(permissions: permissions))
            }
            let staged = StagedFile(session, handle: handle, path: path, location: .remote(parent.appending(remoteName)), target: target,
                                    targetPath: targetPath, disposition: disposition)
            staged.permissions = (existing?.type == FileType.file ? existing : source)?.permissions.map { $0 & 0o777 }
            return staged
        } catch let error as FileSystemError {
            throw await explainMissingParent(error, folder, target, session)
        }
    }

    private var permissions: UInt32?

    /// Puts the file in place. `size` is what it has to hold.
    func place(size: Int64, modified: Date?) async throws -> FileEntry {
        var wanted = Attributes(permissions: permissions)
        // A date the protocol cannot hold is left out, and the entry shows the one the file has
        if let modified, let seconds = UInt32(exactly: modified.timeIntervalSince1970.rounded(.down)) {
            wanted.modified = seconds
            wanted.accessed = seconds
        }
        // Sent together, for one wait
        let dated = wanted == Attributes() ? nil : session.send(.fsetstat) {
            $0.add(handle)
            $0.add(wanted)
        }
        // The old content is about to go, so the new one has to be on the disk and not only in the server's memory
        var synced: Answer?
        if case .replace = disposition, session.extensions.fsync { synced = session.extended("fsync@openssh.com") { $0.add(handle) } }
        let looked = session.send(.fstat) { $0.add(handle) }
        isClosed = true
        let closed = session.close(handle)
        // Not every server lets everyone set them. The entry returned tells what came of it.
        if let dated { _ = try await dated.reply(at: target) }
        if let synced, case .status(let status) = try await synced.reply(at: target), status.code != ServerStatus.ok,
           status.code != ServerStatus.unsupported { throw status.error(at: target) }
        let written = try await looked.attributes(at: target)
        // Some servers report a full disk only here
        try await closed.done(at: target)
        guard written.size ?? UInt64(size) == UInt64(size) else { throw FileSystemError(.serverFailure, at: target) }

        let existing = try await checkTarget(targetPath, target, disposition, session)
        try Task.checkCancellation()
        try await rename(over: existing)
        do {
            return try await session.attributes(targetPath, target, .stopsAfter(.seconds(1))).entry(target)
        } catch is CancellationError {
            // It is in place. Nothing changed it since the last look.
            return written.entry(target)
        } catch let error as FileSystemError {
            throw FileSystemError(error.code, at: target, effect: .unknown, detail: error.detail)
        }
    }

    private func rename(over existing: Attributes?) async throws {
        var isReplacing = false
        if case .replace(let expected) = disposition { isReplacing = existing != nil || expected == nil }
        if isReplacing, session.extensions.posixRename {
            try await finish(session.posixRename(path, targetPath), at: target)
            return
        }
        if isReplacing, existing != nil {
            // Two steps, which the missing `.atomicReplace` announces
            let removal = session.send(.remove, changes: true) { $0.add(targetPath) }
            do {
                let status = try await removal.changed(at: target)
                guard status.code == ServerStatus.ok || status.code == ServerStatus.noSuchFile else { throw status.error(at: target) }
            } catch {
                // Unless it is known that the old file stands, this one is not to be removed
                if (error as? FileSystemError)?.effect != FileSystemError.Effect.none { isOnlyCopy = true }
                throw isOnlyCopy ? strandedError(error) : error
            }
            isOnlyCopy = true
            do {
                try await finish(session.rename(path, targetPath), at: location)
            } catch {
                throw strandedError(error)
            }
            isOnlyCopy = false
            return
        }
        // OpenSSH does this one without ever overwriting
        do {
            try await finish(session.rename(path, targetPath), at: target)
        } catch let error as FileSystemError where error.code == .serverFailure && error.effect == .none {
            guard try await session.existing(targetPath, target) == nil else { throw FileSystemError(.alreadyExists, at: target) }
            throw error
        }
    }

    private func finish(_ answer: Answer, at place: FileLocation) async throws {
        placing = answer
        let status = try await answer.changed(at: place)
        placing = nil
        guard status.code == ServerStatus.ok else { throw status.error(at: place) }
        isGone = true
    }

    private func strandedError(_ error: any Error) -> FileSystemError {
        let error = error as? FileSystemError
        return FileSystemError(error?.code ?? .interrupted, at: location, effect: .unknown, detail: error?.detail)
    }

    /// Removes the file, also from a cancelled task. Throws when something may be left.
    func discard() async throws {
        guard !isGone else { return }
        if let placing {
            // The rename was sent and nobody knows its outcome. Only after it can the temporary name be judged.
            let status = try? await placing.value(.isIgnored, limit: Self.cleanupLimit)
            guard case .status(let status)? = status else { throw strandedError(FileSystemError(.interrupted)) }
            self.placing = nil
            if status.code == ServerStatus.ok {
                isGone = true
                isOnlyCopy = false
                return
            }
        }
        guard !isOnlyCopy else { throw strandedError(FileSystemError(.serverFailure)) }
        do {
            guard case .status(let status) = try await remove().value(.isIgnored, limit: Self.cleanupLimit) else {
                throw FileSystemError(.serverFailure)
            }
            guard status.code == ServerStatus.ok || status.code == ServerStatus.noSuchFile else { throw status.error(at: location) }
            isGone = true
        } catch {
            throw strandedError(error)
        }
    }

    @discardableResult
    private func remove() -> Answer {
        if !isClosed {
            isClosed = true
            _ = session.close(handle)
        }
        return session.discard(path)
    }
}

extension Session {
    @discardableResult
    fileprivate func discard(_ path: Data) -> Answer { send(.remove) { $0.add(path) } }

    /// Fails when the target exists
    func rename(_ path: Data, _ target: Data) -> Answer {
        send(.rename, changes: true) {
            $0.add(path)
            $0.add(target)
        }
    }

    /// Replaces the target in one step
    func posixRename(_ path: Data, _ target: Data) -> Answer {
        extended("posix-rename@openssh.com", changes: true) {
            $0.add(path)
            $0.add(target)
        }
    }
}

/// The server says "no such file" for a missing folder and for a file in its place
func explainMissingParent(_ error: FileSystemError, _ parent: Data, _ location: FileLocation, _ session: Session) async -> FileSystemError {
    guard error.code == .notFound || error.code == .serverFailure, error.effect == .none, session.isAlive,
          let above = try? await session.send(.stat, { $0.add(parent) }).attributes(at: location) else { return error }
    return above.type == FileType.folder ? error : FileSystemError(.wrongKind, at: location)
}

// MARK: - Writer

extension SFTPFileSystem {
    func openWriter(_ file: FileLocation, _ path: Data, _ options: WriteOptions) async throws -> any FileWriter {
        let session = try await session(at: file)
        return Writer(connector, try await StagedFile.open(for: file, path, options.disposition, size: options.size, session), options)
    }
}

private actor Writer: FileWriter {
    private enum State { case open, committing, committed, aborted }

    /// Requests on their way: a megabyte
    private static let window = 32

    private let connector: Connector
    private let staged: StagedFile
    private let options: WriteOptions
    private var state = State.open
    private var pending: [Answer] = []
    private var offset: UInt64 = 0
    /// After an error the content has a gap, so it can only be given up
    private var failure: (any Error)?

    init(_ connector: Connector, _ staged: StagedFile, _ options: WriteOptions) {
        self.connector = connector
        self.staged = staged
        self.options = options
    }

    func write(_ data: Data) async throws {
        guard state == .open else { throw FileSystemError(.invalidRequest, at: staged.target) }
        if let failure { throw failure }
        do {
            try Task.checkCancellation()
            var start = data.startIndex
            while start < data.endIndex {
                while pending.count >= Self.window { try await settleFirst() }
                guard state == .open else { throw FileSystemError(.invalidRequest, at: staged.target) }
                let end = min(data.endIndex, start + staged.session.chunkSize), place = offset
                pending.append(staged.session.send(.write) {
                    $0.add(staged.handle)
                    $0.add(place)
                    $0.add(Data(data[start..<end]))
                })
                offset += UInt64(end - start)
                start = end
            }
        } catch {
            failure = error
            throw error
        }
    }

    private func settleFirst() async throws {
        guard let first = pending.first else { return }
        do {
            try await first.done(at: staged.target)
        } catch let error as FileSystemError where error.code == .serverFailure && staged.session.isAlive {
            // SFTP has no word for a full disk, and some file systems stop with a few megabytes left
            if let folder = staged.target.remote?.parent, let path = path(of: folder),
               let space = try await staged.session.spaceIfKnown(path, staged.target), space.available < 16 << 20 {
                throw FileSystemError(.quotaExceeded, at: staged.target)
            }
            throw error
        }
        if !pending.isEmpty { pending.removeFirst() }
    }

    private func path(of folder: RemoteLocation) -> Data? {
        folder.components.reduce(ServerPath.root as Data?) { path, component in
            path.flatMap { path in ServerName.bytes(component).map { ServerPath.child(path, $0) } }
        }
    }

    func commit() async throws -> FileEntry {
        guard state == .open else { throw FileSystemError(.invalidRequest, at: staged.target) }
        state = .committing
        if let failure { throw failure }
        if let size = options.size, size != Int64(offset) { throw FileSystemError(.invalidRequest, at: staged.target) }
        try Task.checkCancellation()
        while !pending.isEmpty { try await settleFirst() }
        let entry = try await staged.place(size: Int64(offset), modified: options.modified)
        state = .committed
        return entry
    }

    func abort() async throws {
        guard state != .committed else { return }
        state = .aborted
        try await staged.discard()
    }
}
