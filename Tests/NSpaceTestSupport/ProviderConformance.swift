import Foundation
import NSpaceContracts

// The rules of `FileSystemProvider`, one function each. Every provider has to pass all of them (V7).
//
// A test target runs them like this, because this target is also built without Testing:
//
//     @Test(arguments: ProviderConformance.rules) func conforms(_ rule: ConformanceRule) async throws {
//         try await rule.verify { ConformanceSubject(provider: ..., folder: ..., capabilities: ...) }
//     }
//
// The rules only use the provider itself. "Someone else" is a second request on the same provider, so they also run
// against a real server. What needs a server that misbehaves (silence, lost answers) is not here: that is V7b.

/// A provider to check, with an empty folder it may fill.
public struct ConformanceSubject: Sendable {
    public let provider: any FileSystemProvider
    /// Empty and writable. Everything the rules make goes in here.
    public let folder: FileLocation
    /// What the provider is meant to offer. Stated apart from what it reports, or a feature lost by mistake would skip its rules.
    public let capabilities: ProviderCapabilities
    /// Runs after the rule, passed or not
    public let cleanUp: @Sendable () async -> Void

    public init(provider: any FileSystemProvider, folder: FileLocation, capabilities: ProviderCapabilities,
                cleanUp: @escaping @Sendable () async -> Void = {}) {
        self.provider = provider
        self.folder = folder
        self.capabilities = capabilities
        self.cleanUp = cleanUp
    }

    func has(_ feature: ProviderCapabilities.Features) -> Bool { capabilities.supports(feature) }

    /// A location typed by hand, so without ids
    func at(_ names: String...) -> FileLocation { names.reduce(folder, Self.child) }

    static func child(_ folder: FileLocation, _ name: String) -> FileLocation {
        switch folder {
        case .local(let local): FileLocation(fileURL: local.url.appendingPathComponent(name))!
        case .remote(let remote): .remote(remote.appending(RemoteName(name)!))
        }
    }
}

public struct ConformanceFailure: Error, CustomStringConvertible {
    public let description: String
}

public struct ConformanceRule: Sendable, CustomStringConvertible {
    public let name: String
    let check: @Sendable (ConformanceSubject) async throws -> Void

    public var description: String { name }

    /// Checks the rule on a new subject. Throws a `ConformanceFailure` that says what is wrong.
    public func verify(_ makeSubject: @Sendable () async throws -> ConformanceSubject) async throws {
        let subject = try await makeSubject()
        let result: Result<Void, any Error>
        do {
            result = .success(try await check(subject))
        } catch {
            result = .failure(error)
        }
        await subject.cleanUp()
        do {
            try result.get()
        } catch let failure as ConformanceFailure {
            throw ConformanceFailure(description: "\(name): \(failure.description)")
        } catch {
            throw ConformanceFailure(description: "\(name): unexpected error \(error)")
        }
    }
}

public enum ProviderConformance {
    /// A test that cannot run one of them (the Trash of the user's Mac, say) filters by name and says why.
    public static let rules: [ConformanceRule] = [
        .init(name: "capabilities are what was promised", check: capabilitiesAreWhatWasPromised),
        .init(name: "a written file reads back", check: aWrittenFileReadsBack),
        .init(name: "an empty file is a file", check: anEmptyFileIsAFile),
        .init(name: "a range gives those bytes", check: aRangeGivesThoseBytes),
        .init(name: "a read refuses another version", check: aReadRefusesAnotherVersion),
        .init(name: "a read never mixes two versions", check: aReadNeverMixesTwoVersions),
        .init(name: "nothing shows before commit", check: nothingShowsBeforeCommit),
        .init(name: "abort leaves nothing", check: abortLeavesNothing),
        .init(name: "a finished writer refuses more", check: aFinishedWriterRefusesMore),
        .init(name: "a taken name is not overwritten", check: aTakenNameIsNotOverwritten),
        .init(name: "a name taken during the upload is not overwritten", check: aNameTakenDuringTheUploadIsNotOverwritten),
        .init(name: "replace gives the new content", check: replaceGivesTheNewContent),
        .init(name: "replace notices another edit", check: replaceNoticesAnotherEdit),
        .init(name: "a folder is never replaced", check: aFolderIsNeverReplaced),
        .init(name: "the date is kept when promised", check: theDateIsKeptWhenPromised),
        .init(name: "an item can be dated when promised", check: anItemCanBeDatedWhenPromised),
        .init(name: "createFolder makes one new folder", check: createFolderMakesOneNewFolder),
        .init(name: "a missing parent is not made up", check: aMissingParentIsNotMadeUp),
        .init(name: "pages add up to the folder", check: pagesAddUpToTheFolder),
        .init(name: "only a folder can be listed", check: onlyAFolderCanBeListed),
        .init(name: "a missing item is an error", check: aMissingItemIsAnError),
        .init(name: "a foreign location is refused", check: aForeignLocationIsRefused),
        .init(name: "delete removes the item only", check: deleteRemovesTheItemOnly),
        .init(name: "a full folder is not deleted unasked", check: aFullFolderIsNotDeletedUnasked),
        .init(name: "delete notices another edit", check: deleteNoticesAnotherEdit),
        .init(name: "move moves files and folders", check: moveMovesFilesAndFolders),
        .init(name: "move destroys nothing unasked", check: moveDestroysNothingUnasked),
        .init(name: "copy leaves the source", check: copyLeavesTheSource),
        .init(name: "a link is not followed", check: aLinkIsNotFollowed),
        .init(name: "trash can be undone", check: trashCanBeUndone),
        .init(name: "watch reports a change", check: watchReportsAChange),
        .init(name: "unusual names survive", check: unusualNamesSurvive),
        .init(name: "a name against the rules is refused", check: aNameAgainstTheRulesIsRefused),
        .init(name: "letter case is as promised", check: letterCaseIsAsPromised),
        .init(name: "a file too large is refused before sending", check: aFileTooLargeIsRefusedBeforeSending),
        .init(name: "space is believable", check: spaceIsBelievable),
        .init(name: "a cancelled call changes nothing", check: aCancelledCallChangesNothing),
        .init(name: "abort works from a cancelled task", check: abortWorksFromACancelledTask),
        .init(name: "calls can overlap", check: callsCanOverlap),
        .init(name: "disconnect is not the end", check: disconnectIsNotTheEnd),
    ]
}

// MARK: - Helpers

private func require(_ condition: Bool, _ what: @autoclosure () -> String) throws {
    guard condition else { throw ConformanceFailure(description: what()) }
}

private func expect(_ code: FileSystemError.Code, _ what: String, _ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let error as FileSystemError {
        try require(error.code == code, "\(what) must fail with \(code), and failed with \(error.code)")
        return
    } catch {
        throw ConformanceFailure(description: "\(what) must fail with \(code), and threw \(error)")
    }
    throw ConformanceFailure(description: "\(what) must fail with \(code), and succeeded")
}

extension ConformanceSubject {
    /// Writes a file in one go, and cleans up when that fails
    @discardableResult
    fileprivate func save(_ text: String, to file: FileLocation, _ disposition: WriteDisposition = .createNew,
                          modified: Date? = nil) async throws -> FileEntry {
        let data = Data(text.utf8)
        let writer = try await provider.write(file, options: WriteOptions(disposition: disposition, size: Int64(data.count), modified: modified))
        do {
            if !data.isEmpty { try await writer.write(data) }
            return try await writer.commit()
        } catch {
            try await writer.abort()
            throw error
        }
    }

    fileprivate func text(_ file: FileLocation, range: ByteRange = .all) async throws -> String {
        let reader = try await provider.read(file, range: range, expecting: nil)
        do {
            let data = try await Self.drain(reader)
            await reader.close()
            return String(decoding: data, as: UTF8.self)
        } catch {
            await reader.close()
            throw error
        }
    }

    fileprivate static func drain(_ reader: any FileReader) async throws -> Data {
        var data = Data()
        while let part = try await reader.read(upTo: 4) {
            try require(!part.isEmpty, "read returned no bytes instead of nil")
            try require(part.count <= 4, "read returned \(part.count) bytes when asked for 4 at most")
            data += part
        }
        return data
    }

    fileprivate func names(_ folder: FileLocation? = nil) async throws -> [String] {
        try await provider.listAll(folder ?? self.folder).compactMap(\.location.displayName).sorted()
    }

    fileprivate func requireText(_ expected: String, in file: FileLocation, _ what: String) async throws {
        let found = try await text(file)
        try require(found == expected, "\(what): expected \"\(expected)\", found \"\(found)\"")
    }

    fileprivate func requireNames(_ expected: [String], in folder: FileLocation? = nil, _ what: String) async throws {
        let found = try await names(folder)
        try require(found == expected.sorted(), "\(what): expected \(expected.sorted()), found \(found)")
    }
}

/// What two reports of one item must agree on. Dates can be rounded differently by a listing and a stat.
private func requireSame(_ a: FileEntry, _ b: FileEntry, _ what: String) throws {
    try require(a.location == b.location, "\(what): the locations differ, \(a.location) and \(b.location)")
    try require(a.kind == b.kind, "\(what): the kinds differ, \(a.kind) and \(b.kind)")
    try require(a.size == b.size, "\(what): the sizes differ, \(String(describing: a.size)) and \(String(describing: b.size))")
    try require(a.version == b.version, "\(what): the versions differ, \(String(describing: a.version)) and \(String(describing: b.version))")
}

/// Runs the body in a task that is cancelled from its first line
private func cancelled<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async -> Result<T, any Error> {
    await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await body()
    }.result
}

// MARK: - Reading and writing

extension ProviderConformance {
    static func capabilitiesAreWhatWasPromised(_ s: ConformanceSubject) async throws {
        let reported = try await s.provider.capabilities(at: s.folder)
        let missing = s.capabilities.features.subtracting(reported.features)
        let extra = reported.features.subtracting(s.capabilities.features)
        try require(missing.isEmpty, "features missing: \(missing.rawValue)")
        try require(extra.isEmpty, "features nobody promised, so nobody checks: \(extra.rawValue)")
        try require(reported == s.capabilities, "reported \(reported), promised \(s.capabilities)")
        if case .poll(let interval) = reported.changes {
            try require(interval > .zero, "an interval of \(interval) would poll without a pause")
        }
    }

    static func aWrittenFileReadsBack(_ s: ConformanceSubject) async throws {
        let folder = try await s.provider.createFolder(s.at("docs")).location
        let written = try await s.save("hello world", to: ConformanceSubject.child(folder, "a.txt"))
        try require(written.kind == .file, "commit returned a \(written.kind)")
        try require(written.size == 11, "commit returned the size \(String(describing: written.size)), not 11")
        try require(written.location.displayName == "a.txt", "commit returned another name")
        try requireSame(written, try await s.provider.stat(written.location), "commit and stat")
        try requireSame(written, try await s.provider.stat(s.at("docs", "a.txt")), "commit and stat of the typed location")
        let listed = try await s.provider.listAll(folder)
        try require(listed.count == 1, "the folder lists \(listed.count) items, not 1")
        try requireSame(written, listed[0], "commit and list")
        try await s.requireText("hello world", in: written.location, "the content")
    }

    static func anEmptyFileIsAFile(_ s: ConformanceSubject) async throws {
        let written = try await s.save("", to: s.at("empty"))
        try require(written.kind == .file && written.size == 0, "commit returned \(written.kind) of size \(String(describing: written.size))")
        try await s.requireText("", in: written.location, "the content")
    }

    static func aRangeGivesThoseBytes(_ s: ConformanceSubject) async throws {
        let file = try await s.save("0123456789", to: s.at("a")).location
        let start = try await s.text(file, range: ByteRange(offset: 0, length: 3))
        try require(start == "012", "the first 3 bytes are \"\(start)\"")
        guard s.has(.rangedRead) else {
            try await expect(.unsupported, "a read from the middle") {
                _ = try await s.provider.read(file, range: ByteRange(offset: 4), expecting: nil)
            }
            return
        }
        for (range, expected) in [(ByteRange(offset: 4), "456789"), (ByteRange(offset: 2, length: 5), "23456"),
                                  (ByteRange(offset: 8, length: 50), "89"), (ByteRange(offset: 10), ""), (ByteRange(offset: 99), ""),
                                  (ByteRange(offset: 3, length: 0), "")] {
            let found = try await s.text(file, range: range)
            try require(found == expected, "\(range) gives \"\(found)\", not \"\(expected)\"")
        }
    }

    static func aReadRefusesAnotherVersion(_ s: ConformanceSubject) async throws {
        let old = try await s.save("one", to: s.at("a"))
        let new = try await s.save("longer", to: old.location, .replace(expecting: nil))
        guard let oldVersion = old.version else { return }
        try require(oldVersion != new.version, "two contents of different size have the same version")
        try await expect(.changed, "a read of the old version") {
            _ = try await s.provider.read(new.location, range: .all, expecting: oldVersion)
        }
        let reader = try await s.provider.read(new.location, range: .all, expecting: new.version)
        let data = try await ConformanceSubject.drain(reader)
        await reader.close()
        try require(data == Data("longer".utf8), "a read of the current version gives something else")
        try requireSame(reader.entry, new, "the reader's entry and commit")
    }

    static func aReadNeverMixesTwoVersions(_ s: ConformanceSubject) async throws {
        let old = String(repeating: "a", count: 40), new = String(repeating: "b", count: 60)
        let file = try await s.save(old, to: s.at("a")).location
        let reader = try await s.provider.read(file, range: .all, expecting: nil)
        var data = try await reader.read(upTo: 4) ?? Data()
        try await s.save(new, to: file, .replace(expecting: nil))
        do {
            data += try await ConformanceSubject.drain(reader)
            try require(data == Data(old.utf8), "a read that began before the change gives \(String(decoding: data, as: UTF8.self))")
        } catch let error as FileSystemError {
            try require(error.code == .changed, "a file that changed during a read must fail with changed, and failed with \(error.code)")
        }
        await reader.close()
        await reader.close()
    }

    static func nothingShowsBeforeCommit(_ s: ConformanceSubject) async throws {
        let writer = try await s.provider.write(s.at("new"), options: WriteOptions())
        try await writer.write(Data("half".utf8))
        try await expect(.notFound, "stat of a file that is not committed") { _ = try await s.provider.stat(s.at("new")) }
        try await writer.write(Data(" and half".utf8))
        let entry = try await writer.commit()
        try await s.requireText("half and half", in: entry.location, "after commit")

        let replacing = try await s.provider.write(entry.location, options: WriteOptions(disposition: .replace(expecting: nil)))
        try await replacing.write(Data("other".utf8))
        try await s.requireText("half and half", in: entry.location, "before the replacement is committed")
        try await s.requireText("other", in: try await replacing.commit().location, "after the replacement")
        try await s.requireNames(["new"], "leftovers after commit")
    }

    static func abortLeavesNothing(_ s: ConformanceSubject) async throws {
        let old = try await s.save("old", to: s.at("old"))
        for (file, disposition) in [(s.at("new"), WriteDisposition.createNew), (old.location, .replace(expecting: nil))] {
            let writer = try await s.provider.write(file, options: WriteOptions(disposition: disposition))
            try await writer.write(Data("sent".utf8))
            try await writer.abort()
            try await writer.abort()
        }
        try await s.requireNames(["old"], "after abort")
        try await s.requireText("old", in: old.location, "the file that was to be replaced")
    }

    static func aFinishedWriterRefusesMore(_ s: ConformanceSubject) async throws {
        let aborted = try await s.provider.write(s.at("a"), options: WriteOptions())
        try await aborted.abort()
        try await expect(.invalidRequest, "write after abort") { try await aborted.write(Data("x".utf8)) }
        try await expect(.invalidRequest, "commit after abort") { _ = try await aborted.commit() }

        let committed = try await s.provider.write(s.at("b"), options: WriteOptions())
        try await committed.write(Data("kept".utf8))
        let entry = try await committed.commit()
        try await expect(.invalidRequest, "write after commit") { try await committed.write(Data("x".utf8)) }
        try await expect(.invalidRequest, "a second commit") { _ = try await committed.commit() }
        try await committed.abort()
        try await s.requireText("kept", in: entry.location, "after an abort that came too late")
    }

    // MARK: Names that are taken

    static func aTakenNameIsNotOverwritten(_ s: ConformanceSubject) async throws {
        let file = try await s.save("old", to: s.at("a")).location
        let folder = try await s.provider.createFolder(s.at("docs")).location
        for taken in [file, folder] {
            try await expect(.alreadyExists, "writing a new file over \(taken.displayName ?? "")") { try await s.save("new", to: taken) }
            try await expect(.alreadyExists, "making a folder over \(taken.displayName ?? "")") {
                _ = try await s.provider.createFolder(taken)
            }
        }
        try await s.requireText("old", in: file, "the file that was there")
        try await s.requireNames(["a", "docs"], "after the refusals")
    }

    static func aNameTakenDuringTheUploadIsNotOverwritten(_ s: ConformanceSubject) async throws {
        let writer = try await s.provider.write(s.at("a"), options: WriteOptions())
        try await writer.write(Data("mine".utf8))
        let theirs = try await s.save("theirs", to: s.at("a"))
        try await expect(.alreadyExists, "commit over a name taken meanwhile") { _ = try await writer.commit() }
        try await writer.abort()
        try await s.requireText("theirs", in: theirs.location, "the other file")
        try await s.requireNames(["a"], "after the refusal")
    }

    static func replaceGivesTheNewContent(_ s: ConformanceSubject) async throws {
        // A free name is not an error
        let first = try await s.save("a longer first content", to: s.at("a"), .replace(expecting: nil))
        let second = try await s.save("second", to: first.location, .replace(expecting: first.version))
        try await s.requireText("second", in: second.location, "after a replacement")
        try requireSame(second, try await s.provider.stat(second.location), "commit and stat")
        try await s.requireNames(["a"], "after a replacement")
    }

    static func replaceNoticesAnotherEdit(_ s: ConformanceSubject) async throws {
        let seen = try await s.save("one", to: s.at("a"))
        guard let version = seen.version else { return }
        // Changed during the upload
        let writer = try await s.provider.write(seen.location, options: WriteOptions(disposition: .replace(expecting: version)))
        try await writer.write(Data("mine".utf8))
        let theirs = try await s.save("their longer edit", to: seen.location, .replace(expecting: nil))
        try await expect(.changed, "commit over an edit made meanwhile") { _ = try await writer.commit() }
        try await writer.abort()
        // Changed before it
        try await expect(.changed, "replacing a version that is gone") {
            try await s.save("mine", to: seen.location, .replace(expecting: version))
        }
        try await s.requireText("their longer edit", in: theirs.location, "the other edit")
    }

    static func aFolderIsNeverReplaced(_ s: ConformanceSubject) async throws {
        let folder = try await s.provider.createFolder(s.at("docs")).location
        try await s.save("kept", to: ConformanceSubject.child(folder, "a"))
        let file = try await s.save("file", to: s.at("file")).location
        try await expect(.wrongKind, "writing over a folder") { try await s.save("x", to: folder, .replace(expecting: nil)) }
        if s.has(.serverMove) {
            try await expect(.wrongKind, "moving a file over a folder") {
                _ = try await s.provider.move(file, to: folder, disposition: .replace(expecting: nil))
            }
        }
        if s.has(.serverCopy) {
            try await expect(.wrongKind, "copying a file over a folder") {
                _ = try await s.provider.copy(file, to: folder, disposition: .replace(expecting: nil))
            }
        }
        try await expect(.wrongKind, "reading a folder") { _ = try await s.provider.read(folder, range: .all, expecting: nil) }
        try await s.requireText("kept", in: s.at("docs", "a"), "the file in the folder")
        try await s.requireText("file", in: file, "the file beside it")
    }

    static func theDateIsKeptWhenPromised(_ s: ConformanceSubject) async throws {
        guard s.has(.modificationDate) else { return }
        let date = Date(timeIntervalSince1970: 1_500_000_000)
        let entry = try await s.save("x", to: s.at("a"), modified: date)
        for found in [entry.modified, try await s.provider.stat(entry.location).modified] {
            // FAT and some servers count in steps of two seconds
            try require(found.map { abs($0.timeIntervalSince(date)) <= 2 } == true, "expected \(date), found \(String(describing: found))")
        }
    }

    static func anItemCanBeDatedWhenPromised(_ s: ConformanceSubject) async throws {
        let date = Date(timeIntervalSince1970: 1_500_000_000)
        let file = try await s.save("text", to: s.at("a")).location
        let folder = try await s.provider.createFolder(s.at("docs")).location
        guard s.has(.settableDates) else {
            try await expect(.unsupported, "setting a date") { _ = try await s.provider.setModificationDate(date, of: file) }
            return
        }
        for item in [file, folder] {
            let entry = try await s.provider.setModificationDate(date, of: item)
            for found in [entry.modified, try await s.provider.stat(item).modified] {
                try require(found.map { abs($0.timeIntervalSince(date)) <= 2 } == true, "expected \(date), found \(String(describing: found))")
            }
        }
        try await s.requireText("text", in: file, "the dated file")
        try await expect(.notFound, "dating a missing item") { _ = try await s.provider.setModificationDate(date, of: s.at("missing")) }
    }

    // MARK: Folders

    static func createFolderMakesOneNewFolder(_ s: ConformanceSubject) async throws {
        let folder = try await s.provider.createFolder(s.at("docs"))
        try require(folder.kind == .folder, "createFolder returned a \(folder.kind)")
        try requireSame(folder, try await s.provider.stat(folder.location), "createFolder and stat")
        try await s.requireNames([], in: folder.location, "a new folder")
        try await s.requireNames(["docs"], "around it")
        let inner = try await s.provider.createFolder(ConformanceSubject.child(folder.location, "inner"))
        try await s.requireNames(["inner"], in: folder.location, "after a folder inside it")
        try require(inner.location.parent == folder.location, "the inner folder says it is somewhere else")
    }

    static func aMissingParentIsNotMadeUp(_ s: ConformanceSubject) async throws {
        guard s.has(.realFolders) else {
            let file = try await s.save("x", to: s.at("logs", "2026", "a")).location
            try await s.requireText("x", in: file, "a file whose parents appear with it")
            try await s.requireNames(["2026"], in: s.at("logs"), "the parent that appeared")
            return
        }
        try await expect(.notFound, "writing in a folder that does not exist") { try await s.save("x", to: s.at("missing", "a")) }
        try await expect(.notFound, "making a folder in a folder that does not exist") {
            _ = try await s.provider.createFolder(s.at("missing", "a"))
        }
        try await s.requireNames([], "after the refusals")
    }

    static func pagesAddUpToTheFolder(_ s: ConformanceSubject) async throws {
        let all = (0..<10).map { "f\($0)" }
        for name in all { try await s.save(name, to: s.at(name)) }
        try await s.requireNames(all, "all the pages")

        let first = try await s.provider.list(s.folder, after: nil)
        guard let cursor = first.next else { return }
        // An item removed between two pages must not hide another one
        guard let gone = first.entries.first else { throw ConformanceFailure(description: "the first page is empty") }
        try await s.provider.delete(gone.location, recursively: false, expecting: nil)
        var found = first.entries, next: ListCursor? = cursor
        do {
            while let cursor = next {
                let page = try await s.provider.list(s.folder, after: cursor)
                try require(page.next != cursor, "the cursor does not advance")
                found += page.entries
                next = page.next
            }
            let names = found.compactMap(\.location.displayName).sorted()
            try require(names == all, "with an item removed between two pages: expected \(all), found \(names)")
        } catch let error as FileSystemError {
            try require(error.code == .cursorExpired, "a listing that cannot go on must fail with cursorExpired, not \(error.code)")
        }
        try await expect(.cursorExpired, "a cursor nobody gave out") {
            _ = try await s.provider.list(s.folder, after: ListCursor(token: "conformance"))
        }
    }

    static func onlyAFolderCanBeListed(_ s: ConformanceSubject) async throws {
        let file = try await s.save("x", to: s.at("a")).location
        try await expect(.wrongKind, "listing a file") { _ = try await s.provider.list(file, after: nil) }
        try await expect(.notFound, "listing a folder that does not exist") { _ = try await s.provider.list(s.at("missing"), after: nil) }
        try require(try await s.provider.stat(s.folder).kind == .folder, "the folder itself is not a folder")
    }

    // MARK: Locations

    static func aMissingItemIsAnError(_ s: ConformanceSubject) async throws {
        let missing = s.at("missing"), target = s.at("target")
        try await expect(.notFound, "stat") { _ = try await s.provider.stat(missing) }
        try await expect(.notFound, "stat below a missing folder") { _ = try await s.provider.stat(s.at("missing", "a")) }
        try await expect(.notFound, "read") { _ = try await s.provider.read(missing, range: .all, expecting: nil) }
        try await expect(.notFound, "delete") { try await s.provider.delete(missing, recursively: false, expecting: nil) }
        if s.has(.serverMove) {
            try await expect(.notFound, "move") { _ = try await s.provider.move(missing, to: target, disposition: .createNew) }
        }
        if s.has(.serverCopy) {
            try await expect(.notFound, "copy") { _ = try await s.provider.copy(missing, to: target, disposition: .createNew) }
        }
        if s.has(.trash) { try await expect(.notFound, "trash") { _ = try await s.provider.trash(missing) } }
        try await s.requireNames([], "after the refusals")
    }

    static func aForeignLocationIsRefused(_ s: ConformanceSubject) async throws {
        // Names that exist nowhere: a provider that wrongly accepts one then has nothing to damage
        let nowhere = "nspace-conformance-\(UUID().uuidString)"
        var foreign: [FileLocation] = [ConformanceSubject.child(.remote(RemoteLocation(connection: ConnectionID())), nowhere)]
        if s.folder.remote != nil {
            foreign.append(FileLocation(fileURL: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(nowhere))!)
        }
        let own = try await s.save("x", to: s.at("a")).location
        for location in foreign {
            let inside = ConformanceSubject.child(location, "a")
            try await expect(.invalidRequest, "capabilities") { _ = try await s.provider.capabilities(at: location) }
            try await expect(.invalidRequest, "list") { _ = try await s.provider.list(location, after: nil) }
            try await expect(.invalidRequest, "stat") { _ = try await s.provider.stat(location) }
            try await expect(.invalidRequest, "read") { _ = try await s.provider.read(location, range: .all, expecting: nil) }
            try await expect(.invalidRequest, "write") { try await s.save("x", to: inside) }
            try await expect(.invalidRequest, "createFolder") { _ = try await s.provider.createFolder(inside) }
            try await expect(.invalidRequest, "delete") { try await s.provider.delete(location, recursively: false, expecting: nil) }
            if s.has(.serverMove) {
                try await expect(.invalidRequest, "move out") { _ = try await s.provider.move(own, to: inside, disposition: .createNew) }
                try await expect(.invalidRequest, "move in") { _ = try await s.provider.move(location, to: s.at("b"), disposition: .createNew) }
            }
            if s.has(.serverCopy) {
                try await expect(.invalidRequest, "copy out") { _ = try await s.provider.copy(own, to: inside, disposition: .createNew) }
            }
        }
        try await s.requireNames(["a"], "after the refusals")
    }

    // MARK: Delete, move, copy

    static func deleteRemovesTheItemOnly(_ s: ConformanceSubject) async throws {
        let file = try await s.save("x", to: s.at("a"))
        try await s.save("kept", to: s.at("ab"))
        let folder = try await s.provider.createFolder(s.at("docs")).location
        try await s.provider.delete(file.location, recursively: false, expecting: file.version)
        try await s.provider.delete(folder, recursively: false, expecting: nil)
        try await expect(.notFound, "stat of a deleted file") { _ = try await s.provider.stat(file.location) }
        try await s.requireNames(["ab"], "after the deletes")
    }

    static func aFullFolderIsNotDeletedUnasked(_ s: ConformanceSubject) async throws {
        let folder = try await s.provider.createFolder(s.at("docs")).location
        let inner = try await s.provider.createFolder(ConformanceSubject.child(folder, "inner")).location
        let file = try await s.save("kept", to: ConformanceSubject.child(inner, "a")).location
        try await s.save("beside", to: s.at("beside"))
        try await expect(.folderNotEmpty, "deleting a full folder") {
            try await s.provider.delete(folder, recursively: false, expecting: nil)
        }
        try await s.requireText("kept", in: file, "the file in the folder")
        guard s.has(.recursiveDelete) else {
            try await expect(.unsupported, "a recursive delete") { try await s.provider.delete(folder, recursively: true, expecting: nil) }
            try await s.requireText("kept", in: file, "the file in the folder")
            return
        }
        try await s.provider.delete(folder, recursively: true, expecting: nil)
        try await s.requireNames(["beside"], "after the recursive delete")
    }

    static func deleteNoticesAnotherEdit(_ s: ConformanceSubject) async throws {
        let seen = try await s.save("one", to: s.at("a"))
        guard let version = seen.version else { return }
        try await s.save("their longer edit", to: seen.location, .replace(expecting: nil))
        try await expect(.changed, "deleting a version that is gone") {
            try await s.provider.delete(seen.location, recursively: false, expecting: version)
        }
        try await s.requireText("their longer edit", in: s.at("a"), "the other edit")
    }

    static func moveMovesFilesAndFolders(_ s: ConformanceSubject) async throws {
        let file = try await s.save("text", to: s.at("a")).location
        guard s.has(.serverMove) else {
            try await expect(.unsupported, "a move") { _ = try await s.provider.move(file, to: s.at("b"), disposition: .createNew) }
            try await s.requireNames(["a"], "after the refusal")
            return
        }
        let renamed = try await s.provider.move(file, to: s.at("b"), disposition: .createNew)
        try require(renamed.location.displayName == "b", "move returned the name \(renamed.location.displayName ?? "")")
        try await s.requireNames(["b"], "after a rename")
        // Letter case only
        let upper = try await s.provider.move(renamed.location, to: s.at("B"), disposition: .createNew)
        try await s.requireNames(["B"], "after a rename that changes the letter case")

        let docs = try await s.provider.createFolder(s.at("docs")).location
        _ = try await s.provider.move(upper.location, to: ConformanceSubject.child(docs, "c"), disposition: .createNew)
        try await s.requireNames(["docs"], "after a move into a folder")
        let papers = try await s.provider.move(docs, to: s.at("papers"), disposition: .createNew)
        try require(papers.kind == .folder, "a moved folder is a \(papers.kind)")
        try await s.requireNames(["papers"], "after a folder was renamed")
        try await s.requireText("text", in: s.at("papers", "c"), "the file that went along")
    }

    static func moveDestroysNothingUnasked(_ s: ConformanceSubject) async throws {
        guard s.has(.serverMove) else { return }
        let source = try await s.save("source", to: s.at("a")).location
        let target = try await s.save("target", to: s.at("b"))
        try await expect(.alreadyExists, "moving over a file") {
            _ = try await s.provider.move(source, to: target.location, disposition: .createNew)
        }
        let edited = try await s.save("a longer target", to: target.location, .replace(expecting: nil))
        if let version = target.version {
            try await expect(.changed, "moving over a version that is gone") {
                _ = try await s.provider.move(source, to: target.location, disposition: .replace(expecting: version))
            }
        }
        try await s.requireText("source", in: source, "the source")
        try await s.requireText("a longer target", in: edited.location, "the target")
        let moved = try await s.provider.move(source, to: edited.location, disposition: .replace(expecting: edited.version))
        try await s.requireText("source", in: moved.location, "after replacing on purpose")
        try await s.requireNames(["b"], "after replacing on purpose")

        let folder = try await s.provider.createFolder(s.at("docs")).location
        try await s.save("inner", to: ConformanceSubject.child(folder, "x"))
        do {
            _ = try await s.provider.move(folder, to: s.at("docs", "sub"), disposition: .createNew)
            throw ConformanceFailure(description: "a folder was moved into itself")
        } catch is FileSystemError {}
        try await s.requireText("inner", in: s.at("docs", "x"), "a folder that could not be moved into itself")
    }

    static func copyLeavesTheSource(_ s: ConformanceSubject) async throws {
        let source = try await s.save("source", to: s.at("a")).location
        guard s.has(.serverCopy) else {
            try await expect(.unsupported, "a copy") { _ = try await s.provider.copy(source, to: s.at("b"), disposition: .createNew) }
            try await s.requireNames(["a"], "after the refusal")
            return
        }
        let copy = try await s.provider.copy(source, to: s.at("b"), disposition: .createNew)
        try require(copy.location != source, "the copy is the source")
        try await s.requireText("source", in: source, "the source")
        try await s.requireText("source", in: copy.location, "the copy")
        try await s.save("changed", to: source, .replace(expecting: nil))
        try await s.requireText("source", in: copy.location, "the copy, after the source was edited")
        try await expect(.alreadyExists, "copying over a file") {
            _ = try await s.provider.copy(source, to: copy.location, disposition: .createNew)
        }
        try await s.requireText("source", in: copy.location, "the copy that was in the way")
        let replaced = try await s.provider.copy(source, to: copy.location, disposition: .replace(expecting: copy.version))
        try await s.requireText("changed", in: replaced.location, "after replacing on purpose")
        if let version = copy.version {
            try await expect(.changed, "copying over a version that is gone") {
                _ = try await s.provider.copy(source, to: replaced.location, disposition: .replace(expecting: version))
            }
        }
        let folder = try await s.provider.createFolder(s.at("docs")).location
        try await expect(.wrongKind, "copying a folder") { _ = try await s.provider.copy(folder, to: s.at("docs2"), disposition: .createNew) }
        try await s.requireNames(["a", "b", "docs"], "at the end")
    }

    // MARK: Links, trash, changes

    static func aLinkIsNotFollowed(_ s: ConformanceSubject) async throws {
        guard s.has(.symlinks) else {
            try await expect(.unsupported, "a link") { _ = try await s.provider.createSymlink(s.at("link"), target: "a") }
            try await s.requireNames([], "after the refusal")
            return
        }
        try await s.save("target", to: s.at("a"))
        let link = try await s.provider.createSymlink(s.at("link"), target: "a")
        try require(link.kind == .symlink(target: "a"), "createSymlink returned \(link.kind)")
        try requireSame(link, try await s.provider.stat(link.location), "createSymlink and stat")
        try await expect(.wrongKind, "reading a link") { _ = try await s.provider.read(link.location, range: .all, expecting: nil) }
        try await expect(.alreadyExists, "a link over a file") { _ = try await s.provider.createSymlink(s.at("a"), target: "x") }
        try await expect(.alreadyExists, "a file over a link") { try await s.save("x", to: link.location) }

        let dangling = try await s.provider.createSymlink(s.at("dangling"), target: "nowhere")
        try require(try await s.provider.stat(dangling.location).kind == .symlink(target: "nowhere"), "a dangling link is not reported as a link")
        try await expect(.notFound, "listing a dangling link") { _ = try await s.provider.list(dangling.location, after: nil) }
        try await s.requireNames(["a", "dangling", "link"], "with links")
        for item in [link, dangling] { try await s.provider.delete(item.location, recursively: false, expecting: nil) }
        try await s.requireNames(["a"], "after deleting the links")
        try await s.requireText("target", in: s.at("a"), "what the deleted link pointed to")
    }

    static func trashCanBeUndone(_ s: ConformanceSubject) async throws {
        let file = try await s.save("text", to: s.at("a")).location
        guard s.has(.trash) else {
            try await expect(.unsupported, "trash") { _ = try await s.provider.trash(file) }
            try await s.requireNames(["a"], "after the refusal")
            return
        }
        let trashed = try await s.provider.trash(file)
        try require(trashed.original == file, "the trash remembers another place")
        try await s.requireNames([], "after trash")
        let other = try await s.save("newer", to: s.at("a"))
        try await expect(.alreadyExists, "restoring where something else is") { _ = try await s.provider.restore(trashed) }
        try await s.requireText("newer", in: other.location, "the item in the way")
        try await s.provider.delete(other.location, recursively: false, expecting: nil)
        try await s.requireText("text", in: try await s.provider.restore(trashed).location, "the restored file")
        try await s.requireNames(["a"], "after restore")
        try await expect(.notFound, "restoring twice") { _ = try await s.provider.restore(trashed) }
    }

    static func watchReportsAChange(_ s: ConformanceSubject) async throws {
        guard s.capabilities.changes == .push else {
            try await expect(.unsupported, "watch") { _ = try await s.provider.watch(s.folder) }
            return
        }
        let changes = try await s.provider.watch(s.folder)
        try await s.save("x", to: s.at("a"))
        // A minute, because a busy CI runner can stall that long
        let arrived = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                for try await _ in changes { return true }
                return false
            }
            group.addTask {
                try await Task.sleep(for: .seconds(60))
                return false
            }
            defer { group.cancelAll() }
            return try await group.next() ?? false
        }
        try require(arrived, "no change was reported")
        try await expect(.notFound, "watching a folder that does not exist") { _ = try await s.provider.watch(s.at("missing")) }
    }

    // MARK: Names and limits

    static func unusualNamesSurvive(_ s: ConformanceSubject) async throws {
        let names = ["with space", " leading", "-rf", ".hidden", "100%", "a%2Fb", "q?x=1&y#z", "semi;colon", "quote'\"", "back\\slash",
                     "caf\u{E9}", "日本語", "👩‍👩‍👧", "$(id)", "*", "a:b", "tab\tname", "line\nbreak"]
            .filter { s.capabilities.names.problem(with: RemoteName($0)!) == nil }
        for name in names {
            let entry = try await s.save("content of \(name)", to: s.at(name))
            try await s.requireText("content of \(name)", in: s.at(name), "the typed location")
            try await s.requireText("content of \(name)", in: entry.location, "the returned location")
        }
        // What `displayName` makes of a name depends on where it lives: only a server's name is cleaned for the screen
        try await s.requireNames(names.compactMap { s.at($0).displayName }, "the listing")
        for entry in try await s.provider.listAll(s.folder) {
            try requireSame(entry, try await s.provider.stat(entry.location), "list and stat")
            try await s.provider.delete(entry.location, recursively: false, expecting: nil)
        }
        try await s.requireNames([], "after deleting each of them")
    }

    static func aNameAgainstTheRulesIsRefused(_ s: ConformanceSubject) async throws {
        let rules = s.capabilities.names
        var bad = rules.forbiddenCharacters.map { "a\($0)b" } + rules.reservedNames.flatMap { [$0, "\($0.uppercased()).txt"] }
        if !rules.allowsTrailingDotOrSpace { bad += ["dot.", "space "] }
        if let limit = rules.maxNameBytes {
            bad.append(String(repeating: "x", count: limit + 1))
            let longest = String(repeating: "x", count: limit)
            // Some servers also limit the whole path, which only they know
            if limit <= 255 {
                let file = try await s.save("x", to: s.at(longest)).location
                try await s.provider.delete(file, recursively: false, expecting: nil)
            }
        }
        for name in bad where RemoteName(name) != nil {
            try await expect(.invalidName, "a file called \"\(name.prefix(20))\"") { try await s.save("x", to: s.at(name)) }
            try await expect(.invalidName, "a folder called \"\(name.prefix(20))\"") { _ = try await s.provider.createFolder(s.at(name)) }
        }
        try await s.requireNames([], "after the refusals")
    }

    static func letterCaseIsAsPromised(_ s: ConformanceSubject) async throws {
        try await s.save("lower", to: s.at("report"))
        switch s.capabilities.names.isCaseSensitive {
        case true?:
            try await s.save("upper", to: s.at("REPORT"))
            try await s.requireNames(["REPORT", "report"], "with both spellings")
            try await s.requireText("upper", in: s.at("REPORT"), "the other spelling")
        case false?:
            try await expect(.alreadyExists, "the other spelling of a taken name") { try await s.save("upper", to: s.at("REPORT")) }
            try await s.requireNames(["report"], "after the refusal")
        case nil:
            // Either answer is fine, as long as nothing is lost
            do {
                try await s.save("upper", to: s.at("REPORT"))
            } catch let error as FileSystemError {
                try require(error.code == .alreadyExists, "the other spelling failed with \(error.code)")
            }
        }
        try await s.requireText("lower", in: s.at("report"), "the first file")
    }

    static func aFileTooLargeIsRefusedBeforeSending(_ s: ConformanceSubject) async throws {
        guard let limit = s.capabilities.maxFileSize else { return }
        try await expect(.fileTooLarge, "a file above the limit") {
            _ = try await s.provider.write(s.at("a"), options: WriteOptions(size: limit + 1))
        }
        try await s.requireNames([], "after the refusal")
    }

    static func spaceIsBelievable(_ s: ConformanceSubject) async throws {
        guard let space = try await s.provider.space(at: s.folder) else { return }
        for value in [space.available, space.total].compactMap({ $0 }) { try require(value >= 0, "a negative space: \(value)") }
        if let available = space.available, let total = space.total {
            try require(available <= total, "\(available) bytes free of \(total)")
        }
    }

    // MARK: Cancelling and overlapping

    static func aCancelledCallChangesNothing(_ s: ConformanceSubject) async throws {
        let file = try await s.save("text", to: s.at("a"))
        let writer = try await s.provider.write(s.at("b"), options: WriteOptions())
        try await writer.write(Data("x".utf8))
        var calls: [(String, @Sendable () async throws -> Void)] = [
            ("list", { _ = try await s.provider.list(s.folder, after: nil) }),
            ("stat", { _ = try await s.provider.stat(file.location) }),
            ("read", { _ = try await s.provider.read(file.location, range: .all, expecting: nil) }),
            ("createFolder", { _ = try await s.provider.createFolder(s.at("docs")) }),
            ("delete", { try await s.provider.delete(file.location, recursively: false, expecting: nil) }),
            ("commit", { _ = try await writer.commit() }),
        ]
        if s.has(.serverMove) { calls.append(("move", { _ = try await s.provider.move(file.location, to: s.at("c"), disposition: .createNew) })) }
        if s.has(.serverCopy) { calls.append(("copy", { _ = try await s.provider.copy(file.location, to: s.at("c"), disposition: .createNew) })) }
        if s.has(.trash) { calls.append(("trash", { _ = try await s.provider.trash(file.location) })) }
        for (name, call) in calls {
            guard case .failure(let error) = await cancelled(call) else {
                throw ConformanceFailure(description: "\(name) went on in a cancelled task")
            }
            try require(error is CancellationError, "\(name) in a cancelled task threw \(error)")
        }
        try await writer.abort()
        try await s.requireNames(["a"], "after the cancelled calls")
        try await s.requireText("text", in: file.location, "the file")
    }

    static func abortWorksFromACancelledTask(_ s: ConformanceSubject) async throws {
        let writer = try await s.provider.write(s.at("a"), options: WriteOptions())
        try await writer.write(Data("half".utf8))
        if case .failure(let error) = await cancelled({ try await writer.abort() }) {
            throw ConformanceFailure(description: "abort threw \(error)")
        }
        let kept = try await s.save("text", to: s.at("kept")).location
        let reader = try await s.provider.read(kept, range: .all, expecting: nil)
        _ = await cancelled { await reader.close() }
        try await s.requireNames(["kept"], "after the abort")
    }

    static func callsCanOverlap(_ s: ConformanceSubject) async throws {
        // More at once than the provider sends: it has to queue the rest, not refuse them
        let count = s.capabilities.maxConcurrentRequests * 3
        let names = (0..<count).map { "f\($0)" }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for name in names {
                group.addTask {
                    let file = try await s.save("content of \(name)", to: s.at(name)).location
                    try await s.requireText("content of \(name)", in: file, "a file written next to others")
                }
            }
            try await group.waitForAll()
        }
        try await s.requireNames(names, "after the overlapping writes")
    }

    static func disconnectIsNotTheEnd(_ s: ConformanceSubject) async throws {
        let file = try await s.save("text", to: s.at("a")).location
        await s.provider.disconnect()
        await s.provider.disconnect()
        try await s.requireText("text", in: file, "after a disconnect")
    }
}
