import Foundation
import NSpaceContracts

/// Sole Commit Owner of the edits of remote files (actor serial commits). Directory and providers are constructor-injected (Axiom 2).
public actor RemoteEdits {
    private struct Slot {
        var record: EditRecord
        var state: RemoteEditState
        /// The upload, download or removal that is running
        var work: UUID?
        /// Looks at the copy are numbered: a slow one must not undo what a later one found
        var looksBegun = 0
        var lookShown = 0
        var isBusy: Bool { work != nil }
    }

    private enum Goal {
        /// Replace the file being edited, if this finds nothing against it
        case replace((EditRecord, Fingerprint, any FileSystemProvider) async throws -> Finding)
        /// Make a new file. `isReturning`: in the place of the one that was removed
        case create(FileLocation, isReturning: Bool)
    }

    private enum Finding {
        /// The server has what the edit started from. Replace this version.
        case unchanged(ContentVersion?)
        /// The server has the new content already
        case arrived(FileEntry)
        case conflict(RemoteEditConflict)
    }

    private static let chunk = 1 << 20

    private let storage: EditStorage
    private let resolver: any FileSystemResolving
    private let comparisonLimit: Int64
    private var slots: [UUID: Slot] = [:]
    private var loading: Task<EditStorage.Loaded, any Error>?
    private var isLoaded = false
    private var problems: [RemoteEditsError] = []
    private var observers: [UUID: AsyncStream<[RemoteEdit]>.Continuation] = [:]

    /// `comparisonLimit`: where the server cannot tell whether a file changed, files up to this size are read again before
    /// they are replaced. For a larger one the user is asked.
    public init(directory: URL, resolver: any FileSystemResolving, comparisonLimit: Int64 = 20 << 20) {
        storage = EditStorage(root: directory)
        self.resolver = resolver
        self.comparisonLimit = comparisonLimit
    }

    // MARK: What there is

    /// Every edit, oldest first, with those of an earlier launch
    public func edits() async throws -> [RemoteEdit] {
        try await ensureLoaded()
        return list()
    }

    /// The edits now, and after every change
    public func updates() async throws -> AsyncStream<[RemoteEdit]> {
        try await ensureLoaded()
        let (stream, continuation) = AsyncStream.makeStream(of: [RemoteEdit].self, bufferingPolicy: .bufferingNewest(1))
        let key = UUID()
        observers[key] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(key) } }
        continuation.yield(list())
        return stream
    }

    /// Hands over, once, what went wrong while loading: edits whose files were kept but cannot be shown
    public func takeProblems() async throws -> [RemoteEditsError] {
        try await ensureLoaded()
        defer { problems = [] }
        return problems
    }

    private func removeObserver(_ key: UUID) { observers[key] = nil }

    private func list() -> [RemoteEdit] {
        slots.values.map(edit).sorted { ($0.openedAt, $0.id.uuidString) < ($1.openedAt, $1.id.uuidString) }
    }

    private func edit(_ slot: Slot) -> RemoteEdit {
        RemoteEdit(id: slot.record.id, location: slot.record.location, fileURL: storage.copy(of: slot.record),
                   openedAt: slot.record.openedAt, state: slot.state)
    }

    private func publish() {
        let edits = list()
        for observer in observers.values { observer.yield(edits) }
    }

    private func ensureLoaded() async throws {
        guard !isLoaded else { return }
        let storage = storage
        let task = loading ?? Task { try await offPool { try storage.load() } }
        loading = task
        do {
            let loaded = try await task.value
            // Several callers can wait for one load
            guard !isLoaded else { return }
            isLoaded = true
            for (record, copy) in loaded.records { slots[record.id] = Slot(record: record, state: Self.state(record, copy: copy)) }
            problems = loaded.damaged.map {
                RemoteEditsError(.damaged, "An edited file could not be read (\($0.reason)). It was kept at \($0.folder.path).")
            }
        } catch {
            loading = nil
            throw RemoteEditsError(.storage, "The files being edited could not be read: \(error.localizedDescription)")
        }
    }

    /// Decided by the content of the copy. The manifest only adds what the server said.
    private static func state(_ record: EditRecord, copy: Fingerprint?) -> RemoteEditState {
        guard let copy else { return .failed(failure(missingCopy(record))) }
        if copy == record.base.content, record.sent.isEmpty { return .clean }
        switch record.trouble {
        case .conflict(let conflict): return .conflict(conflict)
        case .failed(let failure): return .failed(failure)
        case nil: return .dirty
        }
    }

    // MARK: Opening

    /// Downloads a file to edit it. One that is open already is not downloaded again, unless it is unchanged here and
    /// newer on the server.
    public func open(_ file: FileLocation, progress: RemoteEditProgress? = nil) async throws -> RemoteEdit {
        try await ensureLoaded()
        // Works offline: unsent changes have to stay within reach
        if let id = id(of: file), try await look(at: id).hasUnsentChanges, try await !isCopyMissing(id) { return try await marked(id) }
        guard file.remote != nil else { throw FileSystemError(.invalidRequest, at: file) }
        let provider = try await resolver.provider(for: file)
        let entry = try await provider.stat(file)
        guard entry.kind == .file, let name = entry.location.remote?.name else { throw FileSystemError(.wrongKind, at: file) }
        if let id = id(of: entry.location) {
            // A copy that is gone has nothing left to send
            if try await !isCopyMissing(id) {
                let edit = try await look(at: id)
                guard !edit.hasUnsentChanges, !Self.isSame(entry.version, slots[id]?.record.base.version) else { return try await marked(id) }
            }
            return try await refresh(id, provider, progress, keepingChanges: true)
        }

        let id = UUID(), storage = storage
        let folder: URL
        do {
            folder = try await offPool { try storage.makePartial(id) }
        } catch {
            throw Self.storageError(name, error)
        }
        do {
            let base = EditStorage.newBaseName()
            let (current, content) = try await download(entry.location, provider, to: folder.appendingPathComponent(base.value), name, progress)
            let record = EditRecord(id: id, location: current.location, fileName: RemoteName(sanitizing: name.local), openedAt: Date(),
                                    base: .init(version: current.version, content: content, file: base))
            do { try await offPool { try storage.prepare(folder, for: record) } } catch { throw Self.storageError(name, error) }
            // Two clicks on one file: the first download to finish is the one that counts
            if let other = self.id(of: current.location) {
                try? FileManager.default.removeItem(at: folder)
                return edit(slots[other]!)
            }
            do { try storage.adopt(folder, as: record) } catch { throw Self.storageError(name, error) }
            slots[id] = Slot(record: record, state: .clean)
            publish()
            return edit(slots[id]!)
        } catch {
            // Nobody has seen this folder. What is left is removed at the next launch.
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Ready to be handed to an app: with the mark of a download, which a save can have taken off
    private func marked(_ id: UUID) async throws -> RemoteEdit {
        guard let slot = slots[id] else { throw Self.unknownEdit }
        let file = storage.copy(of: slot.record)
        do { try await offPool { try EditStorage.quarantineIfUnmarked(file) } } catch { throw Self.storageError(slot.record.fileName, error) }
        guard let now = slots[id] else { throw Self.unknownEdit }
        return edit(now)
    }

    private func isCopyMissing(_ id: UUID) async throws -> Bool {
        guard let slot = slots[id], !slot.isBusy else { return false }
        let file = storage.copy(of: slot.record)
        do { return try await offPool { try EditStorage.stamp(file) } == nil } catch { throw Self.storageError(slot.record.fileName, error) }
    }

    private func id(of file: FileLocation) -> UUID? { slots.first { $0.value.record.location == file }?.key }

    /// Equal weak versions prove nothing
    private static func isSame(_ a: ContentVersion?, _ b: ContentVersion?) -> Bool { a != nil && a == b && a?.strength == .strong }

    private func download(_ file: FileLocation, _ provider: any FileSystemProvider, to url: URL?, _ name: RemoteName,
                          _ progress: RemoteEditProgress?) async throws -> (entry: FileEntry, content: Fingerprint) {
        let reader = try await provider.read(file, range: .all, expecting: nil)
        do {
            let sink: ContentSink
            do { sink = try ContentSink(file: url) } catch { throw Self.storageError(name, error) }
            while let data = try await reader.read(upTo: Self.chunk) {
                do { try await offPool { try sink.add(data) } } catch { throw Self.storageError(name, error) }
                progress?(sink.count, reader.entry.size)
                try Task.checkCancellation()
            }
            await reader.close()
            // A copy cut short would later be sent back as if the user had shortened the file
            guard reader.entry.size == nil || reader.entry.size == sink.count else { throw FileSystemError(.interrupted, at: file) }
            do { return (reader.entry, try sink.finish()) } catch { throw Self.storageError(name, error) }
        } catch {
            await reader.close()
            throw error
        }
    }

    /// Puts the server's present content in place of the copy
    private func refresh(_ id: UUID, _ provider: any FileSystemProvider, _ progress: RemoteEditProgress?,
                         keepingChanges: Bool) async throws -> RemoteEdit {
        var (record, work) = try begin(id)
        defer { end(id, work) }
        let storage = storage, base = EditStorage.newBaseName(), old = record.base.file
        do {
            var expected = EditStorage.Expected.anything
            if keepingChanges {
                do { expected = .unchanged(try await examine(record).stamp) } catch let error as RemoteEditsError where error.kind == .missingCopy {
                    expected = .missing
                }
            }
            let (entry, content) = try await download(record.location, provider, to: storage.folder(id).appendingPathComponent(base.value),
                                                      record.fileName, progress)
            // The copy first. After a crash in between it equals what the server has, and nothing is sent. The other way
            // round the old content would pass for an edit of the new version, and would replace it.
            let isReplaced: Bool
            do {
                isReplaced = try await offPool { [record, expected] in try storage.replaceCopy(of: record, with: base, if: expected) }
            } catch {
                throw Self.storageError(record.fileName, error)
            }
            guard isReplaced else {
                storage.removeBase(base, of: record)
                end(id, work)
                return try await look(at: id)
            }
            record.location = entry.location
            record.base = .init(version: entry.version, content: content, file: base)
            record.sent = []
            record.trouble = nil
            slots[id]!.record = record
            try save(record)
            storage.removeBase(old, of: record)
        } catch {
            if slots[id]?.record.base.file != base { storage.removeBase(base, of: record) }
            throw error
        }
        end(id, work)
        return try await look(at: id)
    }

    // MARK: Changes on this Mac

    /// Something happened in `folderToWatch`. Reads the copy again and says how it stands.
    @discardableResult
    public func noteChange(_ id: UUID) async throws -> RemoteEdit {
        try await ensureLoaded()
        return try await look(at: id)
    }

    @discardableResult
    private func look(at id: UUID) async throws -> RemoteEdit {
        guard let slot = slots[id] else { throw Self.unknownEdit }
        // The upload looks again when it is finished
        guard !slot.isBusy else { return edit(slot) }
        slots[id]!.looksBegun += 1
        let look = slots[id]!.looksBegun
        let state: RemoteEditState
        do {
            state = Self.state(slot.record, copy: try await examine(slot.record).content)
            // Also for whoever opens the copy without `open`, which insists on it
            let file = storage.copy(of: slot.record)
            try? await offPool { try EditStorage.quarantineIfUnmarked(file) }
        } catch let error as RemoteEditsError where error.kind == .missingCopy {
            state = .failed(Self.failure(error))
        }
        guard let now = slots[id] else { throw Self.unknownEdit }
        if now.lookShown < look, !now.isBusy {
            slots[id]!.lookShown = look
            slots[id]!.state = state
            if now.state != state { publish() }
        }
        return edit(slots[id]!)
    }

    private func examine(_ record: EditRecord) async throws -> (content: Fingerprint, stamp: EditStorage.Stamp) {
        let file = storage.copy(of: record)
        do {
            guard let found = try await offPool({ try EditStorage.read(file) }) else { throw Self.missingCopy(record) }
            return found
        } catch let error as RemoteEditsError {
            throw error
        } catch {
            throw Self.storageError(record.fileName, error)
        }
    }

    // MARK: Sending

    /// Sends the changes, if the server still has the version they were made on. The state of the result says how it went:
    /// `.clean`, `.dirty` when the file was saved again meanwhile, `.conflict` or `.failed`. The local copy stays in any case.
    public func upload(_ id: UUID, progress: RemoteEditProgress? = nil) async throws -> RemoteEdit {
        try await ensureLoaded()
        return try await send(id, .replace(compare), progress)
    }

    /// After a conflict, and when the user said so: replaces what the server has. A version newer than the one the conflict
    /// was about is a new conflict.
    public func overwrite(_ id: UUID, progress: RemoteEditProgress? = nil) async throws -> RemoteEdit {
        try await ensureLoaded()
        guard let slot = slots[id] else { throw Self.unknownEdit }
        guard case .conflict(let conflict) = slot.state else { throw Self.noConflict }
        guard conflict.kind == .removed, let remote = slot.record.location.remote, let name = remote.name, let parent = remote.parent else {
            return try await send(id, .replace { _, _, _ in .unchanged(conflict.version) }, progress)
        }
        // The item is gone, and its id with it
        return try await send(id, .create(.remote(parent.appending(name)), isReturning: true), progress)
    }

    /// Sends the changes as a new file next to the old one, and goes on with that file. A name that is taken is a failure
    /// with `.alreadyExists`.
    public func uploadCopy(_ id: UUID, named name: RemoteName, progress: RemoteEditProgress? = nil) async throws -> RemoteEdit {
        try await ensureLoaded()
        guard let parent = slots[id]?.record.location.remote?.parent else { throw Self.unknownEdit }
        return try await send(id, .create(.remote(parent.appending(name)), isReturning: false), progress)
    }

    /// Gives up the changes made here and takes what the server has. The app asks before.
    public func takeServerVersion(_ id: UUID, progress: RemoteEditProgress? = nil) async throws -> RemoteEdit {
        try await ensureLoaded()
        guard let record = slots[id]?.record else { throw Self.unknownEdit }
        return try await refresh(id, try await resolver.provider(for: record.location), progress, keepingChanges: false)
    }

    private func begin(_ id: UUID) throws -> (record: EditRecord, work: UUID) {
        guard let slot = slots[id] else { throw Self.unknownEdit }
        guard !slot.isBusy else { throw Self.busy(slot.record) }
        let work = UUID()
        slots[id]!.work = work
        return (slot.record, work)
    }

    private func end(_ id: UUID, _ work: UUID) {
        if slots[id]?.work == work { slots[id]!.work = nil }
    }

    private func send(_ id: UUID, _ goal: Goal, _ progress: RemoteEditProgress?) async throws -> RemoteEdit {
        let (record, work) = try begin(id)
        defer { end(id, work) }
        slots[id]!.state = .uploading
        publish()
        var trouble: EditRecord.Trouble?
        var cancellation: CancellationError?
        do {
            trouble = try await transmit(record, goal, progress)
        } catch let error as CancellationError {
            trouble = record.trouble
            cancellation = error
        } catch {
            trouble = .failed(Self.failure(error))
        }
        slots[id]!.record.trouble = trouble
        do {
            try save(slots[id]!.record)
        } catch {
            // Without this the manifest still says what was sent, so the next launch finds out by itself
            if trouble == nil { slots[id]!.record.trouble = .failed(Self.failure(error)) }
        }
        end(id, work)
        // Also publishes the end of `.uploading`
        let edit: RemoteEdit
        do {
            edit = try await look(at: id)
        } catch {
            slots[id]?.state = .failed(Self.failure(error))
            publish()
            throw error
        }
        if let cancellation { throw cancellation }
        return edit
    }

    /// Returns the conflict or the failure to record, or nil when the server has the content
    private func transmit(_ before: EditRecord, _ goal: Goal, _ progress: RemoteEditProgress?) async throws -> EditRecord.Trouble? {
        let id = before.id, storage = storage
        let snapshot: (file: RemoteName, content: Fingerprint)?
        do {
            snapshot = try await offPool { try storage.snapshot(before) }
        } catch {
            throw Self.storageError(before.fileName, error)
        }
        guard let (file, content) = snapshot else { throw Self.missingCopy(before) }
        defer { if slots[id]?.record.base.file != file { storage.removeBase(file, of: before) } }
        if case .replace = goal, content == before.base.content, before.sent.isEmpty { return nil }

        let provider = try await resolver.provider(for: before.location)
        let destination: FileLocation
        var disposition = WriteDisposition.createNew
        // Errors that mean someone else was faster, between the look and the end of the upload
        var conflicting: Set<FileSystemError.Code> = []
        switch goal {
        case .replace(let check):
            destination = before.location
            conflicting = [.changed]
            switch try await check(before, content, provider) {
            case .conflict(let conflict): return .conflict(conflict)
            case .arrived(let entry): return try arrived(id, entry, content, file)
            case .unchanged(let version): disposition = .replace(expecting: version)
            }
        case .create(let target, let isReturning):
            destination = target
            if isReturning { conflicting = [.changed, .alreadyExists] }
            if let entry = try await earlierArrival(before, content, provider, at: target) {
                if entry.isCurrent { return try arrived(id, entry.entry, content, file) }
                disposition = .replace(expecting: entry.entry.version)
            }
        }

        // On disk before the first byte leaves: after a crash this is how to recognise our own content on the server
        slots[id]!.record.sent.append(.init(content: content, target: destination))
        do {
            try save(slots[id]!.record)
        } catch {
            slots[id]!.record.sent.removeLast()
            throw error
        }
        let url = storage.folder(id).appendingPathComponent(file.value)
        let outcome = await stream(url, content, to: destination, disposition, provider, before.fileName, progress)
        switch outcome.result {
        case .success(let entry):
            return try arrived(id, entry, content, file)
        case .failure(let error):
            let isUncertain = outcome.wasCommitted && (error as? FileSystemError)?.effect != FileSystemError.Effect.none
            if !isUncertain { slots[id]!.record.sent.removeLast() }
            guard let error = error as? FileSystemError else {
                guard outcome.leftovers else { throw error }
                let failure = RemoteEditsError(.leftovers, "Part of “\(before.fileName.display)” may still be on the server.")
                return .failed(Self.failure(failure, mayHaveArrived: isUncertain, mayHaveLeftovers: true))
            }
            if isUncertain {
                // The answer was lost. If the server can be asked, it may have the content already.
                if let entry = try? await provider.stat(destination), entry.size == nil || entry.size == content.size,
                   let found = try? await download(entry.location, provider, to: nil, before.fileName, nil), found.content == content {
                    return try arrived(id, found.entry, content, file)
                }
            } else if conflicting.contains(error.code), let entry = try? await provider.stat(destination) {
                // If the server does not say what is there now, this stays a failure: `overwrite` needs to know the version
                slots[id]!.record.location = entry.location
                return .conflict(Self.conflict(.changed, entry))
            }
            return .failed(Self.failure(error, mayHaveArrived: isUncertain, mayHaveLeftovers: outcome.leftovers))
        }
    }

    private struct Outcome {
        var result: Result<FileEntry, any Error>
        var wasCommitted = false
        var leftovers = false
    }

    private func stream(_ file: URL, _ content: Fingerprint, to target: FileLocation, _ disposition: WriteDisposition,
                        _ provider: any FileSystemProvider, _ name: RemoteName, _ progress: RemoteEditProgress?) async -> Outcome {
        var outcome = Outcome(result: .failure(CancellationError()))
        var writer: (any FileWriter)?
        do {
            let handle: FileHandle
            do { handle = try FileHandle(forReadingFrom: file) } catch { throw Self.storageError(name, error) }
            defer { try? handle.close() }
            let open = try await provider.write(target, options: WriteOptions(disposition: disposition, size: content.size))
            writer = open
            var done: Int64 = 0
            while true {
                let data: Data?
                do { data = try await offPool { try handle.read(upToCount: Self.chunk) } } catch { throw Self.storageError(name, error) }
                guard let data, !data.isEmpty else { break }
                try await open.write(data)
                done += Int64(data.count)
                progress?(done, content.size)
                try Task.checkCancellation()
            }
            outcome.wasCommitted = true
            outcome.result = .success(try await open.commit())
        } catch {
            outcome.result = .failure(error)
            do { try await writer?.abort() } catch { outcome.leftovers = true }
        }
        return outcome
    }

    /// The server has the content: from now on this is what the edit started from
    private func arrived(_ id: UUID, _ entry: FileEntry, _ content: Fingerprint, _ file: RemoteName) throws -> EditRecord.Trouble? {
        var record = slots[id]!.record
        let old = record.base.file
        record.location = entry.location
        record.base = .init(version: entry.version, content: content, file: file)
        record.sent = []
        record.trouble = nil
        slots[id]!.record = record
        try save(record)
        storage.removeBase(old, of: record)
        return nil
    }

    // MARK: Looking at the server

    /// Whether the file is still what the edit started from. By its version where that proves something, else by its content.
    private func compare(_ record: EditRecord, _ content: Fingerprint, _ provider: any FileSystemProvider) async throws -> Finding {
        let entry: FileEntry
        do {
            entry = try await provider.stat(record.location)
        } catch let error as FileSystemError where error.code == .notFound {
            return .conflict(Self.conflict(.removed, nil))
        }
        guard entry.kind == .file else { return .conflict(Self.conflict(.changed, entry)) }
        if Self.isSame(entry.version, record.base.version) { return .unchanged(entry.version) }

        let sent = record.sent.filter { $0.target == record.location }.map(\.content)
        // Reading it again only helps if it can be something we know
        if let size = entry.size, !(sent + [record.base.content, content]).contains(where: { $0.size == size }) {
            return .conflict(Self.conflict(.changed, entry))
        }
        let isOurs = sent.contains { entry.size == nil || $0.size == entry.size }
        if !isOurs, (entry.size ?? .max) > comparisonLimit {
            let isDifferent = entry.version != nil && record.base.version != nil && entry.version != record.base.version
            return .conflict(Self.conflict(isDifferent ? .changed : .possiblyChanged, entry))
        }
        let found = try await download(entry.location, provider, to: nil, record.fileName, nil)
        if found.content == content { return .arrived(found.entry) }
        if found.content == record.base.content || sent.contains(found.content) { return .unchanged(found.entry.version) }
        return .conflict(Self.conflict(.changed, found.entry))
    }

    /// What an earlier attempt to make this new file left there, if its answer was lost
    private func earlierArrival(_ record: EditRecord, _ content: Fingerprint, _ provider: any FileSystemProvider,
                                at target: FileLocation) async throws -> (entry: FileEntry, isCurrent: Bool)? {
        let sent = record.sent.filter { $0.target == target }.map(\.content)
        guard !sent.isEmpty else { return nil }
        do {
            let entry = try await provider.stat(target)
            guard entry.kind == .file, sent.contains(where: { entry.size == nil || $0.size == entry.size }) else { return nil }
            let found = try await download(entry.location, provider, to: nil, record.fileName, nil)
            return sent.contains(found.content) ? (found.entry, found.content == content) : nil
        } catch let error as FileSystemError where error.code == .notFound {
            return nil
        }
    }

    private static func conflict(_ kind: RemoteEditConflict.Kind, _ entry: FileEntry?) -> RemoteEditConflict {
        RemoteEditConflict(kind: kind, version: entry?.version, size: entry?.size, modified: entry?.modified)
    }

    // MARK: Closing

    /// Ends an edit and removes its copy. Refused while the server lacks something the copy has.
    public func close(_ id: UUID) async throws {
        try await ensureLoaded()
        let (record, work) = try begin(id)
        defer { end(id, work) }
        let storage = storage
        let (content, stamp) = try await examine(record)
        let others: [String]
        do {
            others = try await offPool { try storage.otherFiles(of: record) }
        } catch {
            throw Self.storageError(record.fileName, error)
        }
        guard others.isEmpty else {
            throw RemoteEditsError(.otherFiles, "Other files were saved next to “\(record.fileName.display)”: \(others.map(UntrustedText.display).joined(separator: ", "))")
        }
        guard content == record.base.content, record.sent.isEmpty, try remove(record, ifStill: stamp) else {
            end(id, work)
            try await look(at: id)
            throw RemoteEditsError(.unsent, "“\(record.fileName.display)” has changes that are not on the server.")
        }
    }

    /// Files an app saved next to the copy. They are never sent, and go with `discard`, so the question names them.
    public func otherFiles(_ id: UUID) async throws -> [String] {
        try await ensureLoaded()
        guard let record = slots[id]?.record else { throw Self.unknownEdit }
        let storage = storage
        do {
            return try await offPool { try storage.otherFiles(of: record) }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            throw Self.storageError(record.fileName, error)
        }
    }

    /// Removes the copy with its changes. This cannot be undone, so the app asks before.
    public func discard(_ id: UUID) async throws {
        try await ensureLoaded()
        let (record, work) = try begin(id)
        defer { end(id, work) }
        _ = try remove(record, ifStill: nil)
    }

    private func remove(_ record: EditRecord, ifStill stamp: EditStorage.Stamp?) throws -> Bool {
        do {
            guard try storage.remove(record, ifStill: stamp) else { return false }
        } catch {
            throw Self.storageError(record.fileName, error)
        }
        slots[record.id] = nil
        publish()
        return true
    }

    // MARK: Errors

    private func save(_ record: EditRecord) throws {
        do { try storage.save(record) } catch { throw Self.storageError(record.fileName, error) }
    }

    private static func storageError(_ name: RemoteName, _ error: any Error) -> any Error {
        if error is CancellationError || error is RemoteEditsError { return error }
        return RemoteEditsError(.storage, "The local copy of “\(name.display)” could not be read or saved: \(error.localizedDescription)")
    }

    private static func missingCopy(_ record: EditRecord) -> RemoteEditsError {
        RemoteEditsError(.missingCopy, "The local copy of “\(record.fileName.display)” is gone.")
    }

    private static func busy(_ record: EditRecord) -> RemoteEditsError {
        RemoteEditsError(.busy, "“\(record.fileName.display)” is still being transferred.")
    }

    private static let unknownEdit = RemoteEditsError(.unknownEdit, "This file is no longer open for editing.")
    private static let noConflict = RemoteEditsError(.noConflict, "There is no conflict to settle for this file.")

    private static func failure(_ error: any Error, mayHaveArrived: Bool = false, mayHaveLeftovers: Bool = false) -> RemoteEditFailure {
        RemoteEditFailure(rawCode: (error as? FileSystemError)?.code.rawValue, message: error.localizedDescription,
                          mayHaveArrived: mayHaveArrived, mayHaveLeftovers: mayHaveLeftovers)
    }
}
