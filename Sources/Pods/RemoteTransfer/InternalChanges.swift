import CryptoKit
import Foundation
import NSpaceContracts

// Private concern: single changes on a server, each with the look that follows a lost answer

/// Why one change failed, and what is known about it
struct ChangeFailure: Error {
    /// nil: cancelled
    let error: FileSystemError?
    /// The change may have been made all the same
    var isUnconfirmed = false
    var isIncomplete = false
    var leftover: FileLocation?

    init(_ error: any Error, isUnconfirmed: Bool = false, isIncomplete: Bool = false, leftover: FileLocation? = nil) {
        // A provider throws nothing else, and what it threw against the rules is still a failure
        self.error = error is CancellationError ? nil : error as? FileSystemError ?? FileSystemError(.serverFailure)
        self.isUnconfirmed = isUnconfirmed
        self.isIncomplete = isIncomplete
        self.leftover = leftover
    }
}

/// Whether the server may have made the change. A cancelled call may have reached it too.
private func mayHaveHappened(_ error: any Error) -> Bool {
    error is CancellationError || (error as? FileSystemError)?.effect == .unknown
}

/// The same error, once looking showed that nothing was changed
private func withoutEffect(_ error: any Error) -> any Error {
    guard let error = error as? FileSystemError else { return error }
    return FileSystemError(error.code, at: error.location, retryAfter: error.retryAfter, detail: error.detail)
}

/// Looks at an item from a task of its own, since the caller may be cancelled. nil: there is no such item.
private func look(at location: FileLocation, on provider: any FileSystemProvider) async throws -> FileEntry? {
    try await Task {
        do { return try await provider.stat(location) } catch let error as FileSystemError where error.code == .notFound { return nil }
    }.value
}

private func digest(of file: FileLocation, on provider: any FileSystemProvider, chunk: Int) async throws -> SHA256Digest {
    let reader = try await provider.read(file, range: .all, expecting: nil)
    var hash = SHA256(), size: Int64 = 0
    do {
        while let data = try await reader.read(upTo: chunk) {
            size += Int64(data.count)
            guard !data.isEmpty, size <= reader.entry.size ?? .max else { throw FileSystemError(.changed, at: file) }
            hash.update(data: data)
        }
    } catch {
        await reader.close()
        throw error
    }
    await reader.close()
    guard size == reader.entry.size ?? size else { throw FileSystemError(.interrupted, at: file) }
    return hash.finalize()
}

private struct Sending: Sendable {
    let digest: SHA256Digest
    let size: Int64
}

/// Sends one file from one provider to another, two chunks in memory at most
struct FileStream: Sendable {
    let source: any FileSystemProvider
    let file: FileLocation
    let target: any FileSystemProvider
    let destination: FileLocation
    let disposition: WriteDisposition
    let chunk: Int
    let pause: @Sendable () async throws -> Void
    let progress: @Sendable (Int64) async -> Void

    /// Returns the source as it was when read, and the target as it is now
    func send() async throws(ChangeFailure) -> (read: FileEntry, written: FileEntry) {
        let reader: any FileReader
        // The version of now, not the one listed: a delete is later held to exactly what was read
        do { reader = try await source.read(file, range: .all, expecting: nil) } catch { throw ChangeFailure(error) }
        do {
            let written = try await send(from: reader)
            await reader.close()
            return (reader.entry, written)
        } catch {
            await reader.close()
            throw error
        }
    }

    private func send(from reader: any FileReader) async throws(ChangeFailure) -> FileEntry {
        let writer: any FileWriter
        let options = WriteOptions(disposition: disposition, size: reader.entry.size, modified: reader.entry.modified)
        do { writer = try await target.write(destination, options: options) } catch { throw ChangeFailure(error) }

        let sent: Sending
        do {
            sent = try await pump(reader, writer)
            try Task.checkCancellation()
        } catch {
            throw ChangeFailure(error, leftover: await abandon(writer))
        }

        do {
            let entry = try await writer.commit()
            return try await confirmed(entry, size: sent.size)
        } catch let failure as ChangeFailure {
            throw failure
        } catch {
            // The upload goes first, so that it cannot land after the look
            let leftover = await abandon(writer)
            guard mayHaveHappened(error) else { throw ChangeFailure(error, leftover: leftover) }
            return try await settle(error, sent: sent, leftover: leftover)
        }
    }

    /// Reads the next chunk while the last one is being written
    private func pump(_ reader: any FileReader, _ writer: any FileWriter) async throws -> Sending {
        var hash = SHA256(), total: Int64 = 0
        var chunkData = try await reader.read(upTo: chunk)
        while let data = chunkData {
            total += Int64(data.count)
            // An empty chunk breaks the contract and could go on for ever, and so could a file that outgrows its size
            guard !data.isEmpty else { throw FileSystemError(.interrupted, at: file) }
            guard total <= reader.entry.size ?? .max else { throw FileSystemError(.changed, at: file) }
            hash.update(data: data)
            try await pause()
            async let next = reader.read(upTo: chunk)
            try await writer.write(data)
            chunkData = try await next
            await progress(total)
        }
        // The end came early: this must never be committed as the whole file
        guard total == reader.entry.size ?? total else { throw FileSystemError(.interrupted, at: file) }
        return Sending(digest: hash.finalize(), size: total)
    }

    /// Returns what the server may have kept
    private func abandon(_ writer: any FileWriter) async -> FileLocation? {
        do {
            try await writer.abort()
            return nil
        } catch {
            return (error as? FileSystemError)?.location ?? destination
        }
    }

    private func confirmed(_ entry: FileEntry, size: Int64) async throws(ChangeFailure) -> FileEntry {
        guard entry.kind == .file, entry.size ?? size == size else {
            // Not to be taken for the whole file. Only what this upload made is removed, and only while it is unchanged.
            var leftover: FileLocation? = entry.location
            if disposition == .createNew, let version = entry.version {
                do {
                    try await target.delete(entry.location, recursively: false, expecting: version)
                    leftover = nil
                } catch {}   // Told as a leftover
            }
            throw ChangeFailure(FileSystemError(.serverFailure, at: destination), isIncomplete: true, leftover: leftover)
        }
        return entry
    }

    /// The answer to the commit was lost. What is there is ours only if it holds the bytes that were sent.
    private func settle(_ error: any Error, sent: Sending, leftover: FileLocation?) async throws(ChangeFailure) -> FileEntry {
        let unconfirmed = ChangeFailure(error, isUnconfirmed: true, leftover: leftover)
        let found: FileEntry?
        do { found = try await look(at: destination, on: target) } catch { throw unconfirmed }
        guard let found else { throw ChangeFailure(withoutEffect(error), leftover: leftover) }

        let isOldVersion = if case .replace(let expected?) = disposition { expected == found.version } else { false }
        let notMade = isOldVersion ? ChangeFailure(withoutEffect(error), leftover: leftover) : unconfirmed
        guard found.kind == .file, found.size ?? sent.size == sent.size else { throw notMade }
        // Reading it back takes too long for someone who cancelled
        guard !(error is CancellationError) else { throw unconfirmed }
        do {
            guard try await digest(of: found.location, on: target, chunk: chunk) == sent.digest else { throw notMade }
        } catch let failure as ChangeFailure {
            throw failure
        } catch {
            throw unconfirmed
        }
        return found
    }
}

/// Changes that stay on one server
struct ServerSide: Sendable {
    let provider: any FileSystemProvider
    let chunk: Int

    func move(_ item: FileEntry, to destination: FileLocation, disposition: WriteDisposition) async throws(ChangeFailure) -> FileEntry {
        do {
            return try await provider.move(item.location, to: destination, disposition: disposition)
        } catch {
            guard mayHaveHappened(error) else { throw ChangeFailure(error) }
            let unconfirmed = ChangeFailure(error, isUnconfirmed: true)
            let before: FileEntry?, after: FileEntry?
            do {
                before = try await look(at: item.location, on: provider)
                after = try await look(at: destination, on: provider)
            } catch { throw unconfirmed }
            // After a change of letter case only, the old name still finds the item, under its new name
            if let before, before.location == item.location { throw ChangeFailure(withoutEffect(error)) }
            guard let after, after.kind == item.kind, after.size == item.size else { throw unconfirmed }
            return after
        }
    }

    func copy(_ file: FileEntry, to destination: FileLocation, disposition: WriteDisposition) async throws(ChangeFailure) -> FileEntry {
        do {
            return try await provider.copy(file.location, to: destination, disposition: disposition)
        } catch {
            guard mayHaveHappened(error) else { throw ChangeFailure(error) }
            let unconfirmed = ChangeFailure(error, isUnconfirmed: true)
            let found: FileEntry?
            do { found = try await look(at: destination, on: provider) } catch { throw unconfirmed }
            guard let found else { throw ChangeFailure(withoutEffect(error)) }
            guard !(error is CancellationError), found.kind == .file, found.size == file.size else { throw unconfirmed }
            do {
                let original = try await digest(of: file.location, on: provider, chunk: chunk)
                guard try await digest(of: found.location, on: provider, chunk: chunk) == original else { throw unconfirmed }
            } catch {
                throw unconfirmed
            }
            return found
        }
    }

    func createFolder(_ folder: FileLocation) async throws(ChangeFailure) -> FileEntry {
        do {
            return try await provider.createFolder(folder)
        } catch {
            return try await settle(error, at: folder) { $0.kind == .folder }
        }
    }

    func createLink(_ link: FileLocation, target: String) async throws(ChangeFailure) -> FileEntry {
        do {
            return try await provider.createSymlink(link, target: target)
        } catch {
            return try await settle(error, at: link) { $0.kind == .symlink(target: target) }
        }
    }

    /// An empty folder or a link is the same whoever made it
    private func settle(_ error: any Error, at location: FileLocation, matches: (FileEntry) -> Bool) async throws(ChangeFailure) -> FileEntry {
        guard mayHaveHappened(error) else { throw ChangeFailure(error) }
        let found: FileEntry?
        do { found = try await look(at: location, on: provider) } catch { throw ChangeFailure(error, isUnconfirmed: true) }
        guard let found else { throw ChangeFailure(withoutEffect(error)) }
        guard matches(found) else { throw ChangeFailure(error, isUnconfirmed: true) }
        return found
    }

    /// Deletes an original, only while it is still `copied`. Succeeds when it is gone.
    func deleteOriginal(_ copied: FileEntry) async throws(ChangeFailure) {
        let location = copied.location
        do {
            // A weak version says little and a missing one nothing, so the whole entry is compared as well
            if copied.version?.strength != .strong {
                let now = try await provider.stat(location)
                guard now.kind == copied.kind, now.size == copied.size, now.modified == copied.modified,
                      now.version == copied.version else { throw FileSystemError(.changed, at: location) }
                guard now.version != nil || now.modified != nil else { throw FileSystemError(.unsupported, at: location) }
            }
            try await provider.delete(location, recursively: false, expecting: copied.version)
        } catch {
            try await settleDelete(error, at: location)
        }
    }

    /// Never recursive, so an item that arrived since the listing keeps its folder
    func deleteEmptied(_ folder: FileLocation) async throws(ChangeFailure) {
        do {
            try await provider.delete(folder, recursively: false, expecting: nil)
        } catch {
            try await settleDelete(error, at: folder)
        }
    }

    private func settleDelete(_ error: any Error, at location: FileLocation) async throws(ChangeFailure) {
        if (error as? FileSystemError)?.code == .notFound { return }
        guard mayHaveHappened(error) else { throw ChangeFailure(error) }
        do {
            guard try await look(at: location, on: provider) != nil else { return }
        } catch {
            throw ChangeFailure(error, isUnconfirmed: true)
        }
        throw ChangeFailure(withoutEffect(error))
    }
}
