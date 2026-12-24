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
        SavedCredentialSource(library: library) { _, _, _ in await person.ask() }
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
