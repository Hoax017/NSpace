import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing

private struct Server: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let profile: InMemoryFileSystem.Profile

    init(_ name: String, _ profile: InMemoryFileSystem.Profile, _ change: (inout InMemoryFileSystem.Profile) -> Void = { _ in }) {
        testDescription = name
        var profile = profile
        change(&profile)
        self.profile = profile
    }
}

/// The kinds of server the later phases bring, and variants that reach rules the plain profiles skip
private let servers = [
    Server("full", .full), Server("sftp", .sftp), Server("ftp", .ftp), Server("webDAV", .webDAV), Server("smb", .smb),
    Server("s3", .s3), Server("drive", .googleDrive), Server("drive, one item a page", .googleDrive) { $0.pageSize = 1 },
    Server("small", .full) {
        $0.pageSize = 3
        $0.capacity = 100_000
        $0.capabilities.maxFileSize = 50_000
    },
]

@Suite(.timeLimit(.minutes(5))) struct InMemoryConformanceTests {
    @Test(arguments: servers, ProviderConformance.rules)
    fileprivate func conforms(_ server: Server, _ rule: ConformanceRule) async throws {
        let system = InMemoryFileSystem(server.profile)
        try await rule.verify {
            ConformanceSubject(provider: system, folder: system.root, capabilities: server.profile.capabilities)
        }
        #expect(await system.unfinishedUploads == 0)
    }

    /// A rule may not count on having the whole connection for itself
    @Test(arguments: ProviderConformance.rules) func conformsBelowAFolder(_ rule: ConformanceRule) async throws {
        let system = InMemoryFileSystem(.full)
        try await system.seed("beside", "kept")
        let folder = try await system.seedFolder("work/here")
        try await rule.verify { ConformanceSubject(provider: system, folder: folder, capabilities: system.profile.capabilities) }
        #expect(await system.text("beside") == "kept")
    }

    @Test func rulesHaveNamesOfTheirOwn() {
        #expect(Set(ProviderConformance.rules.map(\.name)).count == ProviderConformance.rules.count)
    }
}

/// One mistake a provider could make
private enum Flaw: String, CaseIterable, Sendable {
    case hidesAFeature, overwritesTakenNames, ignoresTheExpectedVersion, checksOnlyWhenTheUploadBegins, writesInPlace
    case forgetsToClean, emptiesFoldersUnasked, returnsOnePageOnly, missingFolderLooksEmpty, sticksToCancelledWork
    case ignoresTheRange, returnsAnEmptyChunk, acceptsForeignLocations, movesOverAnything
    case acceptsBadNames, neverReportsChanges, dropsTheDate, refusesOverlappingCalls, staysDisconnected

    /// The rule that has to notice
    var rule: String {
        switch self {
        case .hidesAFeature: "capabilities are what was promised"
        case .overwritesTakenNames: "a taken name is not overwritten"
        case .ignoresTheExpectedVersion: "replace notices another edit"
        case .checksOnlyWhenTheUploadBegins: "a name taken during the upload is not overwritten"
        case .writesInPlace: "nothing shows before commit"
        case .forgetsToClean: "abort leaves nothing"
        case .emptiesFoldersUnasked: "a full folder is not deleted unasked"
        case .returnsOnePageOnly: "pages add up to the folder"
        case .missingFolderLooksEmpty: "only a folder can be listed"
        case .sticksToCancelledWork: "a cancelled call changes nothing"
        case .ignoresTheRange: "a range gives those bytes"
        case .returnsAnEmptyChunk: "a written file reads back"
        case .acceptsForeignLocations: "a foreign location is refused"
        case .movesOverAnything: "move destroys nothing unasked"
        case .acceptsBadNames: "a name against the rules is refused"
        case .neverReportsChanges: "watch reports a change"
        case .dropsTheDate: "the date is kept when promised"
        case .refusesOverlappingCalls: "calls can overlap"
        case .staysDisconnected: "disconnect is not the end"
        }
    }
}

/// A provider with one mistake in it, to see that the suite finds it
private actor FlawedProvider: FileSystemProvider {
    private let base: InMemoryFileSystem
    private let flaw: Flaw
    private var running = 0
    private var isDisconnected = false

    init(_ base: InMemoryFileSystem, _ flaw: Flaw) {
        self.base = base
        self.flaw = flaw
    }

    func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        var result = try await base.capabilities(at: location)
        if flaw == .hidesAFeature { result.features.remove(.trash) }
        return result
    }

    func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage {
        do {
            let page = try await base.list(folder, after: cursor)
            return flaw == .returnsOnePageOnly ? ListPage(entries: page.entries) : page
        } catch let error as FileSystemError where flaw == .missingFolderLooksEmpty && error.code == .notFound {
            return ListPage(entries: [])
        }
    }

    func stat(_ location: FileLocation) async throws -> FileEntry {
        if flaw == .acceptsForeignLocations, location.remote?.connection != base.connection { return try await base.stat(base.root) }
        return try await base.stat(location)
    }

    func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        if isDisconnected { throw FileSystemError(.offline, at: file) }
        let reader = try await base.read(file, range: flaw == .ignoresTheRange ? .all : range, expecting: version)
        return flaw == .returnsAnEmptyChunk ? ChattyReader(base: reader) : reader
    }

    func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter {
        if flaw == .refusesOverlappingCalls {
            guard running == 0 else { throw FileSystemError(.throttled, at: file) }
            running += 1
            defer { running -= 1 }
            await Task.yield()
            return try await base.write(file, options: options)
        }
        var options = options
        switch (flaw, options.disposition) {
        case (.overwritesTakenNames, .createNew), (.ignoresTheExpectedVersion, .replace): options.disposition = .replace(expecting: nil)
        case (.dropsTheDate, _): options.modified = nil
        case (.checksOnlyWhenTheUploadBegins, .createNew):
            _ = try await base.write(file, options: options)
            options.disposition = .replace(expecting: nil)
        case (.writesInPlace, _): try await base.seed(file.remote!.components.map(\.name.value).joined(separator: "/"), "")
        case (.acceptsBadNames, _):
            let parent = file.parent!.remote!
            return try await base.write(.remote(parent.appending(RemoteName(sanitizing: "accepted"))), options: options)
        default: break
        }
        if flaw == .writesInPlace { options.disposition = .replace(expecting: nil) }
        let writer = try await base.write(file, options: options)
        return flaw == .forgetsToClean ? LitteringWriter(base: writer, system: base) : writer
    }

    func setModificationDate(_ date: Date, of item: FileLocation) async throws -> FileEntry {
        try await base.setModificationDate(date, of: item)
    }

    func createFolder(_ folder: FileLocation) async throws -> FileEntry { try await base.createFolder(folder) }

    func createSymlink(_ link: FileLocation, target: String) async throws -> FileEntry {
        try await base.createSymlink(link, target: target)
    }

    func move(_ item: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        try await base.move(item, to: target, disposition: flaw == .movesOverAnything ? .replace(expecting: nil) : disposition)
    }

    func copy(_ file: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        try await base.copy(file, to: target, disposition: disposition)
    }

    func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        if flaw == .sticksToCancelledWork {
            let base = base
            return try await Task { try await base.delete(item, recursively: recursively, expecting: version) }.value
        }
        try await base.delete(item, recursively: recursively || flaw == .emptiesFoldersUnasked, expecting: version)
    }

    func trash(_ item: FileLocation) async throws -> TrashedEntry { try await base.trash(item) }
    func restore(_ item: TrashedEntry) async throws -> FileEntry { try await base.restore(item) }

    func watch(_ folder: FileLocation) async throws -> AsyncThrowingStream<FolderChange, any Error> {
        if flaw == .neverReportsChanges { return AsyncThrowingStream { $0.finish() } }
        return try await base.watch(folder)
    }

    func space(at location: FileLocation) async throws -> StorageSpace? { try await base.space(at: location) }

    func disconnect() async { isDisconnected = flaw == .staysDisconnected }
}

private struct ChattyReader: FileReader {
    let base: any FileReader
    var entry: FileEntry { base.entry }
    func read(upTo count: Int) async throws -> Data? { try await base.read(upTo: count) ?? Data() }
    func close() async { await base.close() }
}

/// Leaves its staged file behind
private struct LitteringWriter: FileWriter {
    let base: any FileWriter
    let system: InMemoryFileSystem
    func write(_ data: Data) async throws { try await base.write(data) }
    func commit() async throws -> FileEntry { try await base.commit() }
    func abort() async throws {
        try await base.abort()
        try await system.seed(".nspace-partial-1")
    }
}

@Suite(.timeLimit(.minutes(5))) struct ConformanceSuiteTests {
    @Test(arguments: Flaw.allCases) fileprivate func aFlawIsNoticed(_ flaw: Flaw) async throws {
        let rule = try #require(ProviderConformance.rules.first { $0.name == flaw.rule })
        var profile = InMemoryFileSystem.Profile.full
        if flaw == .acceptsBadNames { profile = .smb }
        if flaw == .returnsOnePageOnly { profile.pageSize = 3 }
        let system = InMemoryFileSystem(profile)
        await #expect(throws: ConformanceFailure.self) {
            try await rule.verify {
                ConformanceSubject(provider: FlawedProvider(system, flaw), folder: system.root, capabilities: system.profile.capabilities)
            }
        }
    }

    @Test func aFailureNamesTheRuleAndCleansUp() async throws {
        let system = InMemoryFileSystem()
        await system.setOnline(false)
        let rule = try #require(ProviderConformance.rules.first { $0.name == "an empty file is a file" })
        do {
            try await rule.verify {
                ConformanceSubject(provider: system, folder: system.root, capabilities: system.profile.capabilities) {
                    await system.setOnline(true)
                }
            }
            Issue.record("The provider was offline")
        } catch let failure as ConformanceFailure {
            #expect(failure.description.hasPrefix("an empty file is a file: unexpected error"))
        }
        #expect(try await system.stat(system.root).kind == .folder)
    }
}
