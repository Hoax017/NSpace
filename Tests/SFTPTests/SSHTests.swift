import CryptoKit
import Foundation
import NSpaceContracts
@testable import NSpaceSSH
import NSpaceTestSupport
import Testing
@testable import SFTP

// ssh itself: what it is started with, what it asks, and a whole connection to a private sshd on the loopback address

private func profile(host: String = "server.example", port: Int? = nil, user: String? = nil, _ options: [String: String] = [:]) -> ConnectionProfile {
    ConnectionProfile(name: "test", kind: "sftp", host: host, port: port, user: user, options: options)
}

private func arguments(_ profile: ConnectionProfile) throws -> [String] {
    let authentication = profile.options["authentication"].flatMap(SSHContext.Authentication.init)
    return try SSHCommand.connectionArguments(profile, authentication, profile.options["identityPath"])
}

@Suite struct SSHCommandTests {
    @Test func theServerIsTheLastWordAfterTheOptions() throws {
        #expect(try arguments(profile()) == ["-s", "--", "server.example", "sftp"])
        let full = try arguments(profile(port: 2222, user: "CORP\\ann", ["authentication": "key", "identityPath": "/k/my \"100%\" key"]))
        #expect(full.starts(with: ["-p", "2222", "-l", "CORP\\ann", "-o", #"IdentityFile="/k/my \"100%%\" key""#, "-o", "IdentitiesOnly=yes"]))
        #expect(full.suffix(4) == ["-s", "--", "server.example", "sftp"])
    }

    @Test(arguments: ["-oProxyCommand=touch /tmp/x", "a b", "user@host", "ssh://host", "host;id", "$(id)", "`id`", "", "a\nb", "host/x", "a%h", "[::1]"])
    func aHostThatCouldMeanMoreIsRefused(_ host: String) {
        #expect(throws: FileSystemError.self) { try arguments(profile(host: host)) }
    }

    @Test(arguments: ["-oProxyCommand=id", "a;id", "$(id)", "`id`", "", "a\nb", "a -oX", "it's", "a|b"])
    func aUserThatCouldMeanMoreIsRefused(_ user: String) {
        #expect(throws: FileSystemError.self) { try arguments(profile(user: user)) }
    }

    @Test func ordinaryNamesPass() throws {
        for host in ["localhost", "192.168.1.2", "fe80::1%en0", "::1", "my_nas.local", "WORK"] { #expect(try SSHCommand.host(host) == host) }
        #expect(try SSHCommand.host("b\u{FC}cher.example") == "xn--bcher-kva.example")
        for user in ["ann", "ann@corp.example", "CORP\\ann", "Ann Smith"] { #expect(SSHCommand.isUser(user)) }
        #expect(throws: FileSystemError.self) { try arguments(profile(port: 0)) }
        #expect(throws: FileSystemError.self) { try arguments(profile(["authentication": "key", "identityPath": "/k/${HOME}"])) }
    }

    @Test func ourSettingsStandAboveTheUsersFile() throws {
        let text = SSHCommand.configuration(helper: "/t/ask", tool: SSHTool(configurationFiles: ["/a/config"]))
        let include = try #require(text.range(of: "Include \"/a/config\""))
        for line in ["StrictHostKeyChecking yes", "UpdateHostKeys no", "ControlPath none", "ClearAllForwardings yes", "PermitLocalCommand no"] {
            #expect(try #require(text.range(of: line)).upperBound < include.lowerBound)
        }
    }

    @Test func theFilesArePrivateHoldNoSecretAndGo() throws {
        let launch = try SSHCommand.launch(profile(), tool: SSHTool(), approved: [:]) { _, _, _ in nil }
        let folder = try #require(launch.ssh?.folder)
        defer { FaultFixture.remove(folder) }
        var info = stat()
        #expect(stat(folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        #expect(launch.environment["SSH_ASKPASS_REQUIRE"] == "force")
    }
}

@Suite struct SSHDialogTests {
    private static let key = "AAAAC3NzaC1lZDI1NTE5AAAAIL8L6s47P2DarvP+EMhS4AwwlFR0Pk/mEeDlm48q5IVy"

    private final class Log {
        var replies: [String] = []
        var asked: [String] = []
        var refused: [FileSystemError] = []
    }

    private static func context(_ authentication: SSHContext.Authentication?, approved: [String: HostKey] = [:]) -> SSHContext {
        SSHContext(folder: URL(fileURLWithPath: "/nonexistent"), mark: "MARK", approved: approved, authentication: authentication,
                   identityPath: "/k/id", secret: { _, _, _ in nil })
    }

    private static func dialog(_ context: SSHContext) -> (SSHDialog, Log) {
        let log = Log()
        return (SSHDialog(context, pid: 7, reply: { log.replies.append($0) }, ask: { log.asked.append("\($0) \($1)" + ($2.map { " " + $0.text } ?? "")) },
                          refuse: { log.refused.append($0) }), log)
    }

    private static func ask(_ prompt: String, pid: Int = 7, mark: String = "MARK") -> Data {
        Data("\(mark) ask \(pid) \(Data(prompt.utf8).base64EncodedString())\n".utf8)
    }

    @Test func aPasswordIsAskedForAndThenAskedAgain() {
        let (dialog, log) = Self.dialog(Self.context(.password))
        dialog.receive(Self.ask("ann@server's password: "))
        dialog.receive(Self.ask("(ann@server) Password: "))
        dialog.receive(Self.ask("ann@server's password: "))
        #expect(log.asked == ["password false", "password true", "password true"])
        dialog.receive(Self.ask("ann@server's password: "))
        #expect(log.refused.map(\.code) == [.authenticationFailed])
    }

    /// A jump host is reached by another ssh, and text from a server does not know the mark
    @Test func nobodyElseGetsThePassword() {
        let (dialog, log) = Self.dialog(Self.context(.password))
        dialog.receive(Self.ask("ann@jump's password: ", pid: 8))
        #expect(log.replies == ["-"])
        dialog.receive(Self.ask("ann@server's password: ", mark: "GUESS"))
        #expect(log.asked.isEmpty && log.replies.count == 1)
    }

    @Test func eachPromptGetsOnlyWhatItAsksFor() {
        func request(_ prompt: String, _ authentication: SSHContext.Authentication?) -> SSHDialog.Request {
            SSHDialog.request(prompt, Self.context(authentication))
        }
        #expect(request("Enter passphrase for key '/k/id': ", .key) == .secret(.keyPassphrase))
        #expect(request("Enter passphrase for key '/home/other': ", .key) == .skip)
        #expect(request("Enter passphrase for key '/k/id': ", .password) == .skip)
        #expect(request("ann@server's password: ", .agent) == .skip)
        #expect(request("Enter PIN for 'token': ", .password) == .skip)
        #expect(request("(ann@server) Verification code: ", .password) == ServerPrompt("Verification code:").map(SSHDialog.Request.code))
        guard case .refuse = request("(ann@server) New password: ", .password) else { Issue.record("a new password"); return }
    }

    @Test func aTrustedKeyIsGivenForItsHostOnly() throws {
        let key = try #require(HostKey(host: "[server]:22", type: "ssh-ed25519", base64: Self.key))
        let (dialog, log) = Self.dialog(Self.context(nil, approved: [key.host: key]))
        dialog.receive(Data("MARK key 7 HOSTNAME [server]:22 ssh-ed25519 \(Self.key)\nMARK key 7 HOSTNAME other ssh-ed25519 \(Self.key)\n".utf8))
        #expect(log.replies == ["+[server]:22 ssh-ed25519 \(Self.key)", "+"])
    }

    @Test func aKeyThatIsMoreThanOneWordIsNoKey() {
        #expect(HostKey(host: "a b", type: "ssh-rsa", base64: Self.key) == nil)
        #expect(HostKey(host: "*", type: "ssh-rsa", base64: Self.key) == nil)
        #expect(HostKey(host: "a,b", type: "ssh-rsa", base64: Self.key) == nil)
        #expect(HostKey(host: "a", type: "ssh-rsa\n", base64: Self.key) == nil)
        #expect(HostKey(host: "a", type: "NONE", base64: "NONE!") == nil)
    }

    @Test func theLastWordsOfSSHBecomeAnError() throws {
        let key = try #require(HostKey(host: "h", type: "ssh-ed25519", base64: Self.key))
        func code(_ text: String) -> FileSystemError.Code? { (SSHDialog.reason(text, lastKey: SeenKey(key: key, isOwn: true)) as? FileSystemError)?.code }
        #expect(code("ann@h: Permission denied (publickey,password).") == .authenticationFailed)
        #expect(code("ssh: Could not resolve hostname h: nodename nor servname provided, or not known") == .offline)
        #expect(code("ssh: connect to host h port 22: Connection refused") == .offline)
        #expect(code("ssh: connect to host h port 22: Operation timed out") == .timedOut)
        #expect(code("kex_exchange_identification: read: Connection reset by peer") == .interrupted)
        #expect(code("subsystem request failed on channel 0") == .unsupported)
        #expect(code("/c line 1: Bad configuration option: x") == .serverFailure)
        let unknown = "No ED25519 host key is known for h and you have requested strict checking.\nHost key verification failed."
        #expect((SSHDialog.reason(unknown, lastKey: SeenKey(key: key, isOwn: true)) as? UnknownHostKey)?.seen.key == key)
        // A changed key never leads to a question, whatever else was said
        let changed = "@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @\nOffending RSA key in /Users/a b/.ssh/known_hosts:12\nHost key for [h]:2222 has changed and you have requested strict checking.\n"
        let found = try #require(SSHDialog.reason(changed + unknown, lastKey: SeenKey(key: key, isOwn: true)) as? ChangedHostKey)
        #expect(found.host == "[h]:2222")
        #expect(found.records == [.init(type: "RSA", file: "/Users/a b/.ssh/known_hosts", line: 12)])
        #expect((SSHDialog.reason(changed, lastKey: nil) as? FileSystemError)?.code == .untrustedServer)
    }

    @Test func aCodeIsAskedWithTheServersWordsAndCountsAsWrongWhenAskedAgain() {
        let (dialog, log) = Self.dialog(Self.context(.password))
        dialog.receive(Self.ask("(ann@server) Verification\ncode: "))
        dialog.receive(Self.ask("(ann@server) Verification\ncode: "))
        dialog.receive(Self.ask("(ann@server) Token: "))
        #expect(log.asked == ["oneTimeCode false Verification code:", "oneTimeCode true Verification code:", "oneTimeCode false Token:"])
        dialog.receive(Self.ask("(ann@server) Token: "))
        #expect(log.refused.map(\.code) == [.authenticationFailed])
    }

    @Test func theConnectionsOwnServerGoesByItsNameThere() throws {
        let key = try #require(HostKey(host: "[10.0.0.1]:2222", type: "ssh-ed25519", base64: Self.key))
        #expect(key.identity(of: ("work", 22)).host == "work" && key.identity(of: ("work", 22)).port == 22)
        #expect(key.identity(of: nil).host == "10.0.0.1" && key.identity(of: nil).port == 2222)
        let log = Log()
        let dialog = SSHDialog(Self.context(nil), pid: 7, reply: { log.replies.append($0) }, ask: { _, _, _ in }, refuse: { _ in })
        let unknown = "No ED25519 host key is known for h and you have requested strict checking.\n"
        for (pid, isOwn) in [(7, true), (8, false)] {
            dialog.receive(Data("MARK key \(pid) HOSTNAME h ssh-ed25519 \(Self.key)\n\(unknown)".utf8))
            #expect((dialog.reason() as? UnknownHostKey)?.seen.isOwn == isOwn)
        }
    }

    @Test func theTypesOnRecordAreAskedForFirst() {
        #expect(SSHCommand.preferredKeys([]).isEmpty)
        #expect(SSHCommand.preferredKeys(["-oProxyCommand=x", "new-type"]).isEmpty, "only names ssh knows")
        #expect(SSHCommand.preferredKeys(["ssh-rsa", "ssh-ed25519"]) == ["-o", "HostKeyAlgorithms=^rsa-sha2-512,rsa-sha2-256,ssh-ed25519"])
    }
}

// MARK: - A private sshd

/// sshd of macOS, run by the user who runs the tests, for him alone, with keys made for this one test. Remote Login stays as it is.
private final class PrivateServer: @unchecked Sendable {
    let folder: URL
    let port: Int
    private let process = Process()

    /// nil where it cannot run
    static func start() async throws -> PrivateServer? {
        for _ in 0..<5 {
            let server = try PrivateServer()
            if try await server.isUp() { return server }
        }
        return nil
    }

    private init() throws {
        folder = try FaultFixture.tempDir("nspace-sshd")
        port = Int.random(in: 20_000...45_000)
        try Self.makeKey(folder.appendingPathComponent("host"), passphrase: "")
        try Self.makeKey(folder.appendingPathComponent("id"), passphrase: "open sesame")
        try FileManager.default.copyItem(at: folder.appendingPathComponent("id.pub"), to: folder.appendingPathComponent("authorized"))
        try Data().write(to: folder.appendingPathComponent("known"))
        try """
        Port \(port)
        ListenAddress 127.0.0.1
        HostKey \(folder.path)/host
        AuthorizedKeysFile \(folder.path)/authorized
        StrictModes no
        PidFile none
        UsePAM no
        KbdInteractiveAuthentication no
        AllowTcpForwarding yes
        Subsystem sftp \(serverPath)
        """.write(to: folder.appendingPathComponent("sshd_config"), atomically: true, encoding: .utf8)
        // Nothing of the user's own: no key, no agent, no known host
        try """
        UserKnownHostsFile \(folder.path)/known
        GlobalKnownHostsFile /dev/null
        IdentityAgent none
        Host inner
          HostName 127.0.0.1
          Port \(port)
          HostKeyAlias inner
          ProxyJump localhost:\(port)
        Match all
          IdentityFile \(folder.path)/open
          IdentitiesOnly yes
          StrictHostKeyChecking no
          LocalForward 127.0.0.1:1 127.0.0.1:1
          RemoteCommand /usr/bin/false
        """.write(to: folder.appendingPathComponent("ssh_config"), atomically: true, encoding: .utf8)
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        process.arguments = ["-D", "-e", "-f", folder.appendingPathComponent("sshd_config").path]
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
    }

    deinit {
        if process.isRunning { process.terminate() }
        FaultFixture.remove(folder)
    }

    static func makeKey(_ file: URL, passphrase: String) throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        tool.arguments = ["-q", "-t", "ed25519", "-C", "nspace test", "-N", passphrase, "-f", file.path]
        try tool.run()
        tool.waitUntilExit()
        try #require(tool.terminationStatus == 0)
    }

    private func isUp() async throws -> Bool {
        for _ in 0..<200 {
            guard process.isRunning else { return false }
            let probe = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(probe) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
            let isOpen = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
            }
            if isOpen { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    func text(_ name: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

    func files(_ credentials: Credentials, _ trust: Trust, host: String = "127.0.0.1", port: Int? = nil,
               _ options: [String: String]? = nil) -> SFTPFileSystem {
        let key = ["authentication": "key", "identityPath": folder.appendingPathComponent("id").path]
        let profile = ConnectionProfile(name: "test", kind: "sftp", host: host, port: host == "inner" ? nil : port ?? self.port,
                                        user: NSUserName(), options: options ?? key)
        let tool = SSHTool(configurationFiles: [folder.appendingPathComponent("ssh_config").path])
        return SFTPFileSystem(profile: profile, credentials: credentials, trust: trust, settings: SFTPSettings(route: .ssh(tool)))
    }

    func hostKeyLine(_ name: String = "host", for host: String? = nil) throws -> String {
        "\(host ?? "[127.0.0.1]:\(port)") " + (try text("\(name).pub").split(separator: " ").prefix(2).joined(separator: " ")) + "\n"
    }
}

/// Leaves out what cannot run here, and says so
private func withPrivateServer(_ body: (PrivateServer) async throws -> Void) async throws {
    guard let server = try await PrivateServer.start() else {
        print("skipped: sshd does not run here as this user")
        return
    }
    try await body(server)
}

@Suite(.serialized, .timeLimit(.minutes(5))) struct SSHEndToEndTests {
    private static let passphrase = Secret("open sesame")

    @Test func aNewServerIsAcceptedOnceAndTheKeyIsUnlocked() async throws {
        try await withPrivateServer { server in
            let credentials = Credentials(Secret("wrong"), Self.passphrase, Self.passphrase), trust = Trust(true)
            let files = server.files(credentials, trust)
            let folder = try files.location(server.folder)
            let writer = try await files.write(folder.child("hello"), options: WriteOptions())
            try await writer.write(pattern(300_000))
            #expect(try await writer.commit().size == 300_000)
            #expect(try Data(contentsOf: server.folder.appendingPathComponent("hello")) == pattern(300_000))

            let asked = await trust.asked
            let line = try server.hostKeyLine().split(whereSeparator: \.isWhitespace)
            let key = try #require(Data(base64Encoded: String(line[2])))
            #expect(asked == [ServerIdentity(kind: .sshHostKey, host: "127.0.0.1", port: server.port, label: "ssh-ed25519",
                                             sha256: Data(SHA256.hash(data: key)))])
            #expect(await credentials.asked.map(\.kind) == [.keyPassphrase, .keyPassphrase])
            #expect(await credentials.asked.map(\.rejected) == [false, true])

            // Connecting again asks for the passphrase, not about the server
            await files.disconnect()
            _ = try await files.stat(folder)
            #expect(await trust.asked.count == 1)
            #expect(try server.text("known").isEmpty, "NSpace never writes the user's known_hosts")
            await files.disconnect()
        }
    }

    @Test func aServerTheUserDoesNotTrustGetsNoSecret() async throws {
        try await withPrivateServer { server in
            let credentials = Credentials(Self.passphrase), files = server.files(credentials, Trust(false))
            #expect(await failure { _ = try await files.stat(files.root) }?.code == .untrustedServer)
            #expect(await credentials.asked.isEmpty)
        }
    }

    @Test func aKnownServerIsNotAskedAboutAndAChangedOneIsRefused() async throws {
        try await withPrivateServer { server in
            let known = server.folder.appendingPathComponent("known")
            try server.hostKeyLine().write(to: known, atomically: true, encoding: .utf8)
            let trust = Trust(true), files = server.files(Credentials(Self.passphrase), trust)
            _ = try await files.stat(files.root)
            await files.disconnect()

            try PrivateServer.makeKey(server.folder.appendingPathComponent("other"), passphrase: "")
            try server.hostKeyLine("other").write(to: known, atomically: true, encoding: .utf8)
            let credentials = Credentials(Self.passphrase), again = server.files(credentials, trust)
            let error = await failure { _ = try await again.stat(again.root) }
            #expect(error?.code == .untrustedServer)
            #expect(error?.detail?.contains("known_hosts") == true)
            #expect(await trust.asked.isEmpty)
            let conflict = try #require(await trust.conflicts.first)
            #expect(conflict.records == [.init(type: "ED25519", file: known.path, line: 1)])
            #expect(conflict.recordedHost == "[127.0.0.1]:\(server.port)")
            let shown = try #require(Data(base64Encoded: String(try server.hostKeyLine().split(whereSeparator: \.isWhitespace)[2])))
            #expect(conflict.identity.sha256 == Data(SHA256.hash(data: shown)), "the key it shows now")
            #expect(await credentials.asked.isEmpty)
        }
    }

    @Test func refusalsAndDeclinesAreToldApart() async throws {
        try await withPrivateServer { server in
            try server.hostKeyLine().write(to: server.folder.appendingPathComponent("known"), atomically: true, encoding: .utf8)
            let wrong = Credentials(Secret("a"), Secret("b"), Secret("c"), Secret("d"))
            // This sshd cannot check passwords, so each one is wrong
            let refused = server.files(wrong, Trust(false), ["authentication": "password"])
            #expect(await failure { _ = try await refused.stat(refused.root) }?.code == .authenticationFailed)
            #expect(await wrong.asked.map(\.rejected) == [false, true, true])
            let declined = server.files(Credentials(nil), Trust(false), ["authentication": "password"])
            #expect(await failure { _ = try await declined.stat(declined.root) }?.code == .authenticationRequired)
            let noKey = server.files(Credentials(), Trust(false), ["authentication": "agent"])
            #expect(await failure { _ = try await noKey.stat(noKey.root) }?.code == .authenticationFailed)
            let nobody = server.files(Credentials(), Trust(false), port: 1)
            #expect(await failure { _ = try await nobody.stat(nobody.root) }?.code == .offline)
        }
    }

    /// The first ssh starts a second one for the jump host. Our settings reach both, and the passphrase only the first.
    @Test func aJumpHostIsCheckedToo() async throws {
        try await withPrivateServer { server in
            try PrivateServer.makeKey(server.folder.appendingPathComponent("open"), passphrase: "")
            let both = try server.text("id.pub") + server.text("open.pub")
            try both.write(to: server.folder.appendingPathComponent("authorized"), atomically: true, encoding: .utf8)
            let trust = Trust(true), credentials = Credentials(Self.passphrase)
            let files = server.files(credentials, trust, host: "inner")
            #expect(try await files.stat(files.location(server.folder)).kind == .folder)
            #expect(await trust.asked.map(\.host) == ["localhost", "inner"])
            #expect(await credentials.asked.count == 1)
            #expect(try server.text("known").isEmpty)
            let session = try await files.connector.session()
            let pid = try #require(session.processID)
            await files.disconnect()
            #expect(await eventually { killpg(pid, 0) != 0 }, "the ssh to the jump host ends as well")
        }
    }

    /// ssh takes our preference, with a type the server has and with one it does not have
    @Test(arguments: [["ssh-ed25519"], ["ssh-rsa"]]) func aServerIsReachedWithTheTypesOnRecord(_ types: [String]) async throws {
        try await withPrivateServer { server in
            let trust = Trust(true, types: types), files = server.files(Credentials(Self.passphrase), trust)
            _ = try await files.stat(files.root)
            #expect(await trust.asked.map(\.label) == ["ssh-ed25519"])
            await files.disconnect()
        }
    }

    @Test func noFileOfAConnectionStays() async throws {
        try await withPrivateServer { server in
            func ours() throws -> Set<String> {
                Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("nspace-ssh-") })
            }
            let before = try ours()
            let files = server.files(Credentials(Self.passphrase), Trust(true))
            _ = try await files.stat(files.root)
            #expect(try await eventually { try ours().subtracting(before).isEmpty })
            await files.disconnect()
        }
    }
}
