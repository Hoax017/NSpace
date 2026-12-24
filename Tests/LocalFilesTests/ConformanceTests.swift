import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
import LocalFiles

/// This Mac without its Trash. Other rules call `trash` too, on a missing item and in a cancelled task: with a mistake
/// in LocalFiles, they would put a test file in the Trash of whoever runs the tests.
private struct WithoutTrash: FileSystemProvider {
    let base = LocalFiles()

    func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        var result = try await base.capabilities(at: location)
        result.features.remove(.trash)
        return result
    }

    func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage { try await base.list(folder, after: cursor) }
    func stat(_ location: FileLocation) async throws -> FileEntry { try await base.stat(location) }
    func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        try await base.read(file, range: range, expecting: version)
    }
    func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter { try await base.write(file, options: options) }
    func createFolder(_ folder: FileLocation) async throws -> FileEntry { try await base.createFolder(folder) }
    func createSymlink(_ link: FileLocation, target: String) async throws -> FileEntry { try await base.createSymlink(link, target: target) }
    func setModificationDate(_ date: Date, of item: FileLocation) async throws -> FileEntry {
        try await base.setModificationDate(date, of: item)
    }
    func move(_ item: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        try await base.move(item, to: target, disposition: disposition)
    }
    func copy(_ file: FileLocation, to target: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        try await base.copy(file, to: target, disposition: disposition)
    }
    func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        try await base.delete(item, recursively: recursively, expecting: version)
    }
    func watch(_ folder: FileLocation) async throws -> AsyncThrowingStream<FolderChange, any Error> { try await base.watch(folder) }
    func space(at location: FileLocation) async throws -> StorageSpace? { try await base.space(at: location) }
    func disconnect() async { await base.disconnect() }
}

@Suite(.timeLimit(.minutes(5))) struct LocalConformanceTests {
    /// Left out: it moves a file to the user's real Trash. So trash and restore are not checked by the suite on this Mac.
    private static let usesTheRealTrash = "trash can be undone"

    private static let features: ProviderCapabilities.Features = [
        .serverMove, .serverCopy, .atomicReplace, .rangedRead, .recursiveDelete, .realFolders, .symlinks, .modificationDate, .settableDates,
    ]

    /// Every rule but one, in a temporary folder of its own
    @Test(arguments: ProviderConformance.rules.filter { $0.name != usesTheRealTrash })
    func conforms(_ rule: ConformanceRule) async throws {
        guard rule.name == "unusual names survive" else {
            return try await rule.verify { try Self.subject(WithoutTrash(), Self.features) }
        }
        // The rule compares names with `displayName`, and expects it to make control characters visible. NSpaceContracts
        // does so for a remote name only. No provider can change that, so it waits for a decision there.
        // `unusualNamesSurvive` below checks here what the rule is about.
        try await withKnownIssue {
            try await rule.verify { try Self.subject(WithoutTrash(), Self.features) }
        } matching: { issue in
            (issue.error as? ConformanceFailure)?.description.hasPrefix("unusual names survive: the listing: expected") == true
        }
    }

    @Test func unusualNamesSurvive() async throws {
        let names: Set = ["with space", " leading", "-rf", ".hidden", "100%", "a%2Fb", "back\\slash", "caf\u{E9}", "a:b", "tab\tname",
                          "line\nbreak", "\u{202E}fdp.exe"]
        let folder = try FaultFixture.tempDir("nspace-conformance")
        defer { FaultFixture.remove(folder) }
        let provider = WithoutTrash()
        for name in names {
            let writer = try await provider.write(try #require(FileLocation(fileURL: folder.appendingPathComponent(name))), options: WriteOptions())
            try await writer.write(Data(name.utf8))
            _ = try await writer.commit()
        }
        let entries = try await provider.listAll(try #require(FileLocation(fileURL: folder)))
        #expect(Set(entries.compactMap { $0.location.localURL?.lastPathComponent }) == names)
        for entry in entries {
            #expect(try await provider.stat(entry.location) == entry)
            let reader = try await provider.read(entry.location, range: .all, expecting: entry.version)
            // As text: a listing can spell the accent of "é" as a character of its own
            #expect(String(data: try #require(try await reader.read(upTo: 100)), encoding: .utf8) == entry.location.localURL?.lastPathComponent)
            await reader.close()
            try await provider.delete(entry.location, recursively: false, expecting: entry.version)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    /// The provider itself still says that it has a Trash. This rule only asks.
    @Test func promisesATrash() async throws {
        let rule = try #require(ProviderConformance.rules.first { $0.name == "capabilities are what was promised" })
        try await rule.verify { try Self.subject(LocalFiles(), Self.features.union(.trash)) }
    }

    @Test func onlyTheRuleOfTheTrashIsLeftOut() {
        #expect(ProviderConformance.rules.filter { $0.name == Self.usesTheRealTrash }.count == 1)
    }

    private static func subject(_ provider: any FileSystemProvider, _ features: ProviderCapabilities.Features) throws -> ConformanceSubject {
        let folder = try FaultFixture.tempDir("nspace-conformance")
        // Letter case and the largest file depend on the disk the tests run on, so the system is asked, not the provider
        let values = try folder.resourceValues(forKeys: [.volumeMaximumFileSizeKey])
        let capabilities = ProviderCapabilities(
            features: features, changes: .push, names: NameRules(isCaseSensitive: pathconf(folder.path, _PC_CASE_SENSITIVE) == 1),
            maxFileSize: values.volumeMaximumFileSize.map(Int64.init), maxConcurrentRequests: 8)
        return ConformanceSubject(provider: provider, folder: try #require(FileLocation(fileURL: folder)), capabilities: capabilities) {
            FaultFixture.remove(folder)
        }
    }
}
