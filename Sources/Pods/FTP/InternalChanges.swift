import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: what changes something. Each change is sent once. When its answer is lost, NSpace looks, and never sends it again.

/// Whether the caller of a change has gone, while the change goes on for a moment
final class Grace: Sendable {
    private let state = Locked((isCancelled: false, isOver: false))
    var isCancelled: Bool { state.withLock { $0.isCancelled } }
    fileprivate func cancel() { state.withLock { $0.isCancelled = true } }
    fileprivate func end() { state.withLock { $0.isOver = true } }
    /// Under the lock, so that a connection that was given back is not dropped under its next user
    fileprivate func unlessOver(_ body: () -> Void) { state.withLock { if !$0.isOver { body() } } }
}

/// Runs the body to its end, even when the caller is cancelled. A second later the connection is dropped, which ends it.
func outlasting<T: Sendable>(_ control: Control, _ limit: Duration, _ body: @escaping @Sendable (Grace) async throws -> T) async throws -> T {
    try Task.checkCancellation()
    let grace = Grace()
    let work = Task.detached {
        defer { grace.end() }
        return try await body(grace)
    }
    return try await withTaskCancellationHandler { try await work.value } onCancel: {
        grace.cancel()
        Task.detached {
            try await Task.sleep(for: limit)
            grace.unlessOver { control.drop() }
        }
    }
}

extension FTP {
    func passing<T>(_ body: () async throws -> T) async throws -> T {
        try await gate.enter()
        defer { gate.leave() }
        try Task.checkCancellation()
        return try await body()
    }

    /// Something that only looks
    func visit<T: Sendable>(_ location: FileLocation, _ body: @escaping @Sendable (Control) async throws -> T) async throws -> T {
        try await passing {
            let control = try await pool.borrow()
            defer { pool.giveBack(control) }
            do {
                let answer = try await outlasting(control, .milliseconds(300)) { _ in try await body(control) }
                try Task.checkCancellation()
                return answer
            } catch {
                try Task.checkCancellation()
                throw error
            }
        }
    }

    func change<T: Sendable>(_ location: FileLocation, _ body: @escaping @Sendable (Control, Grace) async throws -> T) async throws -> T {
        try await passing {
            let control = try await pool.borrow()
            defer { pool.giveBack(control) }
            return try await outlasting(control, .seconds(1)) { try await body(control, $0) }
        }
    }

    // MARK: Moving

    func moveItem(_ item: Place, to target: Place, _ disposition: WriteDisposition, _ control: Control, _ grace: Grace) async throws -> FileEntry {
        let source = try await control.entry(item)
        if item.path == target.path { return source }
        guard let existing = try await control.find(target) else {
            try await control.rename(item, to: target)
            return try await control.result(target)
        }
        if try await isOtherSpelling(item, of: target, control) {
            // The item itself is in the way, so it goes by way of a third name
            let between = item.beside(".nspace-moving-")
            try await control.rename(item, to: between)
            do {
                try await control.rename(between, to: target)
            } catch {
                guard !((error as? FileSystemError)?.effect == FileSystemError.Effect.none), !control.isAlive else {
                    // Refused, so nothing happened and the way back is free
                    do { try await control.rename(between, to: item) } catch { throw Self.stranded(error, at: between) }
                    throw error
                }
                throw Self.stranded(error, at: between)
            }
            return try await control.result(target)
        }
        try Control.check(existing, disposition)
        guard source.kind != .folder else { throw FileSystemError(.wrongKind, at: target.location) }
        return try await replace(target, with: item, size: source.kind == .file ? source.size : nil, control, grace)
    }

    /// Whether the target is the item itself, found under a name with other letter case or accents: with two items the folder holds both
    private func isOtherSpelling(_ item: Place, of target: Place, _ control: Control) async throws -> Bool {
        guard item.remote.overlapKey == target.remote.overlapKey, item.parent.path == target.parent.path else { return false }
        return try await !control.rows(of: target.parent).rows.contains { $0.name == target.name }
    }

    static func stranded(_ error: any Error, at place: Place, detail: String? = nil) -> FileSystemError {
        let error = error as? FileSystemError
        return FileSystemError(error?.code ?? .interrupted, at: place.location, effect: .unknown, detail: detail ?? error?.detail)
    }

    /// Puts `source` in the place of a file that exists, and returns what is there then.
    ///
    /// Servers differ in what a rename does to a file that is in the way: it is replaced, or refused, or deleted first. So none is ever in
    /// the way: the old file gets a hidden name, which every server can do that can rename at all, and is deleted once the new one was
    /// seen in its place. An error with an effect of `.none` means that the old file is where it was, and `source` too.
    func replace(_ target: Place, with source: Place, size: Int64?, _ control: Control, _ grace: Grace) async throws -> FileEntry {
        let old = target.beside(".nspace-old-")
        do {
            try await control.rename(target, to: old)
        } catch let error as FileSystemError where error.effect == .unknown {
            throw await recover(error, target, source, old, grace) ?? Self.stranded(error, at: source, detail: Message.oldKept(as: old.remote.name?.value ?? ""))
        }
        var isLost = false
        do {
            try await control.rename(source, to: target)
        } catch let error as FileSystemError {
            if error.effect == .none, control.isAlive, (try? await control.rename(old, to: target)) != nil { throw error }
            isLost = true
            // On a connection that still works, or on a new one, where a look tells what became of it
            if let certain = await recover(error, target, source, old, grace) { throw certain }
            guard let found = await look(target, grace), let size, found.size == size, await look(source, grace) == nil else {
                throw Self.stranded(error, at: source, detail: Message.oldKept(as: old.remote.name?.value ?? ""))
            }
        }
        let entry: FileEntry
        if !isLost {
            do { entry = try await control.entry(target) } catch { throw Self.stranded(error, at: target, detail: Message.oldKept(as: old.remote.name?.value ?? "")) }
        } else if let found = await look(target, grace) {
            entry = found
        } else {
            throw Self.stranded(FileSystemError(.interrupted), at: target, detail: Message.oldKept(as: old.remote.name?.value ?? ""))
        }
        guard size == nil || entry.size == nil || entry.size == size else {
            throw FileSystemError(.serverFailure, at: target.location, effect: .unknown, detail: Message.oldKept(as: old.remote.name?.value ?? ""))
        }
        // Its name is ours alone, so this one may be sent again. The replacement stands even if the hidden copy cannot be removed.
        await remove(old, control, grace)
        return entry
    }

    /// After a lost answer: gives the old file its name back if the name is free. Returns the error to throw once it is certain that the
    /// old file is where it was, and nil when it is not.
    private func recover(_ error: FileSystemError, _ target: Place, _ source: Place, _ old: Place, _ grace: Grace) async -> FileSystemError? {
        let restored = await afresh(grace) { control in
            guard try await control.find(source) != nil else { return false }
            if try await control.find(target) != nil {
                // Nothing else can have moved it back, or it never moved
                return try await control.find(old) == nil
            }
            guard try await control.find(old) != nil else { return false }
            try await control.rename(old, to: target)
            return true
        }
        return restored == true ? FileSystemError(error.code, at: target.location, retryAfter: error.retryAfter, detail: error.detail) : nil
    }

    private func look(_ place: Place, _ grace: Grace?) async -> FileEntry? {
        await afresh(grace) { try await $0.find(place) } ?? nil
    }

    /// On another connection, since that of the caller broke. nil when that did not work either.
    func afresh<T: Sendable>(_ grace: Grace?, _ body: @escaping @Sendable (Control) async throws -> T) async -> T? {
        try? await inOwnTime(grace?.isCancelled == true ? .seconds(3) : patience.cleaning) { [pool] in
            let control = try await pool.borrow()
            defer { pool.giveBack(control) }
            return try await body(control)
        }
    }

    /// Removes a file whose name nobody else has. False when it may still be there.
    @discardableResult
    func remove(_ place: Place, _ control: Control, _ grace: Grace?) async -> Bool {
        if control.isAlive, (try? await control.discard(place)) == true { return true }
        return await afresh(grace) { try await $0.discard(place) } ?? false
    }
}

extension Control {
    /// What may be replaced, and in which version
    static func check(_ existing: FileEntry, _ disposition: WriteDisposition) throws {
        guard case .replace(let expected) = disposition else { throw FileSystemError(.alreadyExists, at: existing.location) }
        guard existing.kind != .folder else { throw FileSystemError(.wrongKind, at: existing.location) }
        guard expected == nil || expected == existing.version else { throw FileSystemError(.changed, at: existing.location) }
    }

    /// To a name that was just found to be free
    func rename(_ item: Place, to target: Place) async throws {
        let first = try await ask("RNFR", item.path, at: item.location)
        guard first.wantsMore else { throw first.isDone ? FileSystemError(.serverFailure, at: item.location, detail: first.text) : first.error(at: item.location) }
        let second = try await ask("RNTO", target.path, at: target.location, isChange: true, within: patience.work)
        guard !second.isDone else { return }
        throw try await refusal(second, toMake: target)
    }

    /// Why nothing could be made at this place. The item in the way, the missing folder and the lack of permission all look alike.
    func refusal(_ answer: Reply, toMake place: Place) async throws -> FileSystemError {
        guard isAlive, answer.code / 10 == 55 || answer.code == 521 || answer.code == 450 || answer.code == 451, answer.code != 552 else { return answer.error(at: place.location) }
        if try await find(place) != nil { return FileSystemError(.alreadyExists, at: place.location) }
        guard let folder = try await find(place.parent) else { return FileSystemError(.notFound, at: place.location) }
        guard folder.kind != .file else { return FileSystemError(.wrongKind, at: place.location) }
        return FileSystemError(answer.code == 553 ? .invalidName : answer.code < 500 ? .serverFailure : .permissionDenied, at: place.location, detail: answer.text)
    }

    /// The item that a change just made. The change stands even if it cannot be looked at, and the error says so.
    func result(_ place: Place) async throws -> FileEntry {
        do {
            return try await entry(place)
        } catch {
            let error = error as? FileSystemError
            throw FileSystemError(error?.code ?? .interrupted, at: place.location, effect: .unknown, detail: error?.detail)
        }
    }

    func makeFolder(_ place: Place) async throws -> FileEntry {
        let answer = try await ask("MKD", place.path, at: place.location, isChange: true)
        guard answer.isDone else { throw try await refusal(answer, toMake: place) }
        return try await result(place)
    }

    func setDate(_ date: Date, of place: Place) async throws -> FileEntry {
        guard facts.canDate, facts.hasMachineListing else { throw FileSystemError(.unsupported, at: place.location) }
        // The command would date what a link leads to
        guard !(try await entry(place)).isLink else { throw FileSystemError(.unsupported, at: place.location) }
        let answer = try await sendDate(date, of: place)
        guard answer.isDone else { throw answer.error(at: place.location) }
        return try await result(place)
    }

    func sendDate(_ date: Date, of place: Place) async throws -> Reply {
        guard let text = Answers.text(of: date) else { throw FileSystemError(.unsupported, at: place.location) }
        return try await ask("MFMT", text + Data(" ".utf8) + place.path, at: place.location, isChange: true)
    }

    func delete(_ place: Place, expecting version: ContentVersion?) async throws {
        let found = try await entry(place)
        if let version, version != found.version { throw FileSystemError(.changed, at: place.location) }
        if found.kind == .folder {
            // Some servers remove a folder with all it holds
            let listing = try await rows(of: place)
            guard listing.rows.isEmpty, listing.unusable == 0 else { throw FileSystemError(.folderNotEmpty, at: place.location) }
        }
        let answer = found.kind == .folder
            ? try await ask("RMD", place.path, at: place.location, isChange: true)
            : try await ask("DELE", place.path, at: place.location, isChange: true)
        guard answer.isDone else { throw answer.error(at: place.location) }
    }

    /// For a file of our own. True once it is gone.
    func discard(_ place: Place) async throws -> Bool {
        let answer = try await ask("DELE", place.path, at: place.location, within: patience.cleaning)
        if answer.isDone || answer.saysMissing { return true }
        return try await find(place) == nil
    }
}

extension FileEntry {
    fileprivate var isLink: Bool { if case .symlink = kind { true } else { false } }
}
