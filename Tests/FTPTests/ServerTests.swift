import Foundation
import NSpaceContracts
import NSpaceTestSupport
import NSpaceWeb
import Testing
@testable import FTP

/// What the contract does not say, against the server in `TinyFTP`
@Suite(.timeLimit(.minutes(2))) struct FTPServerTests {
    private static let hasTLS = TestIdentity.one != nil && TestIdentity.other != nil

    // MARK: Encryption

    @Test func aServerWithoutTLSGetsNoName() async throws {
        try await withServer { (server, _) async throws in
            let files = try files(port: server.port, .explicit)
            let error = await failure { _ = try await files.list(files.root, after: nil) }
            #expect(error?.code == .unsupported && error?.detail == Message.noEncryption)
            #expect(server.log == ["AUTH TLS"])
        }
    }

    @Test(.enabled(if: hasTLS), arguments: [TinyFTP.Habits.Protection.explicit, .implicit])
    func anUnknownCertificateGetsNoName(_ protection: TinyFTP.Habits.Protection) async throws {
        let trust = Trust(false)
        try await withServer(.init(protection: protection), trust: trust) { (server, files) async throws in
            #expect(await failure { _ = try await files.list(files.root, after: nil) }?.code == .untrustedServer)
            #expect(!server.log.contains { $0.hasPrefix("USER") || $0.hasPrefix("PASS") })
            #expect(await trust.identities.map(\.sha256) == [TestIdentity.one!.sha256])
        }
    }

    @Test(.enabled(if: hasTLS)) func aServerThatDoesNotEncryptFilesIsRefused() async throws {
        let habits = TinyFTP.Habits(protection: .explicit, override: { _, verb, _ in verb == "PROT" ? "536 Not here." : nil })
        try await withServer(habits) { (server, files) async throws in
            let error = await failure { _ = try await files.list(files.root, after: nil) }
            #expect(error?.code == .unsupported && error?.detail == Message.openFiles)
            #expect(server.count("MLSD") == 0 && server.count("EPSV") == 0)
        }
    }

    @Test(.enabled(if: hasTLS)) func dataResumesTheSessionAndNobodyIsAskedTwice() async throws {
        let trust = Trust()
        try await withServer(.init(protection: .explicit), trust: trust) { (server, files) async throws in
            try await files.save("hello", to: files.root.child("a"))
            let text = try await files.text(files.root.child("a"))
            #expect(text == "hello")
            #expect(server.resumed.count >= 2 && !server.resumed.contains(false))
            #expect(await trust.identities.count == 1)
        }
    }

    @Test(.enabled(if: hasTLS)) func dataWithoutTheSessionNeedsTheSameCertificate() async throws {
        let trust = Trust()
        try await withServer(.init(protection: .explicit, forgetsSessions: true), trust: trust) { (server, files) async throws in
            server["/a"] = .init(data: Data("hello".utf8))
            let text = try await files.text(files.root.child("a"))
            #expect(text == "hello")
            #expect(server.resumed == [false])
            #expect(await trust.identities.count == 1)
        }
        try await withServer(.init(protection: .explicit, isIntercepted: true), trust: trust) { (server, files) async throws in
            server["/a"] = .init(data: Data("hello".utf8))
            #expect(await failure { _ = try await files.text(files.root.child("a")) }?.code == .untrustedServer)
            #expect(await failure { try await files.save("secret", to: files.root.child("b")) }?.code == .untrustedServer)
            #expect(server["/b"]?.data?.isEmpty != false)
            #expect(await trust.identities.count == 3, "once for each control connection, and never for a data connection")
        }
    }

    @Test(.enabled(if: hasTLS)) func aRefusedHandshakeIsExplainedByTheServer() async throws {
        try await withServer(.init(protection: .explicit, wantsResumption: true, forgetsSessions: true)) { (server, files) async throws in
            let error = await failure { _ = try await files.list(files.root, after: nil) }
            #expect(error?.code == .serverFailure && error?.detail?.contains("session reuse") == true)
        }
    }

    /// Without its goodbye, a list that is cut off looks like a short one
    @Test(.enabled(if: hasTLS)) func anEncryptedListThatIsCutOffIsRefused() async throws {
        try await withServer(.init(protection: .explicit, isRude: true)) { (server, files) async throws in
            server["/a"] = .init(data: Data("hello".utf8))
            #expect(await failure { _ = try await files.list(files.root, after: nil) }?.code == .interrupted)
            // The size tells for a file
            let text = try await files.text(files.root.child("a"))
            #expect(text == "hello")
        }
    }

    // MARK: Signing in

    @Test func aWrongPasswordIsAskedForAgain() async throws {
        let credentials = Credentials("wrong", "secret")
        try await withServer(.init(password: "secret"), credentials: credentials) { (_, files) async throws in
            _ = try await files.list(files.root, after: nil)
            _ = try await files.stat(files.root)
            #expect(await credentials.asked == [false, true])
        }
    }

    @Test func askingEnds() async throws {
        try await withServer(.init(password: "secret"), credentials: Credentials("wrong")) { (server, files) async throws in
            #expect(await failure { _ = try await files.list(files.root, after: nil) }?.code == .authenticationFailed)
            #expect(server.count("PASS") <= 4)
        }
        try await withServer(.init(password: "secret"), credentials: Credentials(nil)) { (server, files) async throws in
            #expect(await failure { _ = try await files.list(files.root, after: nil) }?.code == .authenticationRequired)
            #expect(server.count("PASS") == 0)
        }
    }

    @Test func aPasswordCannotHoldACommand() async throws {
        try await withServer(credentials: Credentials("a\r\nDELE /a")) { (server, files) async throws in
            server["/a"] = .init(data: Data())
            #expect(await failure { _ = try await files.list(files.root, after: nil) }?.code == .authenticationFailed)
            #expect(server.count("PASS") == 0 && server["/a"] != nil)
        }
    }

    @Test func hostUserAndNamesCannotHoldACommand() async throws {
        #expect(throws: FileSystemError.self) { try files(port: 21, user: "me\r\nDELE /a") }
        #expect(throws: FileSystemError.self) { try files(port: 21, host: "a\r\nb") }
        try await withServer { (server, files) async throws in
            #expect(RemoteName("a\0b") == nil)
            for name in ["a\r\nDELE b", "a\nb"].compactMap({ RemoteName($0) }) {
                let place = FileLocation.remote(files.root.remote!.appending(name))
                #expect(await failure { _ = try await files.createFolder(place) }?.code == .invalidName)
                #expect(await failure { _ = try await files.stat(place) }?.code == .invalidName)
            }
            #expect(server.log.isEmpty)
        }
    }

    // MARK: Connections

    @Test func aServerWithTooManyConnectionsIsWaitedForAndThenSaysSo() async throws {
        var patience = quick
        patience.crowd = .milliseconds(200)
        try await withServer(.init(mostConnections: 1), patience: patience) { (server, files) async throws in
            server["/a"] = .init(data: Data(count: 5_000_000))
            let reader = try await files.read(files.root.child("a"), range: .all, expecting: nil)
            let error = await failure { _ = try await files.list(files.root, after: nil) }
            #expect(error?.code == .throttled && error?.detail?.contains("too many") == true)
            await reader.close()
            #expect(try await files.list(files.root, after: nil).entries.count == 1)
        }
    }

    @Test func aFurtherCallTakesTheConnectionThatIsGivenBack() async throws {
        try await withServer(.init(mostConnections: 1)) { (server, files) async throws in
            server["/a"] = .init(data: Data(count: 5_000_000))
            let reader = try await files.read(files.root.child("a"), range: .all, expecting: nil)
            async let page = files.list(files.root, after: nil)
            while try await reader.read(upTo: 1 << 20) != nil {}
            #expect(try await page.entries.count == 1)
            await reader.close()
        }
    }

    @Test func aConnectionThatDiedWhileIdleIsReplaced() async throws {
        try await withServer { (server, files) async throws in
            _ = try await files.stat(files.root)
            server.hangUp()
            #expect(await eventually { server.connections == 0 })
            _ = try await files.createFolder(files.root.child("a"))
            #expect(server.count("MKD") == 1)
        }
    }

    /// The answer to one command must never pass for that of the next
    @Test func anAnswerTooManyEndsTheConnection() async throws {
        let once = Locked(true)
        let habits = TinyFTP.Habits(override: { _, verb, _ in verb == "MKD" && once.withLock({ isFirst in defer { isFirst = false }; return isFirst }) ? "257 Made.\r\n250 Gone." : nil })
        try await withServer(habits) { (server, files) async throws in
            #expect(await failure { _ = try await files.createFolder(files.root.child("a")) } != nil)
            server["/b"] = .init(data: Data())
            try await files.delete(files.root.child("b"), recursively: false, expecting: nil)
            #expect(server["/b"] == nil)
        }
    }

    @Test func theAddressInAnAnswerIsNotUsed() async throws {
        try await withServer(.init(hasEPSV: false, address: "192,0,2,1")) { (server, files) async throws in
            server["/a"] = .init(data: Data("hello".utf8))
            let text = try await files.text(files.root.child("a"))
            #expect(text == "hello")
            _ = try await files.list(files.root, after: nil)
            #expect(server.count("EPSV") == 1, "asked once")
        }
    }

    @Test func aPortOfAnotherServiceIsRefused() async throws {
        let habits = TinyFTP.Habits(override: { _, verb, _ in verb == "EPSV" ? "229 Extended (|||22|)" : nil })
        try await withServer(habits) { (_, files) async throws in
            #expect(await failure { _ = try await files.list(files.root, after: nil) }?.code == .unsupported)
        }
    }

    // MARK: Listing

    @Test func namesThatAreNotUTF8CanBeOpened() async throws {
        for style in [TinyFTP.Habits.Style.machine, .unix, .windows] {
            try await withServer(.init(style: style)) { (server, files) async throws in
                let path = Data("/caf".utf8) + Data([0xE9])
                server[path] = .init(data: Data("old".utf8))
                server[Data("/x".utf8) + Data([0xFF])] = .init(data: Data())
                let page = try await files.list(files.root, after: nil)
                #expect(page.entries.count == 1 && page.unsafeNames == 1)
                let file = page.entries[0].location
                #expect(try await files.text(file) == "old")
                try await files.save("new", to: file, .replace(expecting: nil))
                #expect(server[path]?.data == Data("new".utf8))
                try await files.delete(file, recursively: false, expecting: nil)
                #expect(server[path] == nil)
            }
        }
    }

    @Test(arguments: [0, 2, -5]) func listsForPeopleHaveNoVersionsButTheRightDates(_ zone: Int) async throws {
        try await withServer(.init(style: .unix, zone: zone)) { (server, files) async throws in
            let modified = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 - 7200 + 21)
            server["/a"] = .init(data: Data("x".utf8), modified: modified)
            server["/.hidden"] = .init(data: Data())
            let entries = try await files.list(files.root, after: nil).entries
            #expect(entries.count == 2 && entries.allSatisfy { $0.version == nil })
            let shown = try #require(entries.first { $0.location == files.root.child("a") }?.modified)
            #expect(abs(shown.timeIntervalSince(modified)) < 60)
            let stat = try await files.stat(files.root.child("a"))
            #expect(stat.modified == shown && stat.version == nil)
        }
    }

    @Test func machineListsHaveWeakVersions() async throws {
        try await withServer { (server, files) async throws in
            server["/a"] = .init(data: Data("x".utf8))
            let version = try await files.stat(files.root.child("a")).version
            #expect(version?.strength == .weak)
            #expect(try await files.list(files.root, after: nil).entries.first?.version == version)
        }
    }

    @Test func aFolderWithSomethingUnreadableIsNotDeleted() async throws {
        for style in [TinyFTP.Habits.Style.machine, .unix] {
            // This server would delete it with all it holds
            try await withServer(.init(style: style)) { (server, files) async throws in
                server["/a"] = .init()
                server[Data("/a/".utf8) + Data([0xFF])] = .init(data: Data())
                #expect(await failure { try await files.delete(files.root.child("a"), recursively: false, expecting: nil) }?.code == .folderNotEmpty)
                #expect(server.count("RMD") == 0)
            }
        }
    }

    @Test func aForbiddenItemIsNotAMissingOne() async throws {
        for (style, missing) in [(TinyFTP.Habits.Style.machine, "Introuvable."), (.unix, "Introuvable.")] {
            try await withServer(.init(style: style, missing: missing)) { (server, files) async throws in
                server["/a"] = .init(isForbidden: true)
                #expect(await failure { _ = try await files.list(files.root.child("a"), after: nil) }?.code == .permissionDenied)
                #expect(await failure { _ = try await files.list(files.root.child("b"), after: nil) }?.code == .notFound)
                #expect(await failure { _ = try await files.stat(files.root.child("b")) }?.code == .notFound)
                #expect(await failure { _ = try await files.createFolder(files.root.child("a").child("b")) }?.code != .notFound)
            }
        }
    }

    // MARK: Reading

    @Test(arguments: [TinyFTP.Habits.Style.machine, .unix]) func aFileThatIsCutOffIsNotWhole(_ style: TinyFTP.Habits.Style) async throws {
        try await withServer(.init(style: style, cut: 3)) { (server, files) async throws in
            server.habits.cut = nil
            server["/a"] = .init(data: Data("hello".utf8))
            _ = try await files.stat(files.root.child("a"))
            let reader = Task {
                try await files.text(files.root.child("a"))
            }
            #expect(try await reader.value == "hello")
            let cutting = TinyFTP.Habits(style: style, override: { server, verb, _ in
                if verb == "RETR" { server.habits.cut = 3 }
                return nil
            })
            server.habits = cutting
            #expect(await failure { _ = try await files.text(files.root.child("a")) }?.code == .interrupted)
        }
    }

    @Test(arguments: [TinyFTP.Habits.Style.machine, .unix]) func aFileThatChangesUnderAReaderIsNoticed(_ style: TinyFTP.Habits.Style) async throws {
        try await withServer(.init(style: style)) { (server, files) async throws in
            server["/a"] = .init(data: Data(count: 20_000_000), modified: Date(timeIntervalSinceNow: -90_000))
            let reader = try await files.read(files.root.child("a"), range: .all, expecting: nil)
            _ = try await reader.read(upTo: 10)
            server["/a"]?.modified = Date(timeIntervalSinceNow: -5000)
            #expect(await failure { while try await reader.read(upTo: 1 << 20) != nil {} }?.code == .changed)
            await reader.close()
        }
    }

    // MARK: Writing

    private func hidden(_ server: TinyFTP) -> [String] { server.names().filter { $0.hasPrefix(".nspace") } }

    @Test func aFileStoredInPartIsRefusedAndTheOldOneStays() async throws {
        for style in [TinyFTP.Habits.Style.machine, .unix] {
            try await withServer(.init(style: style, damage: { $0.dropLast() })) { (server, files) async throws in
                server["/a"] = .init(data: Data("old".utf8))
                let error = await failure { try await files.save("new content", to: files.root.child("a"), .replace(expecting: nil)) }
                #expect(error?.code == .serverFailure && error?.effect == FileSystemError.Effect.none && error?.detail == Message.incomplete)
                #expect(server["/a"]?.data == Data("old".utf8) && hidden(server).isEmpty)
            }
        }
    }

    /// The old file has its hidden name when the server refuses to give the new one its place
    @Test func aRefusedReplacementGivesTheOldFileBack() async throws {
        let habits = TinyFTP.Habits(override: { server, verb, text in
            verb == "RNTO" && text == "/a" && server.names().contains { $0.hasPrefix(".nspace-partial") } && server.count("RNTO /a") == 1 ? "550 Not now." : nil
        })
        try await withServer(habits) { (server, files) async throws in
            server["/a"] = .init(data: Data("old".utf8))
            let error = await failure { try await files.save("new", to: files.root.child("a"), .replace(expecting: nil)) }
            #expect(error?.effect == FileSystemError.Effect.none)
            #expect(server["/a"]?.data == Data("old".utf8) && hidden(server).isEmpty)
        }
    }

    /// The same, and it will not give the old one back either: nothing is deleted, and the user is told the name
    @Test func whatCannotBePutBackIsKeptAndNamed() async throws {
        let habits = TinyFTP.Habits(override: { _, verb, text in verb == "RNTO" && text == "/a" ? "550 Not now." : nil })
        try await withServer(habits) { (server, files) async throws in
            server["/a"] = .init(data: Data("old".utf8))
            let error = await failure { try await files.save("new", to: files.root.child("a"), .replace(expecting: nil)) }
            #expect(error?.effect == .unknown)
            #expect(Set(hidden(server).compactMap { server["/" + $0]?.data }) == [Data("old".utf8), Data("new".utf8)])
            let old = try #require(hidden(server).first { $0.hasPrefix(".nspace-old") })
            #expect(error?.detail?.contains(old) == true)
        }
    }

    /// The server takes the new name, and its answer is lost
    @Test(arguments: [true, false]) func aLostAnswerToTheLastStepIsLookedUp(_ isDone: Bool) async throws {
        let from = Locked(""), once = Locked(true)
        let habits = TinyFTP.Habits(override: { server, verb, text in
            if verb == "RNFR" { from.withLock { $0 = text } }
            guard verb == "RNTO", text == "/a", once.withLock({ isFirst in defer { isFirst = false }; return isFirst }) else { return nil }
            if isDone {
                let source = from.withLock { $0 }
                server["/a"] = server[source]
                server[source] = nil
            }
            return ""
        })
        try await withServer(habits) { (server, files) async throws in
            server["/a"] = .init(data: Data("old".utf8))
            if isDone {
                #expect(try await files.save("new!", to: files.root.child("a"), .replace(expecting: nil)).size == 4)
                #expect(server["/a"]?.data == Data("new!".utf8))
            } else {
                let error = await failure { try await files.save("new!", to: files.root.child("a"), .replace(expecting: nil)) }
                #expect(error?.effect == FileSystemError.Effect.none)
                #expect(server["/a"]?.data == Data("old".utf8))
            }
            #expect(hidden(server).isEmpty)
        }
    }

    @Test func aLostAnswerIsUnknownAndNotRepeated() async throws {
        let habits = TinyFTP.Habits(override: { server, verb, text in
            if verb == "MKD" { server[text] = .init() } else if verb == "DELE" { server[text] = nil } else if verb != "RNTO" { return nil }
            return ""
        })
        try await withServer(habits) { (server, files) async throws in
            #expect(await failure { _ = try await files.createFolder(files.root.child("a")) }?.effect == .unknown)
            #expect(server.count("MKD") == 1)
            server["/b"] = .init(data: Data())
            #expect(await failure { try await files.delete(files.root.child("b"), recursively: false, expecting: nil) }?.effect == .unknown)
            #expect(server.count("DELE") == 1)
            server["/c"] = .init(data: Data())
            #expect(await failure { _ = try await files.move(files.root.child("c"), to: files.root.child("d"), disposition: .createNew) }?.effect == .unknown)
            #expect(server.count("RNTO") == 1)
        }
    }

    @Test func aMoveOverAFileKeepsTheOldOneUntilTheEnd() async throws {
        for overwrite in [TinyFTP.Habits.Overwrite.replaces, .refuses, .deletesFirst] {
            try await withServer(.init(overwrite: overwrite)) { (server, files) async throws in
                server["/a"] = .init(data: Data("new".utf8))
                server["/b"] = .init(data: Data("old".utf8))
                _ = try await files.move(files.root.child("a"), to: files.root.child("b"), disposition: .replace(expecting: nil))
                #expect(server.names() == ["b"] && server["/b"]?.data == Data("new".utf8))
                #expect(server.log.last { $0.hasPrefix("DELE") }?.contains(".nspace-old-") == true)
            }
        }
    }

    /// On a server where letter case does not count, the file itself is found under its new name. It must not be replaced by itself.
    @Test(arguments: [false, true]) func aChangeOfLetterCaseGoesByAThirdName(_ isRefused: Bool) async throws {
        let habits = TinyFTP.Habits(override: { server, verb, text in
            if isRefused, verb == "RNTO", text == "/A" { return "550 Not now." }
            return verb == "MLST" && text == "/A" && server["/a"] != nil ? "250-Here:\r\n type=file;size=3;modify=20260101000000; /A\r\n250 End" : nil
        })
        try await withServer(habits) { (server, files) async throws in
            server["/a"] = .init(data: Data("old".utf8))
            let error = await failure { _ = try await files.move(files.root.child("a"), to: files.root.child("A"), disposition: .createNew) }
            #expect((error != nil) == isRefused && error?.effect != .unknown)
            #expect(server.names() == [isRefused ? "a" : "A"])
            #expect(server.count("DELE") == 0)
        }
    }

    @Test func aFileInTheWayIsReportedBeforeTheUpload() async throws {
        try await withServer { (server, files) async throws in
            server["/a"] = .init(data: Data("old".utf8))
            #expect(await failure { _ = try await files.write(files.root.child("a"), options: .init(disposition: .createNew)) }?.code == .alreadyExists)
            #expect(server.count("STOR") == 0)
        }
    }

    @Test func anUploadThatIsGivenUpLeavesNothing() async throws {
        for protection in [TinyFTP.Habits.Protection.none] + (Self.hasTLS ? [.explicit] : []) {
            try await withServer(.init(protection: protection)) { (server, files) async throws in
                let writer = try await files.write(files.root.child("a"), options: .init(disposition: .createNew))
                try await writer.write(Data(count: 100_000))
                try await writer.abort()
                #expect(server.names().isEmpty)

                let task = Task {
                    let writer = try await files.write(files.root.child("a"), options: .init(disposition: .createNew))
                    do {
                        while true { try await writer.write(Data(count: 100_000)) }
                    } catch {
                        try await writer.abort()
                        throw error
                    }
                }
                #expect(await eventually { server.names().count == 1 })
                task.cancel()
                await #expect(throws: CancellationError.self) { try await task.value }
                // The cancel may come before the server has answered, and then the file is removed on the side
                #expect(await eventually { server.names().isEmpty })
                #expect(try await files.list(files.root, after: nil).entries.isEmpty)
            }
        }
    }

    @Test func aReaderClosedEarlyDoesNotDisturbTheNext() async throws {
        try await withServer { (server, files) async throws in
            server["/a"] = .init(data: Data(count: 20_000_000))
            server["/b"] = .init(data: Data("hello".utf8))
            for _ in 0..<5 {
                let reader = try await files.read(files.root.child("a"), range: .all, expecting: nil)
                _ = try await reader.read(upTo: 10)
                await reader.close()
                #expect(try await files.text(files.root.child("b")) == "hello")
            }
            #expect(await eventually { server.connections <= 2 })
        }
    }

    @Test func aFullDiskIsNamed() async throws {
        let habits = TinyFTP.Habits(override: { _, verb, _ in verb == "STOR" ? "552 Quota exceeded." : nil })
        try await withServer(habits) { (_, files) async throws in
            #expect(await failure { try await files.save("x", to: files.root.child("a")) }?.code == .quotaExceeded)
        }
    }

    @Test func theFolderOfTheUserIsFound() async throws {
        let habits = TinyFTP.Habits(override: { _, verb, _ in verb == "PWD" ? "257 \"/home/me\" is current" : nil })
        try await withServer(habits) { (_, files) async throws in
            #expect(try await files.locate("~/x", from: files.root) == files.root.child("home").child("me").child("x"))
            #expect(try await files.locate("/y", from: files.root) == files.root.child("y"))
        }
    }
}

/// Servers that are silent, slow, wrong or hostile
@Suite(.timeLimit(.minutes(2))) struct FTPHostileTests {
    private static let impatient = FTPPatience(connecting: .milliseconds(400), silence: .milliseconds(400), work: .milliseconds(400), cleaning: .milliseconds(400), crowd: .milliseconds(200))
    private typealias Step = ScriptedServer.Step

    /// What a list of the root ends with
    private func listing(_ steps: [Step], _ patience: FTPPatience = impatient) async throws -> FileSystemError? {
        try await ScriptedServer.run(connections: Array(repeating: steps, count: 4)) { server in
            let files = try files(port: Int(server.port), patience: patience)
            let error = await failure { _ = try await files.list(files.root, after: nil) }
            await files.disconnect()
            return error
        }
    }

    private static func signedIn(_ features: String = "211-F\r\n MLST type*;size*;modify*;\r\n211 E\r\n") -> [Step] {
        [.send("220 ok\r\n"), .receive(.line), .send("331 ok\r\n"), .receive(.line), .send("230 ok\r\n"), .receive(.line), .send(features),
         .receive(.line), .send("200 ok\r\n"), .receive(.line), .send("257 \"/\"\r\n")]
    }

    @Test func silenceEnds() async throws {
        #expect(try await listing([.silence])?.code == .timedOut)
        #expect(try await listing([.send("220 ok\r\n"), .silence])?.code == .timedOut)
        #expect(try await listing(Self.signedIn() + [.silence])?.code == .timedOut)
    }

    /// Each byte comes in time, and the whole never does
    @Test func aTrickleEnds() async throws {
        #expect(try await listing([.send(Data(String(repeating: "220-x\r\n", count: 2000).utf8), slowlyBy: 1, every: .milliseconds(20))])?.code == .timedOut)
    }

    @Test func anotherProtocolIsNamed() async throws {
        for text in ["SSH-2.0-OpenSSH_9.9\r\n", "HTTP/1.1 400 Bad Request\r\n\r\n", "\0\0\0\u{1}\r\n"] {
            #expect(try await listing([.send(text), .silence])?.detail == Message.notFTP, "\(text)")
        }
    }

    @Test func endlessAnswersEnd() async throws {
        #expect(try await listing([.send(Data(repeating: 65, count: 1 << 20)), .silence], quick)?.code == .serverFailure)
        #expect(try await listing([.send(Data(String(repeating: "220-x\r\n", count: 100_000).utf8)), .silence], quick)?.code == .serverFailure)
    }

    @Test func anEndAtAnyPointIsAnError() async throws {
        let all = Self.signedIn()
        for count in stride(from: 1, through: all.count, by: 2) { #expect(try await listing(Array(all.prefix(count)) + [.close]) != nil, "\(count)") }
    }

    /// The server said no at the door, so this is not about the password
    @Test func aFullServerIsNamed() async throws {
        let error = try await listing([.send("421 Too many users.\r\n"), .close])
        #expect(error?.code == .throttled && error?.detail == "Too many users.")
    }

    /// Text that someone puts before the encryption must not count as the first encrypted answer
    @Test func textBeforeTheEncryptionIsRefused() async throws {
        try await ScriptedServer.run([.send("220 ok\r\n"), .expect("AUTH TLS\r\n"), .send("234 go\r\n230 You are in.\r\n"), .silence]) { server in
            let trust = Trust()
            let files = try files(port: Int(server.port), .explicit, trust: trust, patience: Self.impatient)
            #expect(await failure { _ = try await files.list(files.root, after: nil) }?.code == .serverFailure)
            #expect(server.received() == Data("AUTH TLS\r\n".utf8))
            #expect(await trust.identities.isEmpty)
            await files.disconnect()
        }
    }

    @Test func aCancelDoesNotWaitForTheServer() async throws {
        try await ScriptedServer.run(Self.signedIn() + [.receive(.line), .silence]) { server in
            let files = try files(port: Int(server.port))
            let task = Task { _ = try await files.list(files.root, after: nil) }
            #expect(await eventually { String(decoding: server.received(), as: UTF8.self).contains("CWD") })
            let start = SuspendingClock.now
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(SuspendingClock.now - start < .seconds(15))
            await files.disconnect()
        }
    }
}
