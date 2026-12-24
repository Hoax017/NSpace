import Connections
import Foundation
import NSpaceTestSupport
import Testing

@Suite struct ConnectionValidationTests {
    private func problems(host: String = "example.test", port: Int? = nil, user: String = "me", path: String = "",
                          _ options: ConnectionOptions = .sftp(SFTPOptions())) -> [ConnectionProblem] {
        SavedConnection(name: "x", host: host, port: port, user: user, initialPath: path, options: options).problems
    }

    @Test(arguments: ["example.test", "192.0.2.1", "::1", "fe80::1%en0", "my_nas", "bücher.example", "NAS"])
    func goodHosts(_ host: String) { #expect(problems(host: host).isEmpty) }

    @Test(arguments: ["sftp://example.test", "me:pw@example.test", "example.test/path", "example.test:22", "-oProxyCommand=x",
                      "a b", "a\nb", ".x", "::1%", "a?b"])
    func badHosts(_ host: String) { #expect(problems(host: host) == [.hostInvalid]) }

    @Test func portsUsersAndPaths() {
        #expect(problems(port: 0) == [.portInvalid])
        #expect(problems(port: 65_536) == [.portInvalid])
        #expect(problems(port: 65_535).isEmpty)
        for user in ["-l", "me:pw", "a\r\nDELE x"] { #expect(problems(user: user) == [.userInvalid]) }
        #expect(problems(user: "me@example.test").isEmpty)
        #expect(problems(user: "") == [.userMissing])
        #expect(problems(user: "", .ftp(FTPOptions())).isEmpty)
        #expect(problems(path: "~/x").isEmpty)
        #expect(problems(path: "x") == [.pathInvalid])
        #expect(problems(path: "/x\r\nDELE y", .ftp(FTPOptions())) == [.pathInvalid])
        #expect(problems(path: "/x?token=1", .webdav(WebDAVOptions())) == [.pathInvalid])
    }

    @Test func optionsOfEachKind() {
        func key(_ path: String) -> ConnectionOptions { .sftp(SFTPOptions(authentication: .key, identityPath: path)) }
        #expect(problems(key("~/.ssh/id")).isEmpty)
        #expect(problems(key("")) == [.identityMissing])
        #expect(problems(key("-----BEGIN OPENSSH PRIVATE KEY-----\nabc")) == [.identityInvalid])
        #expect(problems(.smb(SMBOptions())) == [.shareMissing])
        #expect(problems(.smb(SMBOptions(share: "a/b", domain: "a\\b"))) == [.shareInvalid, .domainInvalid])
        #expect(problems(host: "", .s3(S3Options(region: "eu-west-3"))).isEmpty)
        #expect(problems(host: "", .s3(S3Options())) == [.regionMissing])
        #expect(problems(.s3(S3Options(region: "a b", bucket: "a/b"))) == [.regionInvalid, .bucketInvalid])
    }

    @Test func usualPorts() {
        func port(_ options: ConnectionOptions) -> Int { SavedConnection(name: "", host: "", options: options).effectivePort }
        #expect(port(.sftp(SFTPOptions())) == 22)
        #expect(port(.ftps(FTPSOptions(implicit: true))) == 990)
        #expect(port(.ftps(FTPSOptions())) == 21)
        #expect(port(.webdav(WebDAVOptions(usesTLS: false))) == 80)
        #expect(port(.smb(SMBOptions())) == 445)
    }
}

@Suite struct SSHConfigTests {
    @Test func firstValueWinsAcrossMatchingBlocks() throws {
        let config = SSHConfig(parsing: """
        # comment
        Host web web2   # both
            HostName=%h.example.test
            Port 2222
            IdentityFile "~/.ssh/web key"
        Host *2 !web2
            User never
        Host w?b
            User deploy
        Host plain
        Host *
            Port 22
            User everyone
            IdentityFile %d/.ssh/id_%r
            ProxyCommand secret-tool --token hunter2
        """)
        #expect(!config.isPartial)
        #expect(config.hosts == [
            SSHConfigHost.sample("web", "web.example.test", 2222, "deploy", "~/.ssh/web key"),
            SSHConfigHost.sample("web2", "web2.example.test", 2222, "everyone", "~/.ssh/web key"),
            SSHConfigHost.sample("plain", "plain", 22, "everyone", "~/.ssh/id_everyone"),
        ])
        #expect(!"\(config)".contains("hunter2"))
    }

    @Test func matchAndIncludeAreSaidToBeSkipped() {
        let config = SSHConfig(parsing: "Include other\nHost a\n  User me\nMatch host a\n  Port 99\nHost b")
        #expect(config.isPartial)
        #expect(config.hosts.map(\.alias) == ["a", "b"])
        #expect(config.hosts[0].port == nil)
    }

    @Test func aHostBecomesAConnection() {
        let config = SSHConfig(parsing: "Host a\nHost b\n IdentityFile none\nHost c\n IdentityFile %C/x\nHost d\n IdentityFile /k")
        let made = config.hosts.map { $0.connection(localUser: "me") }
        #expect(made.map(\.user) == ["me", "me", "me", "me"])
        #expect(made.map(\.options) == [.sftp(SFTPOptions(authentication: .agent)), .sftp(SFTPOptions(authentication: .agent)),
                                        .sftp(SFTPOptions(authentication: .agent)), .sftp(SFTPOptions(authentication: .key, identityPath: "/k"))])
        #expect(made.allSatisfy { $0.problems.isEmpty })
    }

    @Test func aHostilePatternEndsQuickly() {
        let stars = String(repeating: "*a", count: 400)
        let config = SSHConfig(parsing: "Host \(String(repeating: "a", count: 2000))b\nHost \(stars)\n User me")
        #expect(config.hosts.count == 1)
    }

    @Test func filesThatCannotBeRead() throws {
        let dir = try FaultFixture.tempDir("nspace-sshconfig")
        defer { FaultFixture.remove(dir) }
        func reason(_ url: URL) -> ConnectionError.Reason? {
            do { _ = try SSHConfig.read(from: url) } catch { return (error as? ConnectionError)?.reason }
            return nil
        }
        #expect(reason(dir.appendingPathComponent("missing")) == .notFound)
        #expect(reason(dir) == .unreadableFile)
        let pipe = dir.appendingPathComponent("pipe")
        #expect(mkfifo(pipe.path, 0o600) == 0)
        #expect(reason(pipe) == .unreadableFile)
        let big = dir.appendingPathComponent("big")
        try FaultFixture.write(Data(count: SSHConfig.maxBytes + 1), to: big)
        #expect(reason(big) == .unreadableFile)
        let good = dir.appendingPathComponent("config")
        try FaultFixture.write(Data("Host a".utf8), to: good)
        #expect(try SSHConfig.read(from: good).hosts.count == 1)
        chmod(good.path, 0)
        #expect(reason(good) == .unreadableFile)
    }
}

private extension SSHConfigHost {
    /// The type has no public initializer, so the expected value goes through the parser too
    static func sample(_ alias: String, _ host: String, _ port: Int, _ user: String, _ identity: String) -> SSHConfigHost {
        SSHConfig(parsing: "Host \(alias)\nHostName \(host)\nPort \(port)\nUser \(user)\nIdentityFile \"\(identity)\"").hosts[0]
    }
}

@Suite final class TrustStoreTests {
    let dir: URL
    let server = ServerEndpoint(host: "example.test", port: 22)
    let key = ServerIdentity.hostKey(algorithm: "ssh-ed25519", blob: Data("one".utf8))
    let otherKey = ServerIdentity.hostKey(algorithm: "ssh-ed25519", blob: Data("two".utf8))
    let rsa = ServerIdentity.hostKey(algorithm: "rsa-sha2-512", blob: Data("rsa".utf8))
    var file: URL { dir.appendingPathComponent(TrustStore.fileName) }

    init() throws { dir = try FaultFixture.tempDir("nspace-trust") }
    deinit { FaultFixture.remove(dir) }

    @Test func aTrustedKeyIsKnownAfterARelaunch() async throws {
        let store = TrustStore(directory: dir)
        #expect(try await store.check(key, at: server) == .unknown)
        try await store.trust(key, at: server)
        let later = TrustStore(directory: dir)
        #expect(try await later.check(key, at: ServerEndpoint(host: "EXAMPLE.test.", port: 22)) == .trusted)
        #expect(try await later.check(key, at: ServerEndpoint(host: "example.test", port: 2222)) == .unknown)
        #expect(try await later.algorithms(for: server) == ["ssh-ed25519"])
        try await later.forget(.sshHostKey, at: server)
        #expect(try await later.all().isEmpty)
    }

    @Test func aChangedKeyIsNeitherUnknownNorTrustable() async throws {
        let store = TrustStore(directory: dir)
        try await store.trust(key, at: server)
        for presented in [otherKey, rsa] {
            guard case .changed(let change) = try await store.check(presented, at: server) else { Issue.record("must be a change"); return }
            #expect(change.trusted == [key])
            #expect(change.presented == presented)
            await #expect(throws: ConnectionError.self) { try await store.trust(presented, at: self.server) }
        }
        #expect(try await store.check(key, at: server) == .trusted)
    }

    @Test func aChangeIsAcceptedOnlyAsItWasShown() async throws {
        let store = TrustStore(directory: dir)
        try await store.trust(key, at: server)
        guard case .changed(let change) = try await store.check(otherKey, at: server) else { Issue.record("must be a change"); return }
        try await store.replaceIdentity(change)
        #expect(try await store.check(otherKey, at: server) == .trusted)
        guard case .changed = try await store.check(key, at: server) else { Issue.record("the old key must be a change"); return }
        await #expect(throws: ConnectionError.self) { try await store.replaceIdentity(change) }
    }

    @Test func aSecondKeyNeedsATrustedOne() async throws {
        let store = TrustStore(directory: dir)
        try await store.trust(key, at: server)
        await #expect(throws: ConnectionError.self) { try await store.trust(self.rsa, vouchedForBy: self.otherKey, at: self.server) }
        try await store.trust(rsa, vouchedForBy: key, at: server)
        #expect(try await store.check(rsa, at: server) == .trusted)
        #expect(try await store.check(key, at: server) == .trusted)
    }

    @Test func certificatesAndHostKeysAreSeparate() async throws {
        let store = TrustStore(directory: dir)
        let certificate = ServerIdentity.certificate(der: Data("cert".utf8))
        try await store.trust(key, at: server)
        #expect(try await store.check(certificate, at: server) == .unknown)
        try await store.trust(certificate, at: server)
        guard case .changed = try await store.check(.certificate(der: Data("new".utf8)), at: server) else { Issue.record("must be a change"); return }
    }

    /// Otherwise damaging the file would turn a changed key into a first contact
    @Test func nothingIsCheckedUntilTheLossOfTheFileIsReported() async throws {
        try FaultFixture.write(Data("nope".utf8), to: file)
        let store = TrustStore(directory: dir)
        await #expect(throws: ConnectionError.self) { try await store.check(self.key, at: self.server) }
        await #expect(throws: ConnectionError.self) { try await store.trust(self.key, at: self.server) }
        #expect(await store.takeProblem()?.reason == .damagedFile)
        #expect(try await store.check(key, at: server) == .unknown)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.contains("corrupt-") })
    }

    @Test func aFailedSaveTrustsNothing() async throws {
        let store = TrustStore(directory: dir)
        try await FaultFixture.withReadOnly(dir) {
            await #expect(throws: ConnectionError.self) { try await store.trust(self.key, at: self.server) }
        }
        #expect(try await store.check(key, at: server) == .unknown)
    }

    @Test func fingerprintsReadAsPeopleKnowThem() {
        #expect(ServerIdentity.hostKey(algorithm: "x", blob: Data()).fingerprint == "SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU")
        #expect(ServerIdentity.certificate(der: Data()).fingerprint.hasPrefix("E3:B0:C4:42"))
    }
}
