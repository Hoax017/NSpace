import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: files on their way. Each has a connection of its own until it is done.

// MARK: - Reading

extension FTP {
    func openReader(_ file: Place, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        let control = try await pool.borrow()
        do {
            let (entry, mark) = try await outlasting(control, .milliseconds(300)) { _ in
                let entry = try await control.entry(file)
                return (entry, entry.version == nil && entry.kind == .file ? try await control.mark(of: file) : [])
            }
            guard entry.kind == .file else { throw FileSystemError(.wrongKind, at: file.location) }
            if let version, version != entry.version { throw FileSystemError(.changed, at: file.location) }
            if range.offset > 0, !control.facts.canRestart { throw FileSystemError(.unsupported, at: file.location) }
            let rest = entry.size.map { max(0, $0 - range.offset) }
            let due = range.length.map { min($0, rest ?? $0) } ?? rest
            guard due != 0 else {
                pool.giveBack(control)
                return Reader(self, file, entry, mark, nil, nil, due: 0, isWhole: true)
            }
            let transfer: Transfer
            do {
                transfer = try await control.transfer("RETR", file.path, from: range.offset, at: file.location)
            } catch let refusal as Refusal {
                throw refusal.reply.error(at: file.location)
            }
            // The server sends to the end of the file. Of a range that ends before, the rest is not wanted.
            return Reader(self, file, entry, mark, control, transfer, due: due, isWhole: range.length == nil || due == rest)
        } catch {
            pool.giveBack(control)
            try Task.checkCancellation()
            throw error
        }
    }
}

private actor Reader: FileReader {
    nonisolated let entry: FileEntry
    private let files: FTP
    private let place: Place
    private let mark: [String]
    private var control: Control?
    private var transfer: Transfer?
    /// Bytes still to come, when the server gave the size
    private var due: Int64?
    /// Whether the range goes to the end of the file
    private let isWhole: Bool
    private var ready = Data()
    private var isClosed = false
    private var failure: (any Error)?

    init(_ files: FTP, _ place: Place, _ entry: FileEntry, _ mark: [String], _ control: Control?, _ transfer: Transfer?, due: Int64?, isWhole: Bool) {
        self.files = files
        self.place = place
        self.entry = entry
        self.mark = mark
        self.control = control
        self.transfer = transfer
        self.due = due
        self.isWhole = isWhole
    }

    deinit {
        transfer?.stop()
        if let control { files.pool.giveBack(control) }
    }

    func read(upTo count: Int) async throws -> Data? {
        guard !isClosed, count > 0 else { throw FileSystemError(.invalidRequest, at: entry.location) }
        if let failure { throw failure }
        do {
            try Task.checkCancellation()
            if ready.isEmpty { try await receive() }
        } catch {
            letGo()
            let error = isClosed ? FileSystemError(.invalidRequest, at: entry.location) : error
            failure = error
            throw error
        }
        guard !isClosed else { throw FileSystemError(.invalidRequest, at: entry.location) }
        guard !ready.isEmpty else { return nil }
        let part = Data(ready.prefix(count))
        ready = Data(ready.dropFirst(count))
        return part
    }

    /// The last bytes are handed out only once it is known that they belong to the same file as the first
    private func receive() async throws {
        guard let transfer, let control else { return }
        guard let part = try await transfer.receive() else {
            // The size is what tells a file that was cut off from a whole one. Without it only the server's goodbye does.
            let isEndMeant = due == nil ? try await transfer.endWasMeant() : true
            try await transfer.finish()
            self.transfer = nil
            try await checkUnchanged(control)
            guard due ?? 0 == 0, isEndMeant else { throw FileSystemError(.interrupted, at: entry.location, detail: Message.cutOff) }
            return giveBack()
        }
        ready = part
        guard var left = due else { return }
        if Int64(part.count) > left {
            // More than the file had: it grew, or this is the rest behind the range
            guard !isWhole else { throw FileSystemError(.changed, at: entry.location) }
            ready = Data(part.prefix(Int(left)))
        }
        left -= Int64(ready.count)
        due = left
        guard left == 0 else { return }
        if isWhole {
            guard try await transfer.receive() == nil else { throw FileSystemError(.changed, at: entry.location) }
            try await transfer.finish()
            self.transfer = nil
            try await checkUnchanged(control)
            giveBack()
        } else {
            letGo()
            let fresh = try await files.pool.borrow()
            defer { files.pool.giveBack(fresh) }
            try await checkUnchanged(fresh)
        }
    }

    private func checkUnchanged(_ control: Control) async throws {
        let isSame: Bool
        if entry.version != nil {
            isSame = try await control.find(place)?.version == entry.version
        } else {
            isSame = try await control.mark(of: place) == mark
        }
        guard isSame else { throw FileSystemError(.changed, at: entry.location) }
    }

    private func giveBack() {
        if let control { files.pool.giveBack(control) }
        control = nil
        transfer = nil
    }

    /// Before the end, which costs the connection
    private func letGo() {
        transfer?.stop()
        giveBack()
    }

    func close() async {
        isClosed = true
        ready = Data()
        letGo()
    }
}

// MARK: - Writing

extension FTP {
    func openWriter(_ file: Place, _ options: WriteOptions) async throws -> any FileWriter {
        let control = try await pool.borrow()
        let hidden = file.beside(".nspace-partial-")
        do {
            try await outlasting(control, .milliseconds(300)) { _ in
                if let existing = try await control.find(file) { try Control.check(existing, options.disposition) }
            }
            try Task.checkCancellation()
            do {
                let transfer = try await control.transfer("STOR", hidden.path, at: file.location)
                return Writer(self, file, hidden, options, control, transfer)
            } catch let refusal as Refusal {
                let error = try await outlasting(control, .milliseconds(300)) { _ in try await control.refusal(refusal.reply, toMake: hidden) }
                // The hidden name is a plain one, so the server refuses files here, not this name
                throw FileSystemError(error.code == .invalidName ? .permissionDenied : error.code, at: file.location, detail: error.detail)
            } catch {
                // The server may have made the file all the same
                Task.detached { await self.remove(hidden, control, nil) }
                throw error
            }
        } catch {
            pool.giveBack(control)
            try Task.checkCancellation()
            throw error
        }
    }
}

private actor Writer: FileWriter {
    private enum State { case open, committing, committed, aborted }

    private let files: FTP
    private let target: Place
    /// Where the content is until it is whole
    private let hidden: Place
    private let options: WriteOptions
    private var control: Control?
    private let link: Control
    private var transfer: Transfer?
    private var state = State.open
    private var sent: Int64 = 0
    /// After an error the content has a gap, so it can only be given up
    private var failure: (any Error)?
    /// Set when the old file has made place and the new one did not take it: the hidden file may be all there is
    private var stranded: FileSystemError?
    private var isGone = false

    init(_ files: FTP, _ target: Place, _ hidden: Place, _ options: WriteOptions, _ control: Control, _ transfer: Transfer) {
        self.files = files
        self.target = target
        self.hidden = hidden
        self.options = options
        self.control = control
        link = control
        self.transfer = transfer
    }

    /// Someone forgot `abort`
    deinit {
        guard !isGone, stranded == nil else { return }
        link.drop()
        if let control { files.pool.giveBack(control) }
        Task.detached { [files, hidden, link] in await files.remove(hidden, link, nil) }
    }

    private func giveBack() {
        if let control { files.pool.giveBack(control) }
        control = nil
    }

    func write(_ data: Data) async throws {
        guard state == .open, let transfer else { throw FileSystemError(.invalidRequest, at: target.location) }
        if let failure { throw failure }
        guard !data.isEmpty else { return }
        do {
            try await transfer.send(data)
            sent += Int64(data.count)
        } catch {
            failure = error
            throw error
        }
        guard state == .open else { throw FileSystemError(.invalidRequest, at: target.location) }
    }

    func commit() async throws -> FileEntry {
        guard state == .open, let transfer, let control else { throw FileSystemError(.invalidRequest, at: target.location) }
        state = .committing
        if let failure { throw failure }
        if let size = options.size, size != sent { throw FileSystemError(.invalidRequest, at: target.location) }
        try Task.checkCancellation()
        do { try await transfer.finishSending() } catch {
            self.transfer = nil
            throw error
        }
        self.transfer = nil
        let entry: FileEntry
        do {
            entry = try await outlasting(control, .seconds(1)) { [self] in try await place(control, $0) }
        } catch let error as FileSystemError where error.effect == .unknown {
            if error.location == hidden.location { stranded = error }
            throw error
        }
        isGone = true
        state = .committed
        giveBack()
        return entry
    }

    private nonisolated func place(_ control: Control, _ grace: Grace) async throws -> FileEntry {
        let size = await sent
        // No server says how much it stored. Without a look, a full disk or a wrong transfer mode would go unnoticed.
        let stored: Int64?
        if control.facts.hasMachineListing || !control.facts.hasSize {
            stored = try await control.entry(hidden).size
        } else {
            stored = Control.size(try await control.ask("SIZE", hidden.path, at: hidden.location))
        }
        guard stored == size else { throw FileSystemError(.serverFailure, at: target.location, detail: Message.incomplete) }
        if let date = options.modified, control.facts.canDate, Answers.text(of: date) != nil {
            // Not every server lets everyone do it. The entry returned tells what came of it.
            do { _ = try await control.sendDate(date, of: hidden) } catch let error as FileSystemError {
                throw FileSystemError(error.code, at: target.location, detail: error.detail)
            }
        }
        let existing = try await control.find(target)
        if let existing { try Control.check(existing, options.disposition) }
        if grace.isCancelled { throw CancellationError() }
        guard existing == nil else { return try await files.replace(target, with: hidden, size: size, control, grace) }
        try await control.rename(hidden, to: target)
        return try await control.result(target)
    }

    /// Also from a cancelled task
    func abort() async throws {
        guard state != .committed else { return }
        state = .aborted
        if isGone { return }
        if let stranded {
            giveBack()
            throw stranded
        }
        let transfer = transfer
        self.transfer = nil
        let isRemoved = await Task.detached { [files, hidden, link] in
            await transfer?.cut(within: files.patience.cleaning)
            return await files.remove(hidden, link, nil)
        }.value
        giveBack()
        guard isRemoved else { throw FileSystemError(.interrupted, at: hidden.location, effect: .unknown) }
        isGone = true
    }
}
