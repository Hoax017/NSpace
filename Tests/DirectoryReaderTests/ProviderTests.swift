import Foundation
import LocalFiles
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import DirectoryReader

extension DirectoryReader {
    /// What the app gives it
    init() { self.init(fileSystems: LocalFiles()) }
}

private struct One: FileSystemResolving {
    let system: InMemoryFileSystem
    func provider(for location: FileLocation) async throws -> any FileSystemProvider { system }
}

/// Reading through the file system contract (V2b)
@Suite struct ProviderTests {
    @Test func aRemoteFolderIsReadToItsLastPage() async throws {
        var profile = InMemoryFileSystem.Profile.webDAV
        profile.pageSize = 2
        let system = InMemoryFileSystem(profile)
        for name in ["c", "a", ".hidden", "b", "d"] { _ = try await system.seed("/\(name)") }
        try await system.seedRawName("../evil")
        let reader = DirectoryReader(fileSystems: One(system: system))
        let shown = try await reader.load(ReadRequest(location: system.root))
        #expect(shown.items.map(\.name) == ["a", "b", "c", "d"] && shown.location == system.root && shown.unsafeNames == 1)
        #expect(try shown.items.first?.location == #require(system.location("/a")))
        #expect(try await reader.load(ReadRequest(location: system.root, includeHidden: true)).items.count == 5)
    }

    @Test func aPageThatFailsFailsTheFolder() async throws {
        var profile = InMemoryFileSystem.Profile.webDAV
        profile.pageSize = 1
        let system = InMemoryFileSystem(profile)
        for name in ["a", "b", "c"] { _ = try await system.seed("/\(name)") }
        await system.inject(.init(.list, .interrupted, skipping: 1))
        let error = await #expect(throws: DirectoryReadError.self) {
            _ = try await DirectoryReader(fileSystems: One(system: system)).load(ReadRequest(location: system.root))
        }
        #expect(error?.errorClass == .transient)
    }

    @Test func aCancelledLoadStopsWhileTheServerIsSilent() async throws {
        let system = InMemoryFileSystem(.webDAV)
        await system.hold(.list)
        let task = Task { try await DirectoryReader(fileSystems: One(system: system)).load(ReadRequest(location: system.root)) }
        await system.waitUntilHeld(.list)
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    /// The sentences and classes a pane showed when it read the disk itself
    @Test func errorsOfThisMacReadAsTheyDid() async throws {
        let dir = try FaultFixture.tempDir("nspace-dr")
        defer { FaultFixture.remove(dir) }
        let file = dir.appendingPathComponent("file"), closed = dir.appendingPathComponent("closed"), link = dir.appendingPathComponent("link")
        try FaultFixture.write(to: file)
        try FaultFixture.write(to: closed.appendingPathComponent("a"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: closed)

        func check(_ url: URL, _ expected: ErrorClass) async {
            var system = ""
            do { _ = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) } catch { system = error.localizedDescription }
            let error = await #expect(throws: DirectoryReadError.self) { _ = try await DirectoryReader().load(ReadRequest(directory: url)) }
            #expect(!system.isEmpty && error?.localizedDescription == system && error?.errorClass == expected, "\(url.lastPathComponent)")
        }
        await check(dir.appendingPathComponent("none"), .external)
        await check(file, .transient)
        await check(link, .transient)
        try await FaultFixture.withUnreadable(closed) { await check(closed, .external) }
    }
}
