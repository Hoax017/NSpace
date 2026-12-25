import Connections
import CryptoKit
import Foundation
import NSpaceContracts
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
        #expect(problems(.smb(SMBOptions())).isEmpty, "macOS shows the shares")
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

private func identity(_ value: String, _ label: String = "ssh-ed25519", kind: ServerIdentity.Kind = .sshHostKey,
                      host: String = "example.test", port: Int = 22) -> ServerIdentity {
    ServerIdentity(kind: kind, host: host, port: port, label: label, sha256: Data(value.utf8))
}

@Suite final class TrustStoreTests {
    let dir: URL
    let connection = ConnectionID()
    let server = ServerEndpoint(host: "example.test", port: 22)
    let key = identity("one")
    let otherKey = identity("two")
    let rsa = identity("rsa", "rsa-sha2-512")
    var file: URL { dir.appendingPathComponent(TrustStore.fileName) }

    init() throws { dir = try FaultFixture.tempDir("nspace-trust") }
    deinit { FaultFixture.remove(dir) }

    @Test func aTrustedKeyIsKnownAfterARelaunchAndForEveryConnection() async throws {
        let store = TrustStore(directory: dir)
        #expect(try await store.check(key, for: connection) == .unknown)
        try await store.trust(key, for: connection)
        let later = TrustStore(directory: dir)
        #expect(try await later.check(identity("one", host: "EXAMPLE.test."), for: ConnectionID()) == .trusted)
        #expect(try await later.check(identity("one", port: 2222), for: connection) == .unknown)
        #expect(try await later.algorithms(for: server) == ["ssh-ed25519"])
    }

    @Test func aChangedKeyIsTrustedOnlyOnceTheOldOneIsForgotten() async throws {
        let store = TrustStore(directory: dir)
        try await store.trust(key, for: connection)
        for presented in [otherKey, rsa] {
            #expect(try await store.check(presented, for: connection) == .changed(trusted: [key]))
            await #expect(throws: ConnectionError.self) { try await store.trust(presented, for: self.connection) }
        }
        #expect(try await store.check(key, for: connection) == .trusted)
        try await store.forget(try #require(try await store.all().first))
        try await store.trust(otherKey, for: connection)
        #expect(try await store.check(key, for: connection) == .changed(trusted: [otherKey]))
    }

    @Test func aSecondKeyNeedsATrustedOneOfTheSameServer() async throws {
        let store = TrustStore(directory: dir)
        let elsewhere = identity("three", host: "other.test")
        try await store.trust(key, for: connection)
        try await store.trust(elsewhere, for: connection)
        for voucher in [otherKey, elsewhere] {
            await #expect(throws: ConnectionError.self) { try await store.trust(self.rsa, vouchedForBy: voucher, for: self.connection) }
        }
        try await store.trust(rsa, vouchedForBy: key, for: connection)
        #expect(try await store.check(rsa, for: connection) == .trusted)
        #expect(try await store.check(key, for: connection) == .trusted)
    }

    @Test func aCertificateIsAcceptedForOneConnectionOnly() async throws {
        let store = TrustStore(directory: dir)
        let certificate = identity("cert", "CN=nas", kind: .tlsCertificate), renewed = identity("new", "CN=nas", kind: .tlsCertificate)
        try await store.trust(key, for: connection)
        #expect(try await store.check(certificate, for: connection) == .unknown)
        try await store.trust(certificate, for: connection)
        #expect(try await store.check(certificate, for: connection) == .trusted)
        #expect(try await store.check(certificate, for: ConnectionID()) == .unknown)
        #expect(try await store.check(renewed, for: connection) == .changed(trusted: [certificate]))
    }

    /// Otherwise damaging the file would turn a changed key into a first contact
    @Test func nothingIsCheckedUntilTheLossOfTheFileIsReported() async throws {
        try FaultFixture.write(Data("nope".utf8), to: file)
        let store = TrustStore(directory: dir)
        await #expect(throws: ConnectionError.self) { try await store.check(self.key, for: self.connection) }
        await #expect(throws: ConnectionError.self) { try await store.trust(self.key, for: self.connection) }
        #expect(await store.takeProblem()?.reason == .damagedFile)
        #expect(try await store.check(key, for: connection) == .unknown)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.contains("corrupt-") })
    }

    @Test func aFailedSaveTrustsNothing() async throws {
        let store = TrustStore(directory: dir)
        try await FaultFixture.withReadOnly(dir) {
            await #expect(throws: ConnectionError.self) { try await store.trust(self.key, for: self.connection) }
        }
        #expect(try await store.check(key, for: connection) == .unknown)
    }

    @Test func fingerprintsReadAsPeopleKnowThem() {
        func shown(_ kind: ServerIdentity.Kind) -> String {
            ServerIdentity(kind: kind, host: "h", port: 1, label: "", sha256: Data(SHA256.hash(data: Data()))).fingerprint
        }
        #expect(shown(.sshHostKey) == "SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU")
        #expect(shown(.tlsCertificate).hasPrefix("E3:B0:C4:42"))
    }
}

@Suite struct ConnectionAddressTests {
    private func parse(_ text: String) throws -> SavedConnection { try ConnectionAddress(parsing: text).connection }

    @Test func partsAreRead() throws {
        let full = try parse(" sftp://me@example.test:2222/srv/a%20b ")
        #expect([full.host, full.user, full.initialPath, full.name] == ["example.test", "me", "/srv/a b", "example.test"])
        #expect(full.port == 2222)
        #expect(full.problems.isEmpty)
        #expect(try parse("me@example.test").kind == .sftp)
        #expect(try parse("ssh://me@[::1]:22/~/x").initialPath == "~/x")
        #expect(try parse("ssh://me@[::1]:22").host == "::1")
        #expect(try parse("http://nas/dav").options == .webdav(WebDAVOptions(usesTLS: false)))
        #expect(try parse("ftps://nas").effectivePort == 990)
        let smb = try parse("smb://nas/Public/films")
        #expect(smb.options == .smb(SMBOptions(share: "Public")))
        #expect(smb.initialPath == "/films")
        #expect(try parse("s3://photos/2024").options == .s3(S3Options(bucket: "photos")))
    }

    @Test(arguments: ["sftp://me:hunter2@example.test/x", "me:hunter2@example.test", "https://me:hunte%722@example.test"])
    func aPasswordComesOutOnItsOwn(_ text: String) throws {
        let address = try ConnectionAddress(parsing: text)
        #expect(address.password?.reveal() == Data("hunter2".utf8))
        var dumped = ""
        dump(address, to: &dumped)
        #expect(!dumped.contains("hunter2") && !"\(address)".contains("hunter2"))
        #expect(try ConnectionAddress(parsing: "ftp://me:@h").password == nil)
    }

    /// Cut in the wrong place, part of the password would pass for a port or a path
    @Test(arguments: ["sftp://me:12/hunter2@h", "sftp://me:12#hunter2@h", "sftp://me:12?hunter2@h", "https://h/x?token=hunter2",
                      "sftp://me:hunter2", "gopher://hunter2", "sftp://", "", "sftp://h:99999", "sftp://[::1", "sftp://me:hunter2%@h"])
    func whatCouldHideAPasswordIsRefusedWithoutQuotingIt(_ text: String) {
        do {
            _ = try ConnectionAddress(parsing: text)
            Issue.record("must fail")
        } catch {
            #expect(!"\(error) \(error.localizedDescription)".contains("hunter2"))
            #expect(error is ConnectionError)
        }
    }

    @Test func thePasswordIsTakenOutOfTheText() throws {
        #expect(try ConnectionAddress(parsing: "SFTP://me:hunter2@h:22/a%20b").textWithoutPassword == "sftp://me@h:22/a%20b")
        #expect(try ConnectionAddress(parsing: " sftp://me@h/a ").textWithoutPassword == "sftp://me@h/a")
        #expect(try ConnectionAddress(parsing: "me:p%40w@h").textWithoutPassword == "sftp://me@h")
    }

    private let everyKind: [ConnectionOptions] = [
        .sftp(SFTPOptions()), .ftp(FTPOptions()), .ftps(FTPSOptions()), .ftps(FTPSOptions(implicit: true)), .webdav(WebDAVOptions()),
        .webdav(WebDAVOptions(usesTLS: false)), .smb(SMBOptions(share: "My share")), .s3(S3Options(region: "eu", bucket: "photos")),
        .s3(S3Options(region: "eu")),
    ]

    @Test func aCopiedAddressLeadsBackAndNamesNoAccount() throws {
        let root = RemoteLocation(connection: ConnectionID())
        let names = ["srv", "a b?#@%:é", "e\u{301}"]
        for options in everyKind {
            for port in [nil, 2222] {
                for host in ["example.test", "fe80::1%en0"] {
                    let saved = SavedConnection(name: "Secret name", host: options.kind == .s3 ? "" : host, port: port, user: "someone",
                                                initialPath: "/hidden", options: options)
                    let place = names.reduce(root) { $0.appending(RemoteName($1)!) }
                    let text = try #require(ConnectionAddress.text(of: place, on: saved))
                    #expect(!text.contains("someone") && !text.contains("Secret") && text.contains("hidden") == (options.kind == .webdav),
                            "over WebDAV the initial path is a part of every address")
                    let read = try ConnectionAddress(parsing: text)
                    #expect(read.isMet(by: saved), "\(text)")
                    #expect(read.password == nil)
                    #expect(root.following(try #require(read.path(on: saved))) == place, "\(text)")
                    // The root is a place of its own, and not the initial path
                    if let top = ConnectionAddress.text(of: root, on: saved) {
                        #expect(try ConnectionAddress(parsing: top).path(on: saved) == "/", "\(top)")
                    } else {
                        #expect(options == .s3(S3Options(region: "eu")))
                    }
                }
            }
        }
    }

    @Test func aWebDAVAddressCountsFromTheRootOfTheConnection() throws {
        let saved = SavedConnection(name: "n", host: "cloud.test", initialPath: "/remote.php/dav/", options: .webdav(WebDAVOptions()))
        func read(_ text: String) throws -> ConnectionAddress { try ConnectionAddress(parsing: text) }
        #expect(try read("https://cloud.test/remote.php/dav/a/b").path(on: saved) == "/a/b")
        #expect(try read("https://cloud.test/remote.php/dav").path(on: saved) == "/")
        #expect(try read("https://cloud.test/").path(on: saved) == nil)
        #expect(try read("https://cloud.test/remote.php/dav/a").isMet(by: saved))
        #expect(try !read("https://cloud.test/remote.php/other").isMet(by: saved))
        #expect(try !read("https://cloud.test/remote.php/davs").isMet(by: saved))
        #expect(saved.startPath.isEmpty)
        #expect(SavedConnection(name: "n", host: "h", initialPath: "/srv", options: .sftp(SFTPOptions())).startPath == "/srv")
    }

    @Test func anAddressMeetsOnlyItsConnection() throws {
        func meets(_ text: String, _ saved: SavedConnection) throws -> Bool { try ConnectionAddress(parsing: text).isMet(by: saved) }
        let saved = SavedConnection(name: "n", host: "Example.test", user: "me", options: .sftp(SFTPOptions(authentication: .agent)))
        #expect(try meets("sftp://example.test:22/x", saved))
        #expect(try meets("ssh://me@example.test.", saved))
        #expect(try !meets("sftp://you@example.test", saved))
        #expect(try !meets("sftp://example.test:2222", saved))
        #expect(try !meets("ftp://example.test", saved))
        let plain = SavedConnection(name: "n", host: "nas", port: 443, options: .webdav(WebDAVOptions(usesTLS: false)))
        #expect(try !meets("https://nas", plain), "never from an encrypted address to a clear one")
        let share = SavedConnection(name: "n", host: "nas", options: .smb(SMBOptions(share: "Public")))
        #expect(try meets("smb://nas/public/a", share))
        #expect(try !meets("smb://nas/other", share))
        let all = SavedConnection(name: "n", host: "nas", options: .smb(SMBOptions()))
        #expect(try meets("smb://nas/other", all))
        #expect(try ConnectionAddress(parsing: "smb://nas/other/a b").path(on: all) == "/other/a b", "the share is the first part")
        #expect(try ConnectionAddress(parsing: "smb://nas/public/a").path(on: share) == "/a")
        #expect(share.namesShare(of: try ConnectionAddress(parsing: "smb://nas/public")))
        #expect(!all.namesShare(of: try ConnectionAddress(parsing: "smb://nas/public")))
        #expect(try ConnectionAddress(parsing: "sftp://example.test").path(on: saved) == nil)
    }

    /// Connections saved before guests were an option, and that a guest is nobody with a password
    @Test func aGuestOfAShareIsOnlyWhoSaidSo() throws {
        let old = try JSONDecoder().decode(SMBOptions.self, from: Data(#"{"share":"Public","domain":""}"#.utf8))
        #expect(old == SMBOptions(share: "Public") && !old.guest)
        let guest = SMBOptions(share: "Public", guest: true)
        #expect(try JSONDecoder().decode(SMBOptions.self, from: JSONEncoder().encode(guest)) == guest)
        #expect(ConnectionOptions.smb(guest).secretKinds.isEmpty && ConnectionOptions.smb(old).secretKinds == [.password])
    }

    @Test func whatIsNotEncryptedIsKnown() {
        let clear = everyKind.filter { !SavedConnection(name: "n", host: "h", options: $0).isEncrypted }
        #expect(clear == [.ftp(FTPOptions()), .webdav(WebDAVOptions(usesTLS: false))])
        #expect(!SavedConnection(name: "n", host: "h", options: .s3(S3Options(usesTLS: false))).isEncrypted)
    }

    @Test func oneAccountSavedTwiceIsNoticed() {
        func made(_ options: ConnectionOptions, host: String = "nas", user: String = "me") -> SavedConnection {
            SavedConnection(name: "n", host: host, user: user, options: options)
        }
        let one = made(.sftp(SFTPOptions()))
        #expect(one.sharesAccount(with: made(.ftp(FTPOptions()), host: "NAS.")))
        #expect(!one.sharesAccount(with: made(.sftp(SFTPOptions()), user: "you")))
        #expect(!made(.smb(SMBOptions(share: "a"))).sharesAccount(with: made(.smb(SMBOptions(share: "b")))))
        #expect(!made(.s3(S3Options(bucket: "a")), host: "").sharesAccount(with: made(.s3(S3Options(bucket: "b")), host: "")))
        #expect(!one.sharesAccount(with: made(.s3(S3Options()))))
        var renamed = one
        renamed.name = "other"
        renamed.folderID = UUID()
        #expect(one.opensLike(renamed))
        renamed.port = 2222
        #expect(!one.opensLike(renamed))
    }
}

@Suite final class TrustSettingsTests {
    let dir: URL
    init() throws { dir = try FaultFixture.tempDir("nspace-trust-settings") }
    deinit { FaultFixture.remove(dir) }

    @Test func aConnectionShowsWhatWasAcceptedForIt() async throws {
        let store = TrustStore(directory: dir)
        let ssh = SavedConnection(name: "a", host: "nas", user: "me", options: .sftp(SFTPOptions()))
        let twin = SavedConnection(name: "b", host: "NAS", user: "you", options: .sftp(SFTPOptions()))
        let web = SavedConnection(name: "c", host: "nas", options: .webdav(WebDAVOptions()))
        let key = ServerIdentity(kind: .sshHostKey, host: "nas", port: 22, label: "ssh-ed25519", sha256: Data([1]))
        let certificate = ServerIdentity(kind: .tlsCertificate, host: "nas", port: 443, label: "CN=nas", sha256: Data([2]))
        try await store.trust(key, for: ssh.id)
        try await store.trust(certificate, for: web.id)
        #expect(try await store.servers(of: ssh).map(\.identity) == [key])
        #expect(try await store.servers(of: twin).map(\.identity) == [key])
        #expect(try await store.servers(of: web).map(\.identity) == [certificate])
        try await store.forgetExceptions(of: ssh.id)
        #expect(try await store.all().count == 2, "a host key counts for the other connections too")
        try await store.forgetExceptions(of: web.id)
        #expect(try await store.all().map(\.identity) == [key])
    }
}
