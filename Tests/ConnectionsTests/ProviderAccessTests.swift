import Connections
import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing

/// Counts the questions and gives one answer
private actor Person<Answer: Sendable> {
    private let answer: Answer
    private(set) var questions = 0
    init(_ answer: Answer) { self.answer = answer }
    func ask() -> Answer { questions += 1; return answer }
}

private actor Reports {
    private(set) var reasons: [ConnectionError.Reason] = []
    func add(_ error: ConnectionError) { reasons.append(error.reason) }
}

/// Through the contract only, as a provider sees it
@Suite final class ProviderAccessTests {
    let dir: URL
    let store = FaultyCredentialStore()
    let library: ConnectionLibrary
    let one = SavedConnection(name: "One", host: "example.test", user: "me", options: .sftp(SFTPOptions()))
    let key = ServerIdentity(kind: .sshHostKey, host: "example.test", port: 22, label: "ssh-ed25519", sha256: Data("one".utf8))
    let otherKey = ServerIdentity(kind: .sshHostKey, host: "example.test", port: 22, label: "ssh-ed25519", sha256: Data("two".utf8))

    init() throws {
        dir = try FaultFixture.tempDir("nspace-provider-access")
        library = ConnectionLibrary(directory: dir, credentials: store)
    }
    deinit { FaultFixture.remove(dir) }

    private func source(_ person: Person<SavedCredentialSource.Answer?>) -> any CredentialSource {
        SavedCredentialSource(library: library) { _, _, _, _ in await person.ask() }
    }

    @Test func aSavedSecretIsGivenWithoutAQuestionUntilItIsRefused() async throws {
        try await library.save(one, secrets: [.password: .set(Secret("old"))])
        let person = Person<SavedCredentialSource.Answer?>(.init(Secret("new"), isKept: true))
        let source = source(person)
        #expect(try await source.secret(.password, for: one.id, rejected: false)?.reveal() == Data("old".utf8))
        #expect(await person.questions == 0)
        #expect(try await source.secret(.password, for: one.id, rejected: true)?.reveal() == Data("new".utf8))
        #expect(await person.questions == 1)
        #expect(store.values == ["new"])
    }

    @Test func anAnswerIsKeptOnlyWhenTheUserSaysSo() async throws {
        try await library.save(one)
        let source = source(Person(.init(Secret("once"), isKept: false)))
        #expect(try await source.secret(.password, for: one.id, rejected: false)?.reveal() == Data("once".utf8))
        #expect(store.values.isEmpty)
        #expect(try await self.source(Person(nil)).secret(.password, for: one.id, rejected: false) == nil)
    }

    @Test func whatWasTypedLastsAsLongAsTheConnection() async throws {
        try await library.save(one)
        let person = Person<SavedCredentialSource.Answer?>(.init(Secret("once"), isKept: false))
        let source = SavedCredentialSource(library: library) { _, _, _, _ in await person.ask() }
        for _ in 0..<3 { #expect(try await source.secret(.password, for: one.id, rejected: false)?.reveal() == Data("once".utf8)) }
        #expect(await person.questions == 1, "a reconnect does not ask again")
        _ = try await source.secret(.password, for: one.id, rejected: true)
        #expect(await person.questions == 2, "a refused one is asked again")
        source.forget()
        for _ in 0..<2 { _ = try await source.secret(.password, for: one.id, rejected: false) }
        #expect(await person.questions == 4, "and nothing is remembered after the end")
        #expect(store.values.isEmpty)
    }

    @Test func aOneTimeCodeIsAskedEachTimeAndKeptNowhere() async throws {
        try await library.save(one)
        let person = Person<SavedCredentialSource.Answer?>(.init(Secret("123456"), isKept: true))
        let source = source(person)
        for _ in 0..<2 { #expect(try await source.secret(.oneTimeCode, for: one.id, rejected: false, prompt: ServerPrompt("Code:")) != nil) }
        #expect(await person.questions == 2)
        try await source.store(Secret("123456"), as: .oneTimeCode, for: one.id)
        #expect(store.values.isEmpty)
    }

    @Test func aPromptOfTheServerIsOneCleanLine() {
        #expect(ServerPrompt(" Code\n\nfor\u{202E}you:\u{1B}[2J ")?.text == "Code for\u{FFFD}you:\u{FFFD}[2J")
        #expect(ServerPrompt(String(repeating: "x", count: 5000))?.text.count == ServerPrompt.longest)
        #expect(ServerPrompt(" \n ") == nil)
    }

    @Test func theKeyTypesOnRecordAreKnown() async throws {
        let store = TrustStore(directory: dir)
        let trust = SavedServerTrust(store: store, confirm: { _, _ in false }, report: { _, _, _ in })
        #expect(await trust.hostKeyTypes(host: "example.test", port: 22).isEmpty)
        try await store.trust(key, for: one.id)
        #expect(await trust.hostKeyTypes(host: "EXAMPLE.test", port: 22) == ["ssh-ed25519"])
        #expect(await trust.hostKeyTypes(host: "example.test", port: 2222).isEmpty)
    }

    @Test func aRenewedSecretIsStored() async throws {
        try await library.save(one)
        let source = source(Person(nil))
        try await source.store(Secret(Data([0xFF, 0x00])), as: .refreshToken, for: one.id)     // Not text: kept byte for byte
        #expect(try await source.secret(.refreshToken, for: one.id, rejected: false)?.reveal() == Data([0xFF, 0x00]))
    }

    @Test func aRefusedKeychainAndAMissingConnectionAreErrorsNotQuestions() async throws {
        try await library.save(one)
        let person = Person<SavedCredentialSource.Answer?>(.init(Secret("x"), isKept: true))
        let source = source(person)
        await #expect(throws: ConnectionError.self) { try await source.secret(.password, for: ConnectionID(), rejected: false) }
        store.fail(.read, CredentialStoreError.denied)
        await #expect(throws: ConnectionError.self) { try await source.secret(.password, for: self.one.id, rejected: false) }
        #expect(await person.questions == 0)
    }

    @Test func clearTextIsRefusedUnlessTheUserAgreesAndTheAnswerIsKept() async throws {
        let store = TrustStore(directory: dir), yes = Person(true), no = Person(false), reports = Reports()
        #expect(await !SavedServerTrust(store: store, confirm: { _, _ in true }, report: { _, _, _ in }).allowsClearText(host: "a.test", port: 80, for: one.id), "no by default")
        func trust(_ person: Person<Bool>) -> any ServerTrust {
            SavedServerTrust(store: store, confirm: { _, _ in false }, report: { error, _, _ in await reports.add(error) }, confirmClearText: { _, _ in await person.ask() })
        }
        #expect(await !trust(no).allowsClearText(host: "a.test", port: 80, for: one.id))
        #expect(await trust(yes).allowsClearText(host: "a.test", port: 80, for: one.id))
        #expect(await trust(no).allowsClearText(host: "A.test.", port: 80, for: one.id))
        #expect(await yes.questions == 1)
        #expect(await no.questions == 1)
        #expect(await !trust(no).allowsClearText(host: "a.test", port: 81, for: one.id))
        #expect(await !trust(no).allowsClearText(host: "a.test", port: 80, for: ConnectionID()))
        // What cannot be written down is not allowed: nobody could take it back
        let blocked = dir.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let broken = SavedServerTrust(store: TrustStore(directory: blocked), confirm: { _, _ in false }, report: { error, _, _ in await reports.add(error) },
                                      confirmClearText: { _, _ in true })
        #expect(await !broken.allowsClearText(host: "a.test", port: 80, for: one.id))
        #expect(await reports.reasons.count == 1)
    }

    @Test func anUnknownServerIsAskedAboutOnce() async throws {
        let reports = Reports()
        func trust(_ person: Person<Bool>) -> any ServerTrust {
            SavedServerTrust(store: TrustStore(directory: dir), confirm: { _, _ in await person.ask() }, report: { error, _, _ in await reports.add(error) })
        }
        #expect(await trust(Person(false)).isTrusted(key, for: one.id) == false)
        #expect(await trust(Person(true)).isTrusted(key, for: one.id))
        let later = Person(false)
        #expect(await trust(later).isTrusted(key, for: one.id))
        #expect(await later.questions == 0)
        #expect(await reports.reasons.isEmpty)
    }

    @Test func aChangedServerAndAFailedSaveAreRefusedAndReported() async throws {
        let reports = Reports(), person = Person(true)
        let trust = SavedServerTrust(store: TrustStore(directory: dir), confirm: { _, _ in await person.ask() }, report: { error, _, _ in await reports.add(error) })
        try await FaultFixture.withReadOnly(dir) { #expect(await trust.isTrusted(self.key, for: self.one.id) == false) }
        #expect(await trust.isTrusted(key, for: one.id))
        #expect(await person.questions == 2)
        #expect(await trust.isTrusted(otherKey, for: one.id) == false)
        #expect(await person.questions == 2)
        #expect(await reports.reasons == [.saveFailed, .identityChanged])
    }

    @Test func aProfileHoldsWhatAProviderNeeds() {
        let s3 = SavedConnection(name: "n", host: "", user: "AKIA", options: .s3(S3Options(region: "eu", bucket: "b"))).profile
        #expect(s3.kind == "s3")
        #expect(s3.user == "AKIA")
        #expect(s3.options == ["region": "eu", "bucket": "b", "pathStyle": "false", "tls": "true"])
        let ftp = SavedConnection(name: "n", host: "h", port: 2121, initialPath: "/x", options: .ftp(FTPOptions())).profile
        #expect(ftp.user == nil)
        #expect(ftp.port == 2121)
        #expect(ftp.options == ["passive": "true", "initialPath": "/x"])
        #expect(one.profile.id == one.id)
    }
}
