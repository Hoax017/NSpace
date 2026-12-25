import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: what is there. FTP has one answer, 550, for a missing item, a forbidden one and one of the wrong kind, so after
// one of these NSpace looks further. An item only counts as missing when that is certain: a name taken for free could be overwritten.

extension Control {
    // MARK: One item

    /// The item itself, or `.notFound`
    func entry(_ place: Place) async throws -> FileEntry {
        guard let entry = try await find(place) else { throw FileSystemError(.notFound, at: place.location) }
        return entry
    }

    /// nil when nothing has the name
    func find(_ place: Place) async throws -> FileEntry? {
        guard facts.hasMachineListing else { return try await findInList(place) }
        let answer = try await ask("MLST", place.path, at: place.location)
        if answer.isDone {
            // The name in it can be written in any way, and is not needed
            for line in answer.lines.dropFirst().dropLast() {
                let line = line.first == 32 ? Data(line.dropFirst()) : line
                if let (row, _) = Listing.machineRow(line) { return row.entry(place.location) }
            }
            throw FileSystemError(.serverFailure, at: place.location, detail: answer.text)
        }
        guard answer.code == 550 || answer.code == 450 || answer.code == 501 || answer.code == 553 else { throw answer.error(at: place.location) }
        if answer.saysMissing { return nil }
        guard !place.isRoot else { throw answer.error(at: place.location) }
        // It may be there and forbidden. The folder around it knows.
        let above = place.parent
        guard let folder = try await find(above), folder.kind == .folder else { return nil }
        guard try await !rows(of: above).rows.contains(where: { $0.name == place.name }) else {
            throw FileSystemError(.permissionDenied, at: place.location, detail: answer.text)
        }
        return nil
    }

    /// Without MLST the only description of an item is its line in the list of the folder around it
    private func findInList(_ place: Place) async throws -> FileEntry? {
        if place.isRoot {
            let answer = try await ask("CWD", place.path, at: place.location)
            guard answer.isDone else { throw answer.error(at: place.location) }
            return FileEntry(location: place.location, kind: .folder)
        }
        do {
            if let row = try await rows(of: place.parent).rows.first(where: { $0.name == place.name }) { return row.entry(place.location) }
        } catch let error as FileSystemError where error.code == .notFound || error.code == .wrongKind {
            return nil
        }
        // Hidden files are not in every list, and a server that ignores letter case lists another spelling
        if facts.hasSize {
            let answer = try await ask("SIZE", place.path, at: place.location)
            if answer.code == 213 { return FileEntry(location: place.location, kind: .file, size: Self.size(answer), isHidden: place.name.first == UInt8(ascii: ".")) }
        }
        guard try await ask("CWD", place.path, at: place.location).isDone else { return nil }
        return FileEntry(location: place.location, kind: .folder, isHidden: place.name.first == UInt8(ascii: "."))
    }

    static func size(_ answer: Reply) -> Int64? {
        answer.code == 213 ? Answers.number(answer.text.utf8).map(Int64.init) : nil
    }

    /// What tells that a file is still the one that was looked at, where the list has no date to go by
    func mark(of place: Place) async throws -> [String] {
        var mark: [String] = []
        if facts.hasDate { mark.append(try await ask("MDTM", place.path, at: place.location).text) }
        if facts.hasSize { mark.append(try await ask("SIZE", place.path, at: place.location).text) }
        return mark
    }

    // MARK: A folder

    func list(_ folder: Place) async throws -> ListPage {
        let listing = try await rows(of: folder)
        let entries = listing.rows.compactMap { row in ServerName.component(row.name).map { row.entry(folder.child($0, row.name).location) } }
        return ListPage(entries: entries, unsafeNames: listing.unusable)
    }

    /// The folder is entered first: without a path in the command, no server can take a part of it for an option or a pattern, and
    /// none can answer with the empty list that some have for a missing folder.
    func rows(of folder: Place) async throws -> Listing {
        let entered = try await ask("CWD", folder.path, at: folder.location)
        guard entered.isDone else { throw try await refusal(entered, toEnter: folder) }
        do {
            if facts.hasMachineListing { return try Listing(machine: try await download("MLSD", nil, folder)) }
            return try await rowsForPeople(folder)
        } catch let refusal as Refusal {
            throw refusal.reply.error(at: folder.location)
        } catch let failure as Listing.Failure {
            throw FileSystemError(failure == .tooMany ? .serverFailure : .unsupported, at: folder.location, detail: Message.unreadableList)
        }
    }

    private func refusal(_ answer: Reply, toEnter folder: Place) async throws -> FileSystemError {
        if folder.isRoot { return answer.error(at: folder.location) }
        guard let entry = try await find(folder) else { return FileSystemError(.notFound, at: folder.location) }
        return switch entry.kind {
        case .folder: FileSystemError(.permissionDenied, at: folder.location, detail: answer.text)
        // It leads nowhere, or not to a folder
        case .symlink: FileSystemError(.notFound, at: folder.location)
        case .file, .other: FileSystemError(.wrongKind, at: folder.location)
        }
    }

    private func rowsForPeople(_ folder: Place) async throws -> Listing {
        func read(_ argument: String?) async throws -> Listing {
            try Listing(forPeople: try await download("LIST", argument.map { Data($0.utf8) }, folder), now: Date())
        }
        var all: Listing?
        if known.withLock({ $0.listing }) != .plain {
            do { all = try await read("-a") } catch let refusal as Refusal where refusal.reply.code != 421 {} catch Listing.Failure.unknownStyle {}
            if all?.hasDots == true { known.withLock { $0.listing = .all } }
        }
        var listing: Listing
        if let all, all.hasDots {
            listing = all
        } else {
            // "-a" may have been taken for the name of a file, and then nothing was found
            listing = try await read(nil)
            if let all, all.rows.count > listing.rows.count { listing = all } else if !listing.rows.isEmpty { known.withLock { $0.listing = .plain } }
        }
        let offset = try await offset(listing, folder)
        if offset != 0 { for index in listing.rows.indices where !listing.rows[index].isDayOnly { listing.rows[index].modified?.addTimeInterval(offset) } }
        return listing
    }

    /// Lists are in a time zone the server does not name. One file whose time it also gives in UTC tells the difference.
    /// In the other half of the year it can be wrong by an hour, which is one of the reasons why these files have no version.
    private func offset(_ listing: Listing, _ folder: Place) async throws -> TimeInterval {
        if let known = known.withLock({ $0.offset }) { return known }
        guard facts.hasDate, let row = listing.rows.first(where: { $0.kind == .file && !$0.isDayOnly && $0.modified != nil }), let shown = row.modified,
              let component = ServerName.component(row.name) else { return 0 }
        let answer = try await ask("MDTM", folder.child(component, row.name).path, at: folder.location)
        guard answer.code == 213, let exact = Answers.date(answer.text.utf8) else { return 0 }
        let difference = exact.timeIntervalSince(shown), quarters = (difference / 900).rounded(.down) * 900
        let offset = abs(quarters) <= 14 * 3600 && difference - quarters < 61 ? quarters : 0
        known.withLock { $0.offset = offset }
        return offset
    }

    private func download(_ verb: StaticString, _ argument: Data?, _ folder: Place) async throws -> Data {
        let transfer = try await transfer(verb, argument, at: folder.location)
        do {
            var data = Data()
            let deadline = SuspendingClock.now + patience.work
            while let part = try await transfer.receive() {
                data += part
                guard data.count <= Listing.mostBytes, .now < deadline else { throw FileSystemError(.serverFailure, at: folder.location, detail: Message.unreadableList) }
            }
            // A list says nothing about its own length, so only the end can tell. First come the words of a server that has some.
            let isWhole = try await transfer.endWasMeant()
            try await transfer.finish()
            guard isWhole else { throw FileSystemError(.interrupted, at: folder.location, detail: Message.cutOff) }
            return data
        } catch {
            transfer.stop()
            throw error
        }
    }
}
