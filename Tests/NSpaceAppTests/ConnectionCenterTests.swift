import AppKit
import Connections
import NSpaceContracts
import NSpaceKernel
import NSpaceTestSupport
import Testing
@testable import NSpaceApp

/// Signs in the way a protocol does: trust first, then the password, asked again when it is wrong. Files come from memory.
private actor SignInFileSystem: FileSystemProvider {
    let files: InMemoryFileSystem
    private let profile: ConnectionProfile
    private let credentials: any CredentialSource
    private let trust: any ServerTrust
    private let identity: ServerIdentity?
    private let password: String?
    private var isIn = false
    private(set) var disconnections = 0

    /// Asks whether its password may go unencrypted, as a provider over plain http does
    private let asksForClearText: Bool

    init(_ files: InMemoryFileSystem, _ profile: ConnectionProfile, _ credentials: any CredentialSource, _ trust: any ServerTrust,
         identity: ServerIdentity?, password: String?) {
        (self.files, self.profile, self.credentials, self.trust, self.identity, self.password)
            = (files, profile, credentials, trust, identity, password)
        asksForClearText = profile.kind == "ftp" || profile.options["tls"] == "false"
    }

    private func signIn() async throws {
        guard !isIn else { return }
        if let identity, await !trust.isTrusted(identity, for: profile.id) { throw FileSystemError(.untrustedServer) }
        if asksForClearText, await !trust.allowsClearText(host: profile.host, port: profile.port ?? 21, for: profile.id) {
            throw FileSystemError(.untrustedServer, detail: "not encrypted")
        }
        guard let password else { return isIn = true }
        var rejected = false
        while true {
            guard let answer = try await credentials.secret(.password, for: profile.id, rejected: rejected) else {
                throw FileSystemError(.authenticationRequired)
            }
            if answer.reveal() == Data(password.utf8) { return isIn = true }
            rejected = true
        }
    }

    func disconnect() async { isIn = false; disconnections += 1 }
    func capabilities(at location: FileLocation) async throws -> ProviderCapabilities { try await signIn(); return try await files.capabilities(at: location) }
    func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage { try await signIn(); return try await files.list(folder, after: cursor) }
    func locate(_ path: String, from root: FileLocation) async throws -> FileLocation { try await signIn(); return try await files.locate(path, from: root) }
    func stat(_ location: FileLocation) async throws -> FileEntry { try await signIn(); return try await files.stat(location) }
    func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        try await files.read(file, range: range, expecting: version)
    }
    func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter { try await files.write(file, options: options) }
    func createFolder(_ folder: FileLocation) async throws -> FileEntry { try await files.createFolder(folder) }
    func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        try await files.delete(item, recursively: recursively, expecting: version)
    }
}

/// Answers as told, and remembers what was asked
@MainActor private final class Person {
    var asked: [ConnectionQuestion] = []
    var answer: (ConnectionQuestion) -> ConnectionAnswer = { _ in .no }
    func reply(_ question: ConnectionQuestion) -> ConnectionAnswer { asked.append(question); return answer(question) }
}

private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}

@MainActor private final class Bench {
    let dir: URL
    let secrets = MemoryCredentialStore()
    let library: ConnectionLibrary
    let trust: TrustStore
    let person = Person()
    let center: ConnectionCenter
    let made = Box<[SignInFileSystem]>([])
    let files: Box<[ConnectionID: InMemoryFileSystem]> = Box([:])
    let identity = Box<ServerIdentity?>(nil)
    let password = Box<String?>(nil)
    var time = ContinuousClock.now

    static func key(_ byte: UInt8) -> ServerIdentity {
        ServerIdentity(kind: .sshHostKey, host: "example.test", port: 22, label: "ssh-ed25519", sha256: Data(repeating: byte, count: 32))
    }

    init() throws {
        dir = try FaultFixture.tempDir("nspace-connection-center")
        library = ConnectionLibrary(directory: dir, credentials: secrets)
        trust = TrustStore(directory: dir)
        let make: RemoteProviders.Make = { [made, files, identity, password] profile, credentials, trust in
            let system = files.value[profile.id] ?? InMemoryFileSystem(connection: profile.id)
            files.value[profile.id] = system
            let provider = SignInFileSystem(system, profile, credentials, trust, identity: identity.value, password: password.value)
            made.value.append(provider)
            return provider
        }
        let person = person
        let clock = Box(ContinuousClock.now)
        self.clock = clock
        center = ConnectionCenter(library: library, trust: trust, providers: RemoteProviders([(.sftp, make), (.ftp, make), (.webdav, make)]),
                                  desk: QuestionDesk(present: { person.reply($0) }, now: { clock.value }))
    }
    private let clock: Box<ContinuousClock.Instant>
    /// Past the moment in which a no counts for the next question too
    func later() { clock.value = clock.value.advanced(by: .seconds(5)) }

    /// Saved, and with a file "docs/a.txt" on its server
    func add(_ name: String = "Work", _ options: ConnectionOptions = .sftp(SFTPOptions()), user: String = "me", path: String = "",
             password: String? = nil) async throws -> SavedConnection {
        let saved = SavedConnection(name: name, host: "example.test", user: user, initialPath: path, options: options)
        let system = InMemoryFileSystem(connection: saved.id)
        _ = try await system.seed("docs/a.txt", "hello")
        files.value[saved.id] = system
        try await library.save(saved, secrets: password.map { [.password: .set(Secret($0))] } ?? [:])
        #expect(await center.refresh() == nil)
        return saved
    }

    func root(_ saved: SavedConnection) -> FileLocation { .remote(RemoteLocation(connection: saved.id)) }
    func place(_ saved: SavedConnection, _ path: String) -> FileLocation { .remote(RemoteLocation(connection: saved.id).following(path)!) }
    func close() { FaultFixture.remove(dir) }
}

@MainActor private func code(_ body: @MainActor () async throws -> Void) async -> FileSystemError.Code? {
    do { try await body(); return nil } catch { return (error as? FileSystemError)?.code }
}

@MainActor @Suite struct ConnectionCenterTests {
    private func with(_ body: @MainActor (Bench) async throws -> Void) async throws {
        let bench = try Bench()
        defer { bench.close() }
        try await body(bench)
    }

    // MARK: Opening

    @Test func oneProviderPerConnectionHoweverManyAsk() async throws {
        try await with { b in
            let saved = try await b.add()
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<8 { group.addTask { _ = try? await b.center.provider(for: b.root(saved)) } }
            }
            #expect(b.made.value.count == 1)
            #expect(b.person.asked.isEmpty)
            #expect(try await b.center.openFolder(saved.id) == b.root(saved))
            #expect(b.center.isInUse(saved.id) && !b.center.isOpening(saved.id))
        }
    }

    @Test func itStartsAtTheInitialPathAndRefusesAFileThere() async throws {
        try await with { b in
            let folder = try await b.add("a", path: "/docs")
            #expect(try await b.center.openFolder(folder.id) == b.place(folder, "/docs"))
            let file = try await b.add("b", path: "/docs/a.txt")
            #expect(await code { _ = try await b.center.openFolder(file.id) } == .wrongKind)
            let missing = try await b.add("c", path: "/nope")
            #expect(await code { _ = try await b.center.openFolder(missing.id) } == .notFound)
        }
    }

    /// The provider begins there already
    @Test func overWebDAVTheInitialPathIsNotAddedTwice() async throws {
        try await with { b in
            let saved = try await b.add("w", .webdav(WebDAVOptions()), path: "/remote.php/dav")
            #expect(try await b.center.openFolder(saved.id) == b.root(saved))
            #expect(try await b.center.open(saved.id, at: "/docs").location == b.place(saved, "/docs"))
        }
    }

    @Test func aKindWithoutAProviderAndAMissingConnectionSayWhy() async throws {
        try await with { b in
            let share = try await b.add("s", .smb(SMBOptions(share: "x")))
            do { _ = try await b.center.open(share.id); Issue.record("must fail") } catch {
                #expect(RemoteErrorText.message(for: error) == L10n.f("connections.connect.unavailable", ConnectionText.kind(.smb)))
            }
            do { _ = try await b.center.open(ConnectionID()); Issue.record("must fail") } catch {
                #expect(RemoteErrorText.message(for: error) == L10n.t("remote.noConnection"))
            }
        }
    }

    @Test func anEditDropsWhatWasOpenedAndARenameDoesNot() async throws {
        try await with { b in
            var saved = try await b.add()
            _ = try await b.center.open(saved.id)
            saved.name = "Renamed"
            try await b.library.save(saved)
            await b.center.refresh()
            #expect(b.center.isInUse(saved.id))
            #expect(ConnectionDirectory.title(of: b.root(saved)) == "Renamed")
            saved.port = 2222
            try await b.library.save(saved)
            await b.center.refresh()
            #expect(!b.center.isInUse(saved.id))
            #expect(await b.made.value[0].disconnections == 1)
            _ = try await b.center.open(saved.id)
            #expect(b.made.value.count == 2)
            try await b.library.delete(saved.id)
            await b.center.refresh()
            #expect(!b.center.isInUse(saved.id))
            #expect(ConnectionDirectory.title(of: b.root(saved)) == "—")
        }
    }

    @Test func disconnectingStopsWhatIsOpening() async throws {
        try await with { b in
            let saved = try await b.add()
            let files = try #require(b.files.value[saved.id])
            await files.hold(.stat)
            let opening = Task { try await b.center.open(saved.id) }
            await eventually("opening") { b.center.isOpening(saved.id) && !b.made.value.isEmpty }
            await b.center.disconnect(saved.id)
            await #expect(throws: (any Error).self) { try await opening.value }
            #expect(!b.center.isInUse(saved.id))
            await files.release(.stat)
        }
    }

    // MARK: Trust

    @Test func aNewKeyIsAcceptedOnceAndAskedBeforeThePassword() async throws {
        try await with { b in
            b.identity.value = Bench.key(1)
            b.password.value = "hunter2"
            let saved = try await b.add()
            b.person.answer = { if case .secret = $0 { .secret(Secret("hunter2"), isKept: false) } else { .yes } }
            _ = try await b.center.open(saved.id)
            #expect(b.person.asked == [.newIdentity(Bench.key(1), saved), .secret(.password, saved, rejected: false, isSaved: false, prompt: nil)])
            #expect(b.secrets.accounts.isEmpty, "not kept unless asked")
            await b.center.disconnect(saved.id)
            b.person.asked = []
            _ = try await b.center.open(saved.id)
            #expect(!b.person.asked.contains { if case .newIdentity = $0 { true } else { false } })
        }
    }

    @Test func aRefusedKeyNeverReachesThePassword() async throws {
        try await with { b in
            b.identity.value = Bench.key(1)
            b.password.value = "hunter2"
            let saved = try await b.add(password: "hunter2")
            #expect(await code { _ = try await b.center.open(saved.id) } == .untrustedServer)
            #expect(b.person.asked == [.newIdentity(Bench.key(1), saved)])
            #expect(try await b.trust.all().isEmpty)
        }
    }

    @Test func aChangedKeyIsNeverAcceptedFromTheDialog() async throws {
        try await with { b in
            let saved = try await b.add()
            try await b.trust.trust(Bench.key(1), for: saved.id)
            b.identity.value = Bench.key(2)
            var edited: [ConnectionID] = []
            b.center.onEdit = { edited.append($0) }
            b.person.answer = { _ in .yes }       // To everything, which only opens the settings
            #expect(await code { _ = try await b.center.open(saved.id) } == .untrustedServer)
            await eventually("settings opened") { edited == [saved.id] }
            #expect(b.person.asked == [.changedIdentity(Bench.key(2), trusted: [Bench.key(1)], saved)])
            #expect(try await b.trust.all().map(\.identity) == [Bench.key(1)])
            // The way on: remove the old key, then meet the server as a new one
            for server in try await b.trust.servers(of: saved) { try await b.trust.forget(server) }
            await b.center.disconnect(saved.id)
            _ = try await b.center.open(saved.id)
            #expect(try await b.trust.all().map(\.identity) == [Bench.key(2)])
        }
    }

    /// Being on the local network, or a yes to everything, makes no difference once a certificate was accepted
    @Test(arguments: ["192.168.1.5", "example.com"]) func aChangedCertificateIsNeverAcceptedFromTheDialog(host: String) async throws {
        try await with { b in
            func certificate(_ byte: UInt8) -> ServerIdentity { ServerIdentity(kind: .tlsCertificate, host: host, port: 443, label: "CN=x", sha256: Data([byte])) }
            let saved = SavedConnection(name: "w", host: host, options: .webdav(WebDAVOptions()))
            try await b.library.save(saved)
            await b.center.refresh()
            b.person.answer = { _ in .yes }
            b.identity.value = certificate(1)
            _ = try await b.center.open(saved.id)
            await b.center.disconnect(saved.id)
            _ = try await b.center.open(saved.id)
            #expect(b.person.asked == [.newIdentity(certificate(1), saved)], "confirmed once")
            b.identity.value = certificate(2)
            await b.center.disconnect(saved.id)
            #expect(await code { _ = try await b.center.open(saved.id) } == .untrustedServer)
            await eventually("explained") { b.person.asked.last == .changedIdentity(certificate(2), trusted: [certificate(1)], saved) }
            #expect(try await b.trust.all().map(\.identity) == [certificate(1)])
        }
    }

    @Test func aDeletedConnectionTakesItsExceptionsAlong() async throws {
        try await with { b in
            let saved = try await b.add("w", .webdav(WebDAVOptions()))
            try await b.trust.trust(ServerIdentity(kind: .tlsCertificate, host: "example.test", port: 443, label: "CN=x", sha256: Data([1])), for: saved.id)
            try await b.library.delete(saved.id)
            await b.center.refresh()
            #expect(try await b.trust.all().isEmpty)
        }
    }

    // MARK: Passwords

    @Test func aWrongPasswordIsAskedAgainAndKeptOnRequest() async throws {
        try await with { b in
            b.password.value = "right"
            let saved = try await b.add(password: "old")
            var answers = ["wrong", "right"]
            b.person.answer = { _ in .secret(Secret(answers.removeFirst()), isKept: true) }
            _ = try await b.center.open(saved.id)
            #expect(b.person.asked.count == 2)
            #expect(b.person.asked.first == .secret(.password, saved, rejected: true, isSaved: true, prompt: nil))
            await b.center.disconnect(saved.id)
            _ = try await b.center.open(saved.id)
            #expect(b.person.asked.count == 2, "the new one was saved")
        }
    }

    @Test func whatIsTypedIsForgottenOnDisconnect() async throws {
        try await with { b in
            b.password.value = "right"
            let saved = try await b.add()
            b.person.answer = { _ in .secret(Secret("right"), isKept: false) }
            _ = try await b.center.open(saved.id)
            await b.made.value[0].disconnect()       // The line breaks, and the provider signs in again by itself
            _ = try await b.center.open(saved.id)
            #expect(b.person.asked.count == 1)
            await b.center.disconnect(saved.id)
            _ = try await b.center.open(saved.id)
            #expect(b.person.asked.count == 2)
        }
    }

    @Test func noAnswerMeansNoConnection() async throws {
        try await with { b in
            b.password.value = "right"
            let saved = try await b.add()
            #expect(await code { _ = try await b.center.open(saved.id) } == .authenticationRequired)
        }
    }

    // MARK: Without encryption

    @Test func clearTextIsAskedOncePerConnectionAndKept() async throws {
        try await with { b in
            b.password.value = "hunter2"
            var saved = try await b.add("f", .ftp(FTPOptions()), password: "hunter2")
            let other = try await b.add("g", .ftp(FTPOptions()), password: "hunter2")
            #expect(await code { _ = try await b.center.open(saved.id) } == .untrustedServer)
            #expect(try await b.trust.clearTextConsent(of: saved) == nil)
            b.later()
            b.person.answer = { _ in .yes }
            _ = try await b.center.open(saved.id)
            await b.center.disconnect(saved.id)
            _ = try await b.center.open(saved.id)
            #expect(b.person.asked == [.clearText(saved), .clearText(saved)])
            #expect(try await TrustStore(directory: b.dir).clearTextConsent(of: saved)?.host == "example.test", "kept after a relaunch")
            #expect(try await b.trust.clearTextConsent(of: other) == nil, "one connection only, even to the same server")

            // A new name changes nothing. Another port is another server, and going back is a new question.
            saved.name = "renamed"
            try await b.library.save(saved)
            await b.center.refresh()
            #expect(try await b.trust.clearTextConsent(of: saved) != nil)
            let before = saved
            saved.port = 2121
            try await b.library.save(saved)
            await b.center.refresh()
            saved = before
            try await b.library.save(saved)
            await b.center.refresh()
            #expect(try await b.trust.clearTextConsent(of: saved) == nil)
            b.person.asked = []
            _ = try await b.center.open(saved.id)
            #expect(b.person.asked == [.clearText(saved)])

            try await b.center.forgetClearText(of: saved.id)
            #expect(!b.center.isInUse(saved.id), "it ends at once")
            #expect(try await b.trust.clearTextConsent(of: saved) == nil)
        }
    }

    @Test func anEditedSchemeOrHostDropsWhatWasAccepted() async throws {
        try await with { b in
            func save(_ saved: SavedConnection) async throws { try await b.library.save(saved); await b.center.refresh() }
            var saved = try await b.add("w", .webdav(WebDAVOptions(usesTLS: false)))
            try await b.trust.allowClearText(to: saved.endpoint, for: saved.id)
            saved.options = .webdav(WebDAVOptions(usesTLS: true))
            saved.port = 80
            try await save(saved)
            #expect(try await b.trust.allowsClearText(to: saved.endpoint, for: saved.id) == false, "https on the same port")
            let certificate = ServerIdentity(kind: .tlsCertificate, host: "example.test", port: 80, label: "x", sha256: Data([1]))
            try await b.trust.trust(certificate, for: saved.id)
            try await save(saved)
            #expect(try await b.trust.all().count == 1)
            saved.host = "other.test"
            try await save(saved)
            #expect(try await b.trust.all().isEmpty)
        }
    }

    /// A provider that is wrong, or was sent elsewhere, gets no consent for a server the user did not type
    @Test func clearTextIsOnlyAskedForTheServerOfTheConnection() async throws {
        try await with { b in
            b.person.answer = { _ in .yes }
            let trust = Box<(any ServerTrust)?>(nil)
            let center = ConnectionCenter(library: b.library, trust: b.trust, providers: RemoteProviders([(.webdav, { profile, _, given in
                trust.value = given
                return InMemoryFileSystem(connection: profile.id)
            })]), desk: QuestionDesk(present: { b.person.reply($0) }))
            let plain = try await b.add("p", .webdav(WebDAVOptions(usesTLS: false))), secure = try await b.add("s", .webdav(WebDAVOptions()))
            _ = try await center.provider(for: b.root(plain))
            let given = try #require(trust.value)
            #expect(await !given.allowsClearText(host: "evil.test", port: 80, for: plain.id))
            #expect(await !given.allowsClearText(host: "example.test", port: 8080, for: plain.id))
            #expect(await !given.allowsClearText(host: "example.test", port: 443, for: secure.id))
            #expect(await !given.allowsClearText(host: "example.test", port: 80, for: ConnectionID()))
            #expect(b.person.asked.isEmpty)
            #expect(await given.allowsClearText(host: "example.test", port: 80, for: plain.id))
            #expect(b.person.asked == [.clearText(plain)])
        }
    }

    // MARK: Typed addresses

    private func open(_ text: String, _ b: Bench, shown: ConnectionID? = nil) async -> (PathEditorField.RemoteResolution, cleaned: String?) {
        var cleaned: String?
        let result = await b.center.open(address: text, shown: shown) { cleaned = $0 }
        return (result, cleaned)
    }

    @Test func whatIsAnAddress() {
        for text in ["sftp://h", " HTTPS://h/a", "s3://b", "gopher://x"] { #expect(ConnectionCenter.isServerAddress(text), "\(text)") }
        for text in ["file:///a", "FILE:///a", "/a://b", "~/a", "docs", "://x", "", "a b://c"] { #expect(!ConnectionCenter.isServerAddress(text), "\(text)") }
    }

    @Test func anAddressOpensTheConnectionItMeans() async throws {
        try await with { b in
            let saved = try await b.add(path: "/docs")
            #expect(await open("sftp://example.test/docs", b).0 == .folder(b.place(saved, "/docs")))
            #expect(await open("sftp://me@example.test/docs/a.txt", b).0 == .item(b.place(saved, "/docs/a.txt")))
            #expect(await open("sftp://example.test", b).0 == .folder(b.place(saved, "/docs")), "where it starts")
            #expect(await open("sftp://example.test/", b).0 == .folder(b.root(saved)), "the root")
            #expect(await open("sftp://example.test/nope", b).0 == .failed(L10n.t("remote.error.notFound")))
            #expect(await open("smb://example.test/x", b).0 == .failed(L10n.f("connections.connect.unavailable", ConnectionText.kind(.smb))))
            #expect(await open("gopher://me:hunter2@x", b).0 == .failed(L10n.t("addressbar.error.address")))
        }
    }

    @Test func severalMatchesNeedAUserUnlessOneIsShown() async throws {
        try await with { b in
            let me = try await b.add("a"), you = try await b.add("b", user: "you")
            #expect(await open("sftp://example.test/docs", b).0 == .failed(L10n.t("addressbar.error.severalConnections")))
            #expect(await open("sftp://you@example.test/docs", b).0 == .folder(b.place(you, "/docs")))
            #expect(await open("sftp://example.test/docs", b, shown: me.id).0 == .folder(b.place(me, "/docs")))
        }
    }

    @Test func anUnknownServerIsOfferedAsANewConnection() async throws {
        try await with { b in
            var offered: [(SavedConnection, Secret?)] = []
            b.center.onNew = { offered.append(($0, $1)) }
            #expect(await open("sftp://me@new.test:2222/srv", b).0 == .empty)
            let new = try #require(offered.first)
            #expect(new.0.host == "new.test" && new.0.port == 2222 && new.0.user == "me" && new.0.initialPath == "/srv")
            #expect(new.1 == nil)
            #expect(b.made.value.isEmpty)
        }
    }

    @Test func aPasswordInAnAddressIsMovedOrRefused() async throws {
        try await with { b in
            b.password.value = "hunter2"
            let saved = try await b.add()
            let text = "sftp://me:hunter2@example.test/docs"
            let refused = await open(text, b)
            #expect(refused.0 == .failed(L10n.t("addressbar.error.password")))
            #expect(refused.cleaned == "sftp://me@example.test/docs")
            #expect(b.person.asked == [.movePassword(saved)])
            #expect(b.secrets.accounts.isEmpty && b.made.value.isEmpty)
            b.later()
            b.person.answer = { _ in .yes }
            #expect(await open(text, b).0 == .folder(b.place(saved, "/docs")))
            #expect(b.secrets.accounts.count == 1)
            #expect(b.person.asked.count == 2, "the server got the saved one")
            for question in b.person.asked { #expect(!"\(question)".contains("hunter2")) }

            let agent = try await b.add("agent", .sftp(SFTPOptions(authentication: .agent)), user: "robot")
            #expect(await open("sftp://robot:hunter2@example.test/", b).0 == .failed(L10n.t("addressbar.error.passwordUnused")))
            #expect(!b.center.isInUse(agent.id))
        }
    }

    // MARK: Error texts

    @Test func errorsAreTranslatedByTheirCodeAndQuotedSafely() {
        let error = FileSystemError(.offline, detail: "no\u{202E} route")
        #expect(RemoteErrorText.message(for: error) == L10n.t("remote.error.offline") + "\n" + L10n.f("remote.error.detail", "no\u{FFFD} route"))
        #expect(RemoteErrorText.message(for: error, quoting: false) == L10n.t("remote.error.offline"))
        #expect(RemoteErrorText.message(for: FileSystemError(.interrupted, effect: .unknown)).contains(L10n.t("remote.error.effectUnknown")))
    }
}

@MainActor @Suite struct QuestionDeskTests {
    private let one = SavedConnection(name: "one", host: "h", options: .ftp(FTPOptions()))
    private let two = SavedConnection(name: "two", host: "h", options: .ftp(FTPOptions()))

    private static func isYes(_ answer: ConnectionAnswer) -> Bool { if case .yes = answer { true } else { false } }

    @Test func oneQuestionAtATimeAndTheSameOneOnce() async {
        var shown: [ConnectionQuestion] = []
        var waiting: [CheckedContinuation<ConnectionAnswer, Never>] = []
        let desk = QuestionDesk { question in
            shown.append(question)
            return await withCheckedContinuation { waiting.append($0) }
        }
        let first = Task { await desk.ask(.clearText(one)) }, again = Task { await desk.ask(.clearText(one)) }
        await eventually("asked") { waiting.count == 1 }
        let second = Task { await desk.ask(.clearText(two)) }
        waiting[0].resume(returning: .yes)
        #expect(Self.isYes(await first.value))
        #expect(Self.isYes(await again.value))
        await eventually("next") { waiting.count == 2 }
        waiting[1].resume(returning: .no)
        #expect(!Self.isYes(await second.value))
        #expect(shown == [.clearText(one), .clearText(two)])
    }

    @Test func theDialogGoesAwayWithTheLastWhoWaits() async {
        var dialog: ConnectionDialog?
        let desk = QuestionDesk { question in
            let made = ConnectionDialog(ConnectionDialog.content(of: question))
            dialog = made
            let answer = await made.run(in: nil, isShown: false)
            dialog = nil
            return answer
        }
        let first = Task { await desk.ask(.clearText(one)) }, second = Task { await desk.ask(.clearText(one)) }
        await eventually("shown") { dialog != nil }
        first.cancel()
        #expect(!Self.isYes(await first.value))
        #expect(dialog != nil)
        second.cancel()
        #expect(!Self.isYes(await second.value))
        await eventually("gone") { dialog == nil }
    }

    @Test func aNoCountsForThoseRightBehind() async {
        var now = ContinuousClock.now, count = 0
        let desk = QuestionDesk(present: { _ in count += 1; return .no }, now: { now })
        _ = await desk.ask(.clearText(one))
        _ = await desk.ask(.clearText(one))
        #expect(count == 1)
        now = now.advanced(by: .seconds(3))
        _ = await desk.ask(.clearText(one))
        #expect(count == 2)
    }
}

@MainActor @Suite struct ConnectionDialogTests {
    private let saved = SavedConnection(name: "Work", host: "example.test", user: "me", options: .sftp(SFTPOptions()))
    private var key: ServerIdentity { ServerIdentity(kind: .sshHostKey, host: "example.test", port: 22, label: "ssh-ed25519", sha256: Data(repeating: 1, count: 32)) }
    private var other: ServerIdentity { ServerIdentity(kind: .sshHostKey, host: "example.test", port: 22, label: "ssh-ed25519", sha256: Data(repeating: 2, count: 32)) }

    @Test func everyQuestionCanBeHeard() {
        let identity = key
        let questions: [ConnectionQuestion] = [
            .secret(.password, saved, rejected: true, isSaved: true, prompt: nil), .newIdentity(identity, saved),
            .changedIdentity(identity, trusted: [other], saved), .trustFailed("reason", saved), .clearText(saved),
            .forceShare(name: "Share", app: "Preview", isSilent: false), .shareStays("reason", name: "Share"), .movePassword(saved),
        ]
        for question in questions {
            let problems = AccessibilityAudit.problems(in: AccessibilityAudit.window(of: dialog(question)))
            #expect(problems.isEmpty, "\(question): \(problems.joined(separator: "\n"))")
        }
    }

    private func dialog(_ question: ConnectionQuestion) -> ConnectionDialog { ConnectionDialog(ConnectionDialog.content(of: question)) }
    private func texts(_ view: NSView?) -> [String] {
        guard let view else { return [] }
        return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
    }

    @Test func returnNeverLowersTheProtection() {
        for question: ConnectionQuestion in [.newIdentity(key, saved), .changedIdentity(other, trusted: [key], saved), .clearText(saved), .trustFailed("x", saved)] {
            let dialog = dialog(question)
            #expect(dialog.noButton.keyEquivalent == "\r")
            #expect(dialog.yesButton.keyEquivalent.isEmpty)
        }
        #expect(dialog(.movePassword(saved)).yesButton.keyEquivalent == "\r")
    }

    /// An unknown certificate needs one confirmation. Outside the local network it comes with a warning, and a name proves nothing.
    @Test func onlyAPrivateAddressSparesTheWarningAboutACertificate() {
        func warning(_ host: String, _ kind: ServerIdentity.Kind = .tlsCertificate) -> String? {
            ConnectionDialog.content(of: .newIdentity(ServerIdentity(kind: kind, host: host, port: 443, label: "x", sha256: Data([1])), saved)).warning
        }
        for host in ["192.168.1.5", "10.0.0.2", "127.0.0.1", "fd00::1", "fe80::1%en0"] { #expect(warning(host) == nil, "\(host)") }
        for host in ["example.com", "nas.local", "localhost", "8.8.8.8", "0.0.0.0", "172.32.0.1", "10.1"] {
            #expect(warning(host) == L10n.t("connections.ask.identity.elsewhere"), "\(host)")
        }
        #expect(warning("example.com", .sshHostKey) == nil)
        #expect(ConnectionDialog.content(of: .clearText(saved)).warning != nil)
        #expect(!ConnectionDialog.content(of: .clearText(saved)).returnMeansYes)
    }

    @Test func aChangedIdentityShowsBothFingerprintsAndOffersOnlyTheSettings() {
        let dialog = dialog(.changedIdentity(other, trusted: [key], saved))
        let shown = texts(dialog.testView)
        #expect(shown.contains(key.fingerprint) && shown.contains(other.fingerprint))
        #expect(shown.contains(L10n.t("connections.ask.changed.warning")))
        #expect(dialog.yesButton.title == L10n.t("connections.ask.changed.settings"))
        #expect(texts(self.dialog(.newIdentity(key, saved)).testView).contains(key.fingerprint))
    }

    @Test func aOneTimeCodeShowsTheServersWordsAndCannotBeSaved() async {
        let dialog = dialog(.secret(.oneTimeCode, saved, rejected: false, isSaved: false, prompt: ServerPrompt("Code from\nyour phone:")))
        #expect(texts(dialog.testView).contains("Code from your phone:"))
        #expect(dialog.keep.superview == nil)
        dialog.keep.state = .on
        let answer = Task { await dialog.run(in: nil, isShown: false) }
        await Task.yield()
        dialog.testType("123456")
        dialog.yesButton.performClick(nil)
        guard case .secret(_, isKept: false) = await answer.value else { Issue.record("must not be kept"); return }
    }

    @Test func aConflictWithKnownHostsSaysWhereAndOffersNothing() {
        let conflict = HostKeyConflict(identity: other, recordedHost: "[example.test]:22",
                                       records: [.init(type: "ED25519", file: "/Users/me/.ssh/known_hosts", line: 5)])
        let dialog = dialog(.hostKeyConflict(conflict, saved))
        let shown = texts(dialog.testView)
        #expect(shown.contains("ED25519, /Users/me/.ssh/known_hosts:5") && shown.contains("[example.test]:22") && shown.contains(other.fingerprint))
        #expect(dialog.content.yes == nil && dialog.yesButton.superview == nil)
    }

    @Test func aChangedKeyTypeIsShown() {
        let rsa = ServerIdentity(kind: .sshHostKey, host: "example.test", port: 22, label: "ssh-rsa", sha256: Data([1]))
        #expect(texts(dialog(.changedIdentity(key, trusted: [rsa], saved)).testView).contains("ssh-rsa\n" + rsa.fingerprint))
    }

    @Test func aServerCannotWriteDeceptiveTextIntoTheDialog() {
        let tricky = ServerIdentity(kind: .tlsCertificate, host: "h", port: 443, label: "CN=a\u{202E}b\nTrusted", sha256: Data([1]))
        #expect(texts(dialog(.newIdentity(tricky, saved)).testView).allSatisfy { !$0.contains("\u{202E}") && !$0.contains("b\nTrusted") })
    }

    @Test func aPasswordIsHandedOverAndLeavesNothingBehind() async {
        let dialog = dialog(.secret(.password, saved, rejected: false, isSaved: false, prompt: nil))
        #expect(!dialog.yesButton.isEnabled)
        #expect(dialog.keep.state == .off)
        let answer = Task { await dialog.run(in: nil, isShown: false) }
        await Task.yield()
        dialog.testType("hunter2")
        #expect(dialog.yesButton.isEnabled)
        dialog.yesButton.performClick(nil)
        guard case .secret(let secret, let isKept) = await answer.value else { Issue.record("must be a secret"); return }
        #expect(secret.reveal() == Data("hunter2".utf8) && !isKept)
        #expect(dialog.testSecretText.isEmpty)
    }

    @Test func escapeIsNoAndClearsWhatWasTyped() async {
        let dialog = dialog(.secret(.password, saved, rejected: true, isSaved: true, prompt: nil))
        #expect(dialog.keep.state == .on)
        #expect(texts(dialog.testView).contains(L10n.t("connections.ask.secret.savedRejected")))
        dialog.testType("hunter2")
        dialog.testPressEscape()
        #expect(dialog.testSecretText.isEmpty)
        guard case .no = await dialog.run(in: nil, isShown: false) else { Issue.record("must be no"); return }
    }

    @Test func everyFieldHasANameForVoiceOver() {
        func fields(_ view: NSView) -> [NSSecureTextField] { ((view as? NSSecureTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields) }
        for kind in CredentialKind.allCases {
            let found = dialog(.secret(kind, saved, rejected: false, isSaved: false, prompt: nil)).testView.map(fields) ?? []
            #expect(found.count == 1 && found[0].accessibilityLabel()?.isEmpty == false, "\(kind)")
        }
    }
}

/// The whole path in a window: sidebar, address field, title, copied address, bookmarks
@MainActor @Suite(.serialized) struct ConnectionWindowTests {
    private func with(_ body: @MainActor (Bench, MainWindowController) async throws -> Void) async throws {
        let bench = try Bench()
        let defaults = try ScratchDefaults()
        let wc = MainWindowController(kernel: OperationKernel(), initialLocation: FileLocation(onThisMac: bench.dir),
                                      fileSystems: AppFileSystems(connections: bench.center), connections: bench.center,
                                      supportDirectory: bench.dir, defaults: defaults.defaults)
        wc.window?.isReleasedWhenClosed = false
        defer {
            wc.grid.visiblePanes.forEach { $0.activeTab.model.stopWatching() }
            wc.teardown()
            wc.window?.close()
            defaults.remove()
            bench.close()
        }
        try await body(bench, wc)
    }

    private func location(_ wc: MainWindowController) -> FileLocation { wc.grid.activePane.activeTab.browser.location }
    private func names(_ wc: MainWindowController) -> [String] { wc.grid.activePane.activeTab.model.items.map(\.name) }
    private func leaves(_ wc: MainWindowController) -> [SidebarLeafNode] {
        wc.sidebar.model.groups.first { $0.kind == .connections }?.children ?? []
    }

    @Test func theSidebarOpensAConnectionAndTheTitleNamesIt() async throws {
        try await with { b, wc in
            let saved = try await b.add()
            _ = try await b.add("Share", .smb(SMBOptions(share: "x")))
            await eventually("in the sidebar") { leaves(wc).map(\.title) == ["Work", "Share"] }
            #expect(leaves(wc)[1].location == nil, "gray")
            #expect(leaves(wc)[1].toolTip == L10n.f("connections.connect.unavailable", ConnectionText.kind(.smb)))
            await wc.open(saved.id)
            #expect(location(wc) == b.root(saved))
            await eventually("listed") { names(wc) == ["docs"] }
            #expect(wc.window?.title == "Work")
            let root = try #require(wc.grid.activePane.uiTestBreadcrumb.testRoot)
            #expect(root.title == "Work" && root.hasIcon && root.label == "Work")
        }
    }

    @Test func aClearTextConnectionIsMarkedInThePane() async throws {
        try await with { b, wc in
            b.person.answer = { _ in .yes }
            let saved = try await b.add("Old", .ftp(FTPOptions()))
            await wc.open(saved.id)
            let root = try #require(wc.grid.activePane.uiTestBreadcrumb.testRoot)
            #expect(root.label == "Old, " + L10n.t("connections.notEncrypted"))
            #expect(root.toolTip?.contains(L10n.t("connections.notEncrypted")) == true)
        }
    }

    @Test func theAddressFieldOpensAServerAndShowsAFailure() async throws {
        try await with { b, wc in
            let saved = try await b.add()
            let pane = wc.grid.activePane
            pane.beginPathEditing()
            pane.testPathEditor.testSubmit("sftp://example.test/docs")
            await eventually("opened") { location(wc) == b.place(saved, "/docs") }
            await eventually("listed") { names(wc) == ["a.txt"] }
            pane.beginPathEditing()
            pane.testPathEditor.testSubmit("sftp://example.test/nope")
            await eventually("said") { pane.testPathHint == L10n.t("remote.error.notFound") }
            #expect(location(wc) == b.place(saved, "/docs"))
        }
    }

    @Test func aPaneThatFailsSaysWhyInTheAppsLanguage() async throws {
        try await with { b, wc in
            let saved = try await b.add()
            await b.files.value[saved.id]?.setOnline(false)
            var messages: [String] = []
            wc.grid.activePane.activeTab.model.addOnError { messages.append($0) }
            wc.grid.activePane.navigate(to: b.root(saved))
            await eventually("said") { messages.contains { $0.hasPrefix(L10n.t("remote.error.offline")) } }
        }
    }

    @Test func copyPathIsCopyAddressOnAServer() async throws {
        try await with { b, wc in
            let saved = try await b.add()
            let list = wc.grid.activePane.activeTab.listVC
            let entry = NSMenuItem(title: L10n.t("menu.copyPath"), action: #selector(FileListViewController.copyPath(_:)), keyEquivalent: "")
            wc.grid.activePane.navigate(to: b.place(saved, "/docs"))
            await eventually("listed") { names(wc) == ["a.txt"] }
            #expect(list.validateMenuItem(entry))
            #expect(entry.title == L10n.t("menu.copyAddress"))
            let board = NSPasteboard(name: .init("nspace-test-\(UUID().uuidString)"))
            defer { board.releaseGlobally() }
            list.copyPath(to: board)
            #expect(board.string(forType: .string) == "sftp://example.test/docs")
            list.select([b.place(saved, "/docs/a.txt")])
            list.copyPath(to: board)
            #expect(board.string(forType: .string) == "sftp://example.test/docs/a.txt")
            wc.grid.activePane.navigate(to: FileLocation(onThisMac: b.dir))
            #expect(list.validateMenuItem(entry))
            #expect(entry.title == L10n.t("menu.copyPath"))
        }
    }

    @Test func aFolderOnAServerBecomesABookmark() async throws {
        try await with { b, wc in
            let saved = try await b.add()
            wc.grid.activePane.navigate(to: b.root(saved))
            await eventually("listed") { names(wc) == ["docs"] }
            wc.grid.activePane.activeTab.listVC.select([b.place(saved, "/docs")])
            wc.addSelectionToBookmarks(nil)
            await eventually("bookmarked") {
                wc.sidebar.model.groups.first { $0.kind == .bookmarks }?.children.contains { $0.location == b.place(saved, "/docs") } == true
            }
        }
    }

    @Test func theConnectionsMenuOffersOnlyWhatCanRun() async throws {
        try await with { b, wc in
            _ = try await b.add()
            _ = try await b.add("Share", .smb(SMBOptions(share: "x")))
            await eventually("in the sidebar") { leaves(wc).count == 2 }
            @MainActor func enabled(_ leaf: SidebarLeafNode) -> [Bool] {
                guard case .connection(let connection) = leaf.payload else { return [] }
                return wc.sidebar.connectionItems(for: leaf, connection).map(\.isEnabled)
            }
            b.center.onEdit = { _ in }
            #expect(enabled(leaves(wc)[0]) == [true, false, true, true])
            #expect(enabled(leaves(wc)[1]) == [false, false, true, true])
        }
    }
}
