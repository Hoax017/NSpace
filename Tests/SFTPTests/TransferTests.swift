import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import SFTP

// Against a real sftp-server: what the conformance suite is too small to show

@Suite(.timeLimit(.minutes(5))) struct SFTPTransferTests {
    @Test func aLargeFileGoesBothWays() async throws {
        let content = pattern(5_000_001)
        try await RealServer.run { server in
            let writer = try await server.files.write(server.at("big"), options: WriteOptions(size: Int64(content.count)))
            for start in stride(from: 0, to: content.count, by: 700_000) { try await writer.write(Data(content[start..<min(content.count, start + 700_000)])) }
            #expect(try await writer.commit().size == Int64(content.count))
            #expect(try Data(contentsOf: server.url("big")) == content)
            #expect(try await readAll(server.files.read(server.at("big"), range: .all, expecting: nil)) == content)
            let part = try await server.files.read(server.at("big"), range: ByteRange(offset: 1_234_567, length: 1_000_000), expecting: nil)
            #expect(try await readAll(part, by: 77_777) == Data(content[1_234_567..<2_234_567]))
            let copy = try await server.files.copy(server.at("big"), to: server.at("copy"), disposition: .createNew)
            #expect(copy.size == Int64(content.count))
            #expect(try Data(contentsOf: server.url("copy")) == content)
        }
    }

    @Test func pagesComeOneByOne() async throws {
        try await RealServer.run(pageSize: 150) { server in
            for index in 0..<1000 { try Data().write(to: server.url("f\(index)")) }
            let first = try await server.files.list(server.place, after: nil)
            let cursor = try #require(first.next)
            #expect(first.entries.count >= 150 && first.entries.count < 1000)
            #expect(await failure { _ = try await server.files.list(server.files.root, after: cursor) }?.code == .cursorExpired, "another folder")
            var names = first.entries.compactMap(\.location.displayName), next = first.next
            while let cursor = next {
                let page = try await server.files.list(server.place, after: cursor)
                names += page.entries.compactMap(\.location.displayName)
                next = page.next
            }
            #expect(names.count == 1000 && Set(names).count == 1000)
            #expect(await failure { _ = try await server.files.list(server.place, after: cursor) }?.code == .cursorExpired, "used once")
        }
    }

    /// Many answers for one wait: a listing must not cost a round trip per link
    @Test func linksAreReadWithTheListing() async throws {
        try await RealServer.run { server in
            for index in 0..<300 { try FileManager.default.createSymbolicLink(atPath: server.url("l\(index)").path, withDestinationPath: "t\(index)") }
            let entries = try await server.files.listAll(server.place)
            #expect(entries.count == 300)
            #expect(entries.allSatisfy { $0.kind == .symlink(target: "t\($0.location.displayName!.dropFirst())") })
        }
    }

    @Test func aFileChangedInPlaceDuringAReadIsNoticed() async throws {
        try await RealServer.run { server in
            try pattern(400_000).write(to: server.url("a"))
            let reader = try await server.files.read(server.at("a"), range: .all, expecting: nil)
            _ = try await reader.read(upTo: 10)
            let handle = try FileHandle(forWritingTo: server.url("a"))
            try handle.truncate(atOffset: 100)
            try handle.close()
            let error = await failure { _ = try await readAll(reader) }
            #expect(error?.code == .changed)
            await reader.close()
            #expect(await failure { _ = try await reader.read(upTo: 1) }?.code == .invalidRequest)
        }
    }

    @Test func aReplacedFileKeepsItsPermissionsAndIsNeverMoreOpen() async throws {
        try await RealServer.run { server in
            try Data("old".utf8).write(to: server.url("private"))
            chmod(server.url("private").path, 0o600)
            let writer = try await server.files.write(server.at("private"), options: WriteOptions(disposition: .replace(expecting: nil)))
            try await writer.write(Data("new".utf8))
            let staged = try #require(try server.names.first { $0.hasPrefix(".nspace-partial-") })
            #expect(try mode(server.url(staged)) == 0o600)
            _ = try await writer.commit()
            #expect(try mode(server.url("private")) == 0o600)
            #expect(try server.names == ["private"])
        }
    }

    private func mode(_ url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    @Test func aWriterThatIsForgottenLeavesNothing() async throws {
        try await RealServer.run { server in
            func forget() async throws {
                let writer = try await server.files.write(server.at("a"), options: WriteOptions())
                try await writer.write(Data("x".utf8))
            }
            try await forget()
            #expect(try await eventually { try server.names.isEmpty })
        }
    }

    @Test func aPipeIsNotOpened() async throws {
        try await RealServer.run { server in
            mkfifo(server.url("pipe").path, 0o600)
            let entry = try await server.files.stat(server.at("pipe"))
            #expect(entry.kind == .other)
            #expect(await failure { _ = try await server.files.read(server.at("pipe"), range: .all, expecting: nil) }?.code == .wrongKind)
        }
    }

    @Test func errorsSayWhatIsWrong() async throws {
        try await RealServer.run { server in
            try Data("x".utf8).write(to: server.url("file"))
            let below = try server.at("file").child("a")
            #expect(await failure { _ = try await server.files.createFolder(below) }?.code == .wrongKind)
            #expect(await failure { _ = try await server.files.write(below, options: WriteOptions()) }?.code == .wrongKind)
            #expect(await failure { _ = try await server.files.write(server.at("huge"), options: WriteOptions(size: .max)) }?.code == .quotaExceeded)
            #expect(await failure { _ = try await server.files.createFolder(server.files.root) }?.code == .alreadyExists)
            #expect(await failure { try await server.files.delete(server.files.root, recursively: false, expecting: nil) }?.code == .invalidRequest)
            let locked = server.url("locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
            try await FaultFixture.withMode(0o000, on: locked) {
                #expect(await failure { _ = try await server.files.listAll(server.at("locked")) }?.code == .permissionDenied)
            }
            try await FaultFixture.withReadOnly(locked) {
                #expect(await failure { _ = try await server.files.createFolder(server.at("locked").child("a")) }?.code == .permissionDenied)
            }
        }
    }

    @Test func aFullDiskIsNamed() async throws {
        let volume = try ScratchVolume()
        let files = fileSystem(serverPath)
        let place = try files.location(volume.url)
        let writer = try await files.write(place.child("a"), options: WriteOptions())
        let chunk = pattern(1 << 20)
        let error = await failure {
            for _ in 0..<64 { try await writer.write(chunk) }
            _ = try await writer.commit()
        }
        let space = try await files.space(at: place)
        #expect(error?.code == .quotaExceeded, "\(String(describing: error)) \(String(describing: space))")
        try await writer.abort()
        #expect(try await files.listAll(place).allSatisfy { $0.location.displayName?.hasPrefix(".nspace-partial-") == false })
        await files.disconnect()
    }

    @Test func aMoveToAnotherDiskIsLeftToTheCaller() async throws {
        let volume = try ScratchVolume()
        try await RealServer.run { server in
            try FileManager.default.createDirectory(at: server.url("folder"), withIntermediateDirectories: false)
            let target = try server.files.location(volume.url).child("folder")
            #expect(await failure { _ = try await server.files.move(server.at("folder"), to: target, disposition: .createNew) }?.code == .unsupported)
            #expect(try server.names == ["folder"])
        }
    }

    @Test func linksCanBeDated() async throws {
        try await RealServer.run { server in
            try Data("x".utf8).write(to: server.url("a"))
            let link = try await server.files.createSymlink(server.at("link"), target: "a")
            let before = try await server.files.stat(server.at("a")).modified
            let date = Date(timeIntervalSince1970: 1_500_000_000)
            #expect(try await server.files.setModificationDate(date, of: link.location).modified == date)
            #expect(try await server.files.stat(server.at("a")).modified == before)
        }
    }

    @Test func theHomeFolderIsFound() async throws {
        let folder = try FaultFixture.tempDir("nspace-sftp")
        defer { FaultFixture.remove(folder) }
        let files = fileSystem(serverPath, ["-d", folder.path])
        // The server resolves /var, which is a link
        let home = try files.root.child("private").appending(folder.path)
        let found = try await files.locate("", from: files.root), below = try await files.locate("~/docs", from: files.root)
        #expect(found == home)
        #expect(try below == home.child("docs"))
        let fixed = try await files.locate("/usr/lib", from: files.root)
        #expect(try fixed == files.root.appending("/usr/lib"))
        #expect(try await files.locate("~", from: files.root) == home)
        #expect(try await files.locate("docs/../x", from: files.root) == home.child("x"))
        #expect(await failure { _ = try await files.locate("a\0b", from: files.root) }?.code == .invalidName)
        #expect(await failure { _ = try await files.locate("", from: home) }?.code == .invalidRequest)
        await files.disconnect()
    }
}
