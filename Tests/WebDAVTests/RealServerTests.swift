import CryptoKit
import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import WebDAV

/// What the conformance suite does not ask, against the Apache of macOS
@Suite(.enabled("the httpd of macOS cannot run here") { ApacheServer.shared != nil }, .timeLimit(.minutes(5)))
struct RealServerTests {
    private struct Place {
        let provider: WebDAV
        let root: FileLocation
        let disk: URL
        var names: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: disk.path).sorted() } }
    }

    private func place(_ area: String = "open", secure: Bool = false, _ credentials: any CredentialSource = TestCredentials(nil), trust: any ServerTrust = TestTrust(false),
                       patience: WebDAVPatience = WebDAVPatience()) throws -> Place {
        let server = try #require(ApacheServer.shared)
        let (disk, path) = try server.newFolder(in: area)
        let profile = profile(port: secure ? server.securePort : server.plainPort, path: path, tls: secure, user: ApacheServer.user)
        return Place(provider: try WebDAV(profile: profile, credentials: credentials, trust: trust, patience: patience), root: profile.root, disk: disk)
    }

    // MARK: TLS and sign-in

    @Test func anUnknownCertificateIsRefusedBeforeASecretIsAskedFor() async throws {
        let trust = TestTrust(false), credentials = TestCredentials(ApacheServer.password)
        let place = try place("basic", secure: true, credentials, trust: trust)
        let error = await failure { _ = try await place.provider.createFolder(place.root.child("a")) }
        #expect(error?.code == .untrustedServer && error?.effect == FileSystemError.Effect.none)
        #expect(await credentials.questions.isEmpty)
        let server = try #require(ApacheServer.shared)
        let identity = try #require(await trust.asked.first)
        #expect(identity == ServerIdentity(kind: .tlsCertificate, host: "127.0.0.1", port: server.securePort, label: "NSpace test",
                                           sha256: Data(SHA256.hash(data: server.certificate))))
    }

    @Test func anAcceptedCertificateLetsAPasswordThrough() async throws {
        let place = try place("basic", secure: true, TestCredentials("wrong", ApacheServer.password), trust: TestTrust(true))
        _ = try await place.provider.createFolder(place.root.child("a"))
        #expect(try place.names == ["a"])
    }

    @Test func theUserHasTimeToReadAFingerprint() async throws {
        // On a busy machine the server itself can be late. If the question counted as silence, no attempt could succeed.
        var isListed = false
        for _ in 0..<10 where !isListed {
            let place = try place(secure: true, trust: TestTrust(true, after: .milliseconds(1500)), patience: WebDAVPatience(silence: .seconds(1)))
            do {
                isListed = try await place.provider.listAll(place.root).isEmpty
            } catch let error as FileSystemError where error.code == .timedOut {}
        }
        #expect(isListed)
    }

    @Test func aPasswordOverPlainHTTPNeedsTheUser() async throws {
        let port = try #require(ApacheServer.shared).plainPort, no = TestTrust(false), yes = TestTrust(false, clearText: true)
        let credentials = TestCredentials(ApacheServer.password)
        let refused = try place("basic", credentials, trust: no)
        #expect(await failure { _ = try await refused.provider.list(refused.root, after: nil) }?.code == .untrustedServer)
        #expect(await credentials.questions.isEmpty)
        let accepted = try place("basic", TestCredentials(ApacheServer.password), trust: yes)
        #expect(try await accepted.provider.listAll(accepted.root).isEmpty)
        #expect(await no.askedForClearText == ["127.0.0.1:\(port)"])
        #expect(await yes.askedForClearText == ["127.0.0.1:\(port)"])
    }

    // MARK: Files

    @Test(arguments: ["open", "digest"]) func aLargeFileGoesBothWays(_ area: String) async throws {
        let place = try place(area, TestCredentials(ApacheServer.password))
        let part = Data((0..<1 << 20).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }), parts = 48
        for (name, size) in [("known", Int64(part.count * parts)), ("unknown", nil)] {
            let writer = try await place.provider.write(place.root.child(name), options: WriteOptions(size: size))
            var hash = SHA256()
            for index in 0..<parts {
                var data = part
                data[0] = UInt8(index)
                hash.update(data: data)
                try await writer.write(data)
            }
            let entry = try await writer.commit()
            #expect(entry.size == Int64(part.count * parts))
            let reader = try await place.provider.read(entry.location, range: .all, expecting: entry.version)
            var found = SHA256()
            while let data = try await reader.read(upTo: 100_000) { found.update(data: data) }
            #expect(found.finalize() == hash.finalize())
        }
        #expect(try place.names == ["known", "unknown"])
    }

    @Test func anUploadThatIsCancelledLeavesNothing() async throws {
        let place = try place()
        let writer = try await place.provider.write(place.root.child("a"), options: WriteOptions(size: 1 << 30))
        let upload = Task { while true { try await writer.write(Data(count: 1 << 20)) } }
        #expect(try await eventually { try place.names.count == 1 })
        #expect(try place.names.allSatisfy { $0.hasPrefix(".") })
        upload.cancel()
        await #expect(throws: CancellationError.self) { try await upload.value }
        try await writer.abort()
        #expect(try await eventually { try place.names.isEmpty })
    }

    @Test func aFolderThatCannotBeWrittenSaysSo() async throws {
        let place = try place()
        try FaultFixture.write(to: place.disk.appendingPathComponent("a"))
        try await FaultFixture.withReadOnly(place.disk) {
            for call in [{ _ = try await place.provider.createFolder(place.root.child("b")) },
                         { try await place.provider.delete(place.root.child("a"), recursively: false, expecting: nil) }] as [() async throws -> Void] {
                let error = await failure(call)
                #expect(error?.code == .permissionDenied || error?.code == .serverFailure, "\(String(describing: error))")
            }
            let writer = try await place.provider.write(place.root.child("b"), options: WriteOptions())
            try await writer.write(Data("x".utf8))
            #expect(await failure { _ = try await writer.commit() } != nil)
            // Apache may answer the clean-up with an error of its own, which is then reported
            _ = await failure { try await writer.abort() }
        }
        #expect(try place.names == ["a"])
    }

    /// The disk of a Mac takes "a" and "A" for one name. `Overwrite: T` on it would delete the item before it moves.
    @Test func aNewSpellingLosesNothing() async throws {
        let place = try place()
        try FaultFixture.write(Data("text".utf8), to: place.disk.appendingPathComponent("docs/readme"))
        guard FileManager.default.fileExists(atPath: place.disk.appendingPathComponent("DOCS").path) else { return }
        let docs = place.root.child("docs")
        let moved = try await place.provider.move(docs.child("readme"), to: docs.child("README"), disposition: .replace(expecting: nil))
        #expect(moved.location.displayName == "README")
        _ = try await place.provider.move(docs, to: place.root.child("Docs"), disposition: .createNew)
        #expect(try place.names == ["Docs"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: place.disk.appendingPathComponent("Docs").path) == ["README"])
        // The same place under another spelling of the folder
        _ = try await place.provider.move(place.root.child("Docs").child("README"), to: place.root.child("DOCS").child("README"), disposition: .replace(expecting: nil))
        #expect(await failure { _ = try await place.provider.move(place.root.child("Docs"), to: place.root.child("DOCS").child("x"), disposition: .createNew) }?.code == .invalidRequest)
        #expect(await failure { _ = try await place.provider.copy(place.root.child("Docs").child("README"), to: place.root.child("Docs").child("readme"),
                                                                  disposition: .replace(expecting: nil)) }?.code == .invalidRequest)
        #expect(try String(contentsOf: place.disk.appendingPathComponent("Docs/README"), encoding: .utf8) == "text")
    }

    @Test func aFolderNobodyExpectedIsNotReplaced() async throws {
        let place = try place()
        let file = place.root.child("a")
        let writer = try await place.provider.write(file, options: WriteOptions(disposition: .replace(expecting: nil)))
        try await writer.write(Data("x".utf8))
        try FaultFixture.write(to: place.disk.appendingPathComponent("a/precious"))
        #expect(await failure { _ = try await writer.commit() }?.code == .wrongKind)
        try await writer.abort()
        #expect(FileManager.default.fileExists(atPath: place.disk.appendingPathComponent("a/precious").path))
        #expect(try place.names == ["a"])
    }

    /// Apache calls a tag weak for a second, and strong after that
    @Test func aVersionStaysTheSameWhenItsTagGrowsStrong() async throws {
        let place = try place()
        let writer = try await place.provider.write(place.root.child("a"), options: WriteOptions())
        try await writer.write(Data("x".utf8))
        let fresh = try await writer.commit()
        #expect(fresh.version?.strength == .weak)
        try await Task.sleep(for: .milliseconds(2100))
        #expect(try await place.provider.stat(fresh.location) == fresh)
        // Somebody who looks at it only now gets a strong one
        try FaultFixture.write(to: place.disk.appendingPathComponent("b"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: place.disk.appendingPathComponent("b").path)
        #expect(try await place.provider.stat(place.root.child("b")).version?.strength == .strong)
        try await place.provider.delete(place.root.child("b"), recursively: false, expecting: nil)
    }

    @Test func disconnectingEndsAnOpenRead() async throws {
        let place = try place()
        try Data(count: 64 << 20).write(to: place.disk.appendingPathComponent("a"))
        let reader = try await place.provider.read(place.root.child("a"), range: .all, expecting: nil)
        _ = try await reader.read(upTo: 1)
        await place.provider.disconnect()
        let error = await failure { while try await reader.read(upTo: 1 << 20) != nil {} }
        #expect(error?.code == .interrupted)
        #expect(try await place.provider.listAll(place.root).count == 1)
    }
}
