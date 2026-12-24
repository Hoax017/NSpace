import Connections
import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Security
import Testing

/// In memory, and refuses what it is told to
final class FaultyCredentialStore: CredentialStore, @unchecked Sendable {
    enum Call { case read, contains, write, delete }
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var failures: [Call: any Error] = [:]
    private var readCount = 0

    var values: [String] { lock.withLock { items.values.map { String(decoding: $0, as: UTF8.self) }.sorted() } }
    var reads: Int { lock.withLock { readCount } }
    func fail(_ call: Call, _ error: (any Error)?) { lock.withLock { failures[call] = error } }

    private func run<T>(_ call: Call, _ body: () -> T) throws -> T {
        try lock.withLock {
            if call == .read { readCount += 1 }
            if let failure = failures[call] { throw failure }
            return body()
        }
    }

    func read(account: String) throws -> Data? { try run(.read) { items[account] } }
    func contains(account: String) throws -> Bool { try run(.contains) { items[account] != nil } }
    func write(_ data: Data, account: String) throws { try run(.write) { items[account] = data } }
    func delete(account: String) throws { try run(.delete) { items[account] = nil } }
}

private func sftp(_ name: String, folder: UUID? = nil) -> SavedConnection {
    SavedConnection(name: name, folderID: folder, host: "example.test", user: "me", options: .sftp(SFTPOptions()))
}

private func reason(_ body: () async throws -> Void) async -> ConnectionError.Reason? {
    do { try await body() } catch { return (error as? ConnectionError)?.reason }
    return nil
}

@Suite final class ConnectionLibraryTests {
    let dir: URL
    let store = FaultyCredentialStore()
    var file: URL { dir.appendingPathComponent(ConnectionLibrary.fileName) }

    init() throws { dir = try FaultFixture.tempDir("nspace-connections") }
    deinit { FaultFixture.remove(dir) }

    private func library() -> ConnectionLibrary { ConnectionLibrary(directory: dir, credentials: store) }

    @Test func everyKindSurvivesARelaunch() async throws {
        let folder = ConnectionFolder(name: "Work")
        let all: [ConnectionOptions] = [
            .sftp(SFTPOptions(authentication: .key, identityPath: "~/.ssh/id_ed25519")),
            .ftp(FTPOptions(passive: false)), .ftps(FTPSOptions(implicit: true)), .webdav(WebDAVOptions(usesTLS: false, authentication: .token)),
            .smb(SMBOptions(share: "Public", domain: "HOME")), .s3(S3Options(region: "eu-west-3", bucket: "b", pathStyle: true)),
        ]
        #expect(Set(all.map(\.kind)) == Set(ConnectionKind.allCases))
        let saved = all.map {
            SavedConnection(name: "\($0.kind)", folderID: folder.id, host: "example.test", port: 2222, user: "me", initialPath: "/srv", options: $0)
        }
        let first = library()
        try await first.save(folder)
        for connection in saved { try await first.save(connection) }

        let list = try await library().list()

        #expect(list.connections == saved)
        #expect(list.folders == [folder])
    }

    @Test func noSecretReachesTheFile() async throws {
        let library = library()
        let connection = sftp("One")
        try await library.save(connection, secrets: [.password: .set(Secret("hunter2"))])
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("hunter2"))
        #expect(store.values == ["hunter2"])
        #expect(try await library.secret(.password, of: connection.id)?.reveal() == Data("hunter2".utf8))
        #expect(try await library.savedSecrets(of: connection.id) == [.password])
    }

    @Test func aSecretNeverPrints() {
        let secret = Secret("hunter2")
        var dumped = ""
        dump(["x": SecretChange.set(secret)], to: &dumped)
        for text in ["\(secret)", String(reflecting: secret), String(describing: [secret]), "\(SecretChange.set(secret))", dumped] {
            #expect(!text.contains("hunter2"))
        }
    }

    @Test func savingAgainKeepsThePlaceAndTheSecretWithoutReadingIt() async throws {
        let library = library()
        var first = sftp("First")
        try await library.save(first, secrets: [.password: .set(Secret("pw"))])
        try await library.save(sftp("Second"))
        first.name = "Renamed"
        try await library.save(first)
        #expect(try await library.list().connections.map(\.name) == ["Renamed", "Second"])
        #expect(store.values == ["pw"])
        #expect(store.reads == 0)
    }

    @Test func secretsTheOptionsNoLongerUseAreDeleted() async throws {
        let library = library()
        var connection = sftp("One")
        try await library.save(connection, secrets: [.password: .set(Secret("pw"))])
        connection.options = .sftp(SFTPOptions(authentication: .agent))
        try await library.save(connection, secrets: [.password: .set(Secret("ignored"))])
        #expect(store.values.isEmpty)
    }

    @Test func aNewTokenDropsTheOldRefreshToken() async throws {
        let library = library()
        var connection = sftp("One")
        connection.options = .webdav(WebDAVOptions(authentication: .token))
        try await library.save(connection, secrets: [.accessToken: .set(Secret("t1"))])
        try await library.keep(Secret("r1"), as: .refreshToken, for: connection.id)
        connection.name = "Renamed"
        try await library.save(connection)
        #expect(store.values == ["r1", "t1"])
        try await library.save(connection, secrets: [.accessToken: .set(Secret("t2"))])
        #expect(store.values == ["t2"])
    }

    @Test func aSecretIsNotKeptForAConnectionThatIsGone() async throws {
        #expect(await reason { try await library().keep(Secret("pw"), as: .password, for: ConnectionID()) } == .notFound)
        #expect(store.values.isEmpty)
    }

    @Test func aSecretCanBeRemoved() async throws {
        let library = library()
        let connection = sftp("One")
        try await library.save(connection, secrets: [.password: .set(Secret("pw"))])
        try await library.save(connection, secrets: [.password: .remove])
        #expect(store.values.isEmpty)
        #expect(try await library.secret(.password, of: connection.id) == nil)
    }

    @Test func deletingAConnectionDeletesItsSecretsOnly() async throws {
        let library = library()
        let one = sftp("One"), two = sftp("Two")
        try await library.save(one, secrets: [.password: .set(Secret("a"))])
        try await library.save(two, secrets: [.password: .set(Secret("b"))])
        try await library.delete(one.id)
        #expect(try await library.list().connections == [two])
        #expect(store.values == ["b"])
        #expect(await reason { try await library.delete(one.id) } == .notFound)
    }

    @Test func aRefusedSecretDeletionKeepsTheConnection() async throws {
        let library = library()
        let one = sftp("One")
        try await library.save(one, secrets: [.password: .set(Secret("a"))])
        store.fail(.delete, CredentialStoreError.locked)
        #expect(await reason { try await library.delete(one.id) } == .keychainLocked)
        #expect(try await library.list().connections == [one])
        store.fail(.delete, nil)
        try await library.delete(one.id)
        #expect(store.values.isEmpty)
    }

    @Test func aDuplicateHasItsOwnSecret() async throws {
        let library = library()
        let one = sftp("One")
        try await library.save(one, secrets: [.password: .set(Secret("a"))])
        try await library.save(sftp("Last"))
        let copy = try await library.duplicate(one.id, named: "One copy")
        #expect(try await library.list().connections.map(\.name) == ["One", "One copy", "Last"])
        #expect(copy.id != one.id)
        try await library.delete(one.id)
        #expect(try await library.secret(.password, of: copy.id)?.reveal() == Data("a".utf8))
    }

    @Test func aDeniedReadDuplicatesNothingUnlessAskedWithoutSecrets() async throws {
        let library = library()
        let one = sftp("One")
        try await library.save(one, secrets: [.password: .set(Secret("a"))])
        store.fail(.read, CredentialStoreError.denied)
        #expect(await reason { try await library.duplicate(one.id, named: "Copy") } == .keychainDenied)
        #expect(try await library.list().connections == [one])
        let copy = try await library.duplicate(one.id, named: "Copy", includingSecrets: false)
        #expect(try await library.savedSecrets(of: copy.id).isEmpty)
    }

    @Test func aRefusedSecretWriteSaysTheConnectionWasSaved() async throws {
        let library = library()
        let one = sftp("One")
        store.fail(.write, CredentialStoreError.denied)
        do {
            try await library.save(one, secrets: [.password: .set(Secret("hunter2"))])
            Issue.record("must fail")
        } catch let error as ConnectionError {
            #expect(error.reason == .keychainDenied)
            #expect(error.connectionWasSaved)
            #expect(!"\(error) \(error.localizedDescription)".contains("hunter2"))
        }
        #expect(try await library.list().connections == [one])
        store.fail(.write, nil)
        try await library.save(one, secrets: [.password: .set(Secret("hunter2"))])      // Trying again adds no second one
        #expect(try await library.list().connections.count == 1)
    }

    @Test func anUnexpectedStoreErrorIsNotQuoted() async throws {
        struct Chatty: LocalizedError { var errorDescription: String? { "hunter2" } }
        let library = library()
        store.fail(.read, Chatty())
        do {
            _ = try await library.secret(.password, of: ConnectionID())
            Issue.record("must fail")
        } catch {
            #expect(!"\(error) \(error.localizedDescription)".contains("hunter2"))
        }
    }

    @Test func anInvalidConnectionIsRefusedWithoutQuotingIt() async throws {
        let library = library()
        var bad = sftp("One")
        bad.user = "me:hunter2"
        do {
            try await library.save(bad)
            Issue.record("must fail")
        } catch let error as ConnectionError {
            #expect(error.reason == .invalid([.userInvalid]))
            #expect(!"\(error) \(error.localizedDescription)".contains("hunter2"))
        }
        #expect(await reason { try await library.add([sftp("Good"), bad]) } == .invalid([.userInvalid]))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func orderAndFolders() async throws {
        let library = library()
        let folder = ConnectionFolder(name: "Work"), other = ConnectionFolder(name: "Home")
        try await library.save(folder)
        try await library.save(other)
        let a = sftp("a"), b = sftp("b", folder: folder.id), c = sftp("c")
        try await library.add([a, b, c])
        #expect(try await library.moveConnection(c.id, by: -1))        // Over b, which is elsewhere
        #expect(try await library.list().connections(in: nil).map(\.name) == ["c", "a"])
        #expect(try await library.moveConnection(c.id, by: -1) == false)
        #expect(try await library.moveFolder(other.id, by: -1))
        #expect(try await library.moveFolder(other.id, by: -1) == false)
        #expect(try await library.list().folders.map(\.name) == ["Home", "Work"])
        try await library.deleteFolder(folder.id)
        #expect(try await library.list().connections(in: nil).count == 3)
        #expect(await reason { try await library.save(ConnectionFolder(name: " ")) } == .invalid([.nameMissing]))
    }

    // MARK: The file

    @Test(arguments: ["nope", "{}", #"{"format":"other","version":1,"contents":{"folders":[],"connections":[]}}"#,
                      #"{"format":"nspace-connections","version":1,"contents":{"folders":[],"connections":[{"kind":"gopher"}]}}"#])
    func aDamagedFileIsKeptAsideAndReported(_ text: String) async throws {
        try FaultFixture.write(Data(text.utf8), to: file)
        let library = library()
        #expect(try await library.list() == ConnectionList())
        #expect(await library.takeProblem()?.reason == .damagedFile)
        #expect(await library.takeProblem() == nil)
        try await library.save(sftp("New"))
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("corrupt-") }
        #expect(kept.count == 1)
        #expect(try Data(contentsOf: dir.appendingPathComponent(try #require(kept.first))) == Data(text.utf8))
    }

    @Test func aDamagedFileThatCannotMoveIsNeverReplaced() async throws {
        try FaultFixture.write(Data("nope".utf8), to: file)
        let library = library()
        try await FaultFixture.withReadOnly(dir) {
            #expect(await reason { _ = try await library.list() } == .unreadableFile)
            #expect(await reason { try await library.save(sftp("New")) } == .unreadableFile)
        }
        #expect(try Data(contentsOf: file) == Data("nope".utf8))
    }

    @Test func aFileFromANewerVersionIsLeftAlone() async throws {
        let text = Data(#"{"format":"nspace-connections","version":2,"contents":[]}"#.utf8)
        try FaultFixture.write(text, to: file)
        let library = library()
        #expect(await reason { _ = try await library.list() } == .newerFile)
        #expect(await reason { try await library.save(sftp("New")) } == .newerFile)
        #expect(try Data(contentsOf: file) == text)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
    }

    @Test func anUnreadableFileIsNotOverwrittenAndIsReadLater() async throws {
        let one = sftp("One")
        try await library().save(one)
        let library = library()
        try await FaultFixture.withUnreadable(file) {
            #expect(await reason { try await library.save(sftp("New")) } == .unreadableFile)
        }
        #expect(try await library.list().connections == [one])
    }

    @Test func aFailedSaveChangesNothing() async throws {
        let library = library()
        let one = sftp("One")
        try await library.save(one)
        try await FaultFixture.withReadOnly(dir) {
            #expect(await reason { try await library.save(sftp("Two"), secrets: [.password: .set(Secret("pw"))]) } == .saveFailed)
        }
        #expect(try await library.list().connections == [one])
        #expect(store.values.isEmpty)       // No secret without its connection
    }

    @Test func aFullDiskIsReportedAndKeepsTheOldFile() async throws {
        let volume = try ScratchVolume()
        let library = ConnectionLibrary(directory: volume.url, credentials: store)
        try await library.save(sftp("One"))
        try volume.fill()
        let many = (0..<4000).map { sftp("Connection number \($0) with a long enough name") }
        #expect(await reason { try await library.add(many) } == .saveFailed)
        #expect(try await ConnectionLibrary(directory: volume.url, credentials: store).list().connections.count == 1)
    }

    // MARK: Keychain

    @Test func keychainStatusesAreToldApart() {
        #expect(CredentialStoreError(status: errSecUserCanceled) == .denied)
        #expect(CredentialStoreError(status: errSecAuthFailed) == .denied)
        #expect(CredentialStoreError(status: errSecInteractionNotAllowed) == .locked)
        guard case .failed = CredentialStoreError(status: errSecIO) else { Issue.record("must be a failure"); return }
    }

    /// Off by default: it touches the login Keychain, and could raise a system prompt.
    /// To run it: NSPACE_TEST_KEYCHAIN=1 ./scripts/test.sh --filter theRealKeychainHoldsAConnection
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NSPACE_TEST_KEYCHAIN"] != nil))
    func theRealKeychainHoldsAConnection() async throws {
        let keychain = KeychainCredentialStore(service: "com.nspace.test-\(UUID().uuidString)")
        let library = ConnectionLibrary(directory: dir, credentials: keychain)
        let one = sftp("One")
        try await library.save(one, secrets: [.password: .set(Secret("test value"))])
        let copy = try await library.duplicate(one.id, named: "Copy")
        #expect(try await library.savedSecrets(of: copy.id) == [.password])
        try await library.delete(one.id)
        #expect(try await library.secret(.password, of: copy.id)?.reveal() == Data("test value".utf8))
        try await library.delete(copy.id)
        #expect(try await library.savedSecrets(of: copy.id).isEmpty)
    }
}
