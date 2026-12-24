import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing

/// The place a path written by the user names
@Suite struct LocateTests {
    @Test func aPathIsFollowedWithoutLeavingTheConnection() {
        let root = RemoteLocation(connection: ConnectionID())
        #expect(root.following("a//b/./../c")?.displayPath == "/a/c")
        #expect(root.following("a")?.following("/b")?.displayPath == "/b")
        #expect(root.following("../../..") == root)
        #expect(root.following("") == root)
        #expect(root.following("a\0b") == nil)
    }

    @Test func withoutAHomeTheRootStandsInAndATildeIsRefused() async throws {
        let server = InMemoryFileSystem()
        #expect(try await server.locate("", from: server.root) == server.root)
        #expect(try await server.locate("/a/b", from: server.root) == server.location("a/b"))
        for path in ["~", "~/a"] {
            await #expect { try await server.locate(path, from: server.root) } throws: { ($0 as? FileSystemError)?.code == .unsupported }
        }
        await server.setHome("home/me")
        #expect(try await server.locate("", from: server.root) == server.location("home/me"))
        #expect(try await server.locate("~/a", from: server.root) == server.location("home/me/a"))
        #expect(try await server.locate("/a", from: server.root) == server.location("a"))
    }

    /// What a provider that knows no home gets from the contract
    @Test func theContractsOwnAnswer() async throws {
        struct Plain: FileSystemProvider {
            let base = InMemoryFileSystem()
            func capabilities(at location: FileLocation) async throws -> ProviderCapabilities { try await base.capabilities(at: location) }
            func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage { try await base.list(folder, after: cursor) }
            func stat(_ location: FileLocation) async throws -> FileEntry { try await base.stat(location) }
            func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
                try await base.read(file, range: range, expecting: version)
            }
            func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter { try await base.write(file, options: options) }
            func createFolder(_ folder: FileLocation) async throws -> FileEntry { try await base.createFolder(folder) }
            func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
                try await base.delete(item, recursively: recursively, expecting: version)
            }
        }
        let plain = Plain(), root = plain.base.root
        #expect(try await plain.locate("", from: root) == root)
        #expect(try await plain.locate("a/b", from: root) == plain.base.location("a/b"))
        for (path, code) in [("~/a", FileSystemError.Code.unsupported), ("a\0", .invalidName)] {
            await #expect { try await plain.locate(path, from: root) } throws: { ($0 as? FileSystemError)?.code == code }
        }
        await #expect(throws: FileSystemError.self) { try await plain.locate("", from: FileLocation(onThisMac: URL(fileURLWithPath: "/"))) }
    }
}
