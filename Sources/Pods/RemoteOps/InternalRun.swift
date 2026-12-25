import Foundation
import NSpaceContracts

// Private concern: single changes on a server, and an honest account of them

/// A server may send folders inside folders for ever
private let maxDepth = 200

/// After these, asking about the next item only makes the user wait
private let hopeless: Set<FileSystemError.Code> = [.offline, .authenticationRequired, .authenticationFailed, .untrustedServer]

private func mayHaveHappened(_ error: any Error) -> Bool {
    error is CancellationError || (error as? FileSystemError)?.effect == .unknown
}

/// A provider throws nothing but these two, and what it threw against the rules is still a failure
private func reason(_ error: any Error, at item: FileLocation) -> FileSystemError {
    error as? FileSystemError ?? FileSystemError(error is CancellationError ? .interrupted : .serverFailure, at: item, effect: .unknown)
}

actor OpsRun {
    private let files: any FileSystemResolving
    private let report: @Sendable (NodeEvent) -> Void
    private var receipt = RemoteOpsReceipt()
    private var done = 0
    private var stoppedBy: FileSystemError?

    init(files: any FileSystemResolving, report: @escaping @Sendable (NodeEvent) -> Void) {
        self.files = files
        self.report = report
    }

    private func note(_ item: FileLocation) {
        done += 1
        report(.progress(filesDone: done, bytesDone: 0, currentPath: item.displayName))
    }

    private func fail(_ item: FileLocation, _ error: FileSystemError) {
        receipt.failures.append(RemoteOpsFailure(item: item, error: error))
        if hopeless.contains(error.code) { stoppedBy = error }
    }

    /// Looks from a task of its own, since this one may be cancelled. nil: there is no such item.
    private func look(at item: FileLocation, on provider: any FileSystemProvider) async throws -> FileEntry? {
        try await Task {
            do { return try await provider.stat(item) } catch let error as FileSystemError where error.code == .notFound { return nil }
        }.value
    }

    // MARK: One item after the other

    /// Every item is accounted for: those that were not tried because the server went away are failures too
    func each(_ items: [FileLocation], _ change: @Sendable (FileLocation) async throws -> Void) async -> RemoteOpsReceipt {
        report(.scanTotals(files: items.count, bytes: 0))
        for item in items {
            if Task.isCancelled { receipt.wasCancelled = true }
            guard !receipt.wasCancelled else { break }
            if let stoppedBy {
                receipt.failures.append(RemoteOpsFailure(item: item, error: FileSystemError(stoppedBy.code, at: item)))
                continue
            }
            do {
                try await change(item)
            } catch is CancellationError {
                receipt.wasCancelled = true
            } catch {
                fail(item, reason(error, at: item))
            }
        }
        return receipt
    }

    // MARK: Trash

    func trash(_ item: FileLocation) async throws {
        let provider = try await files.provider(for: item)
        do {
            receipt.trashed.append(try await provider.trash(item))
            note(item)
        } catch {
            guard mayHaveHappened(error) else { throw error }
            // Still in its place: it did not happen. Gone, or no answer: it may be in the trash, and nobody can say where.
            let found: FileEntry?
            do { found = try await look(at: item, on: provider) } catch { throw reason(error, at: item).unknown }
            guard found == nil else { throw withoutEffect(error) }
            throw reason(error, at: item).unknown
        }
    }

    func restore(_ entries: [TrashedEntry]) async -> RemoteOpsReceipt {
        let byPlace = Dictionary(entries.map { ($0.trashed, $0) }) { first, _ in first }
        return await each(entries.map(\.trashed)) { try await self.restore(byPlace[$0]!) }
    }

    private func restore(_ entry: TrashedEntry) async throws {
        let provider = try await files.provider(for: entry.original)
        do {
            receipt.restored.append(try await provider.restore(entry))
            note(entry.original)
        } catch {
            throw mayHaveHappened(error) ? reason(error, at: entry.original).unknown : error
        }
    }

    // MARK: Delete

    func delete(_ item: FileLocation) async throws {
        let provider = try await files.provider(for: item)
        let capabilities = try await provider.capabilities(at: item)
        // What is there now decides, not what a list said some time ago
        let entry = try await provider.stat(item)
        guard entry.location.remote?.isRoot == false else { throw FileSystemError(.invalidRequest, at: item) }
        try await remove(entry, on: provider, capabilities, depth: 0)
        receipt.deleted.append(item)
    }

    private func remove(_ entry: FileEntry, on provider: any FileSystemProvider, _ capabilities: ProviderCapabilities, depth: Int) async throws {
        try Task.checkCancellation()
        guard entry.kind == .folder, !capabilities.supports(.recursiveDelete) else {
            return try await send(entry.location, on: provider, recursively: entry.kind == .folder,
                                  expecting: entry.kind == .folder ? nil : entry.version)
        }
        guard depth < maxDepth else { throw FileSystemError(.unsupported, at: entry.location) }
        let children = try await provider.listing(of: entry.location).entries
        let width = max(1, min(8, capabilities.maxConcurrentRequests))
        try await withThrowingTaskGroup(of: Void.self) { group in
            var rest = children.filter { $0.kind != .folder }[...]
            func next() {
                guard let child = rest.popFirst() else { return }
                group.addTask { try await self.remove(child, on: provider, capabilities, depth: depth + 1) }
            }
            for _ in 0..<width { next() }
            while try await group.next() != nil { next() }
        }
        for child in children where child.kind == .folder {
            try await remove(child, on: provider, capabilities, depth: depth + 1)
        }
        // Never recursive, so an item that arrived since the listing keeps its folder
        try await send(entry.location, on: provider, recursively: false, expecting: nil)
    }

    func deleteUnchanged(_ item: FileLocation, _ version: ContentVersion?) async throws {
        let provider = try await files.provider(for: item)
        guard let entry = try await look(at: item, on: provider) else { return receipt.deleted.append(item) }
        let isAsLeft = version.map { entry.kind != .folder && entry.version == $0 } ?? (entry.kind == .folder)
        guard isAsLeft else { throw FileSystemError(.changed, at: item) }
        try await send(entry.location, on: provider, recursively: false, expecting: version)
        receipt.deleted.append(item)
    }

    /// Succeeds when the item is gone, whoever removed it
    private func send(_ item: FileLocation, on provider: any FileSystemProvider, recursively: Bool, expecting version: ContentVersion?) async throws {
        do {
            try await provider.delete(item, recursively: recursively, expecting: version)
        } catch let error as FileSystemError where error.code == .notFound {
        } catch {
            guard mayHaveHappened(error) else { throw error }
            let found: FileEntry?
            do { found = try await look(at: item, on: provider) } catch { throw reason(error, at: item).unknown }
            // A folder that is still there may have lost some of what it held
            guard found == nil else { throw recursively ? reason(error, at: item).unknown : withoutEffect(error) }
        }
        note(item)
    }

    // MARK: New items

    func create(in folder: FileLocation, name: String, contents: Data?) async throws -> RemoteOpsReceipt {
        let provider = try await files.provider(for: folder)
        let rules = try await provider.capabilities(at: folder).names
        guard let place = folder.remote, RemoteName(name) != nil else { throw FileSystemError(.invalidName, at: folder) }
        report(.scanTotals(files: 1, bytes: Int64(contents?.count ?? 0)))
        var taken: Set<String> = []
        do {
            taken = Set(try await provider.listing(of: folder).entries.compactMap { $0.location.remote?.name.map { key($0, rules) } })
        } catch let error as FileSystemError where error.code == .notFound {
            // Where folders only exist through their contents. Anywhere else the creation says the same.
        }
        var number = 1
        while number < 10_000 {
            try Task.checkCancellation()
            guard let candidate = RemoteName(numbered(name, number, isFile: contents != nil)) else { throw FileSystemError(.invalidName, at: folder) }
            let target = FileLocation.remote(place.appending(candidate))
            guard rules.problem(with: candidate) == nil else { throw FileSystemError(.invalidName, at: target) }
            number += 1
            guard !taken.contains(key(candidate, rules)) else { continue }
            do {
                let made = if let contents { try await write(contents, to: target, on: provider) } else { try await provider.createFolder(target) }
                receipt.created.append(made)
                note(made.location)
                return receipt
            } catch let error as FileSystemError where error.code == .alreadyExists && error.effect == .none {
                continue    // Someone was faster: the next name
            } catch is CancellationError {
                // It may be there. An empty folder or a new file harms nobody, but it is not claimed either.
                throw CancellationError()
            } catch {
                fail(target, reason(error, at: target))
                return receipt
            }
        }
        throw FileSystemError(.alreadyExists, at: folder)
    }

    private func write(_ contents: Data, to target: FileLocation, on provider: any FileSystemProvider) async throws -> FileEntry {
        let writer = try await provider.write(target, options: WriteOptions(size: Int64(contents.count)))
        do {
            var start = contents.startIndex
            while start < contents.endIndex {
                let end = min(contents.endIndex, start + (1 << 20))
                try await writer.write(Data(contents[start..<end]))
                start = end
            }
            return try await writer.commit()
        } catch {
            do { try await writer.abort() } catch let leftover {
                if let place = (leftover as? FileSystemError)?.location { fail(place, reason(leftover, at: place)) }
            }
            throw error
        }
    }

    /// An unknown rule counts as "may be the same", which costs a number and never a file
    private func key(_ name: RemoteName, _ rules: NameRules) -> String {
        rules.isCaseSensitive == true ? name.value : name.value.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// "a.txt", "a 2.txt". A folder has no extension.
    private func numbered(_ name: String, _ number: Int, isFile: Bool) -> String {
        guard number > 1 else { return name }
        let ext = isFile ? (name as NSString).pathExtension : ""
        return ext.isEmpty ? "\(name) \(number)" : "\(name.dropLast(ext.count + 1)) \(number).\(ext)"
    }
}

/// The same error, once looking showed that nothing was changed
private func withoutEffect(_ error: any Error) -> any Error {
    guard let error = error as? FileSystemError else { return error }
    return FileSystemError(error.code, at: error.location, retryAfter: error.retryAfter, detail: error.detail)
}

private extension FileSystemError {
    var unknown: FileSystemError { FileSystemError(code, at: location, effect: .unknown, detail: detail) }
}
