import Foundation
import NSpaceContracts
import NSpaceSSH
import NSpaceTestSupport
import Testing
@testable import RemoteCommands

// The real ssh, to a private sshd on the loopback address

/// sshd of macOS, run by the user who runs the tests, for him alone, with keys made for this one test. Remote Login stays as it is.
/// The login shell is that user's own.
private final class PrivateServer: @unchecked Sendable {
    let folder: URL
    let port: Int
    private let process = Process()

    static func start(_ more: String = "") async throws -> PrivateServer? {
        for _ in 0..<5 {
            let server = try PrivateServer(more)
            if try await server.isUp() { return server }
        }
        return nil
    }

    private init(_ more: String) throws {
        folder = try FaultFixture.tempDir("nspace-command-sshd")
        port = Int.random(in: 20_000...45_000)
        for (name, passphrase) in [("host", ""), ("id", "open sesame")] {
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            tool.arguments = ["-q", "-t", "ed25519", "-C", "nspace test", "-N", passphrase, "-f", folder.appendingPathComponent(name).path]
            try tool.run()
            tool.waitUntilExit()
            try #require(tool.terminationStatus == 0)
        }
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
        Subsystem sftp /usr/libexec/sftp-server
        \(more)
        """.write(to: folder.appendingPathComponent("sshd_config"), atomically: true, encoding: .utf8)
        // Nothing of the user's own, and settings that must not count
        try """
        UserKnownHostsFile \(folder.path)/known
        GlobalKnownHostsFile /dev/null
        IdentityAgent none
        StrictHostKeyChecking no
        RemoteCommand /usr/bin/false
        RequestTTY force
        ServerAliveInterval 0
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

    func runner(_ credentials: any CredentialSource, _ trust: Trust, port: Int? = nil, limit: Duration = .seconds(60)) -> CommandRunner {
        let profile = ConnectionProfile(id: connection, name: "test", kind: "sftp", host: "127.0.0.1", port: port ?? self.port, user: NSUserName(),
                                        options: ["authentication": "key", "identityPath": folder.appendingPathComponent("id").path])
        let tool = SSHTool(configurationFiles: [folder.appendingPathComponent("ssh_config").path])
        return CommandRunner(profile: profile, credentials: credentials, trust: trust, settings: CommandSettings(tool: tool, connectLimit: limit))
    }
}

private actor Passphrases: CredentialSource {
    private var answers: [String]
    private(set) var asked: [CredentialKind] = []
    init(_ answers: String...) { self.answers = answers }
    func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret? {
        asked.append(kind)
        return answers.isEmpty ? nil : Secret(answers.removeFirst())
    }
    func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {}
}

private func withServer(_ more: String = "", _ body: (PrivateServer) async throws -> Void) async throws {
    guard let server = try await PrivateServer.start(more) else {
        print("skipped: sshd does not run here as this user")
        return
    }
    try await body(server)
}

@Suite(.serialized, .timeLimit(.minutes(5))) struct CommandServerTests {
    @Test func aCommandRunsOverTheRealSSH() async throws {
        try await withServer { server in
            let trust = Trust(true), credentials = Passphrases("wrong", "open sesame", "open sesame"), runner = server.runner(credentials, trust)
            let here = try place(server.folder), items = try hostileNames.map { try item($0, in: here) }
            let command = try RemoteCommand("echo out; echo err >&2; test -t 1 || echo no terminal; printf '%s\\0' \"$@\" > got; exit 7", in: here, items: items)
            let result = await Result(runner.start(command))
            #expect(result.outcome == .exited(7))
            #expect(result.output == "out\nno terminal\n" && result.errors == "err\n")
            #expect(try Data(contentsOf: server.folder.appendingPathComponent("got")).split(separator: 0).map { Data($0) } == hostileNames.map { bytes("./") + $0 })
            #expect(await trust.asked == 1)
            #expect(await credentials.asked == [.keyPassphrase, .keyPassphrase])
            #expect(try server.text("known").isEmpty, "NSpace never writes the user's known_hosts")

            // Again: a new connection, and no question about the server
            let again = try RemoteCommand("exit 0", in: here)
            #expect(await Result(runner.start(again)).outcome == .exited(0))
            #expect(await trust.asked == 1)
        }
    }

    @Test func aServerTheUserDoesNotTrustGetsNothing() async throws {
        try await withServer { server in
            let credentials = Passphrases("open sesame")
            let run = server.runner(credentials, Trust(false)).start(try RemoteCommand("touch ran", in: place(server.folder)))
            guard case .notStarted(.connection(let error)) = await Result(run).outcome else { Issue.record("it ran"); return }
            #expect(error.code == .untrustedServer)
            #expect(await credentials.asked.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: server.folder.appendingPathComponent("ran").path))
        }
    }

    @Test func failuresToConnectAreNamed() async throws {
        try await withServer { server in
            let command = try RemoteCommand("touch ran", in: place(server.folder))
            func code(_ runner: CommandRunner) async -> FileSystemError.Code? {
                guard case .notStarted(.connection(let error)) = await Result(runner.start(command)).outcome else { return nil }
                return error.code
            }
            #expect(await code(server.runner(Passphrases(), Trust(true))) == .authenticationRequired)
            #expect(await code(server.runner(Passphrases("a", "b", "c", "d"), Trust(true))) == .authenticationFailed)
            #expect(await code(server.runner(Passphrases(), Trust(true), port: 1)) == .offline)
        }
    }

    /// The process on the server that holds the connection dies
    @Test func aConnectionThatBreaksIsNoResult() async throws {
        try await withServer { server in
            let runner = server.runner(Passphrases("open sesame"), Trust(true))
            let result = await Result(runner.start(try RemoteCommand("echo first; sleep 1; kill -9 $PPID; sleep 5; touch after", in: place(server.folder))))
            #expect(result.outcome == .connectionLost)
            #expect(result.output == "first\n")
        }
    }

    @Test func stopEndsTheConnectionAndLeavesNothingHere() async throws {
        try await withServer { server in
            func ours() throws -> Set<String> {
                Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path).filter { $0.hasPrefix("nspace-ssh-") })
            }
            let before = try ours()
            let run = server.runner(Passphrases("open sesame"), Trust(true)).start(try RemoteCommand("echo $$ > pid; sleep 30", in: place(server.folder)))
            #expect(await isRunning(run))
            #expect(try await eventually { try ours().subtracting(before).isEmpty })
            #expect(await eventually { (try? server.text("pid"))?.hasSuffix("\n") == true })
            let pid = try #require(run.processID)
            run.stop()
            #expect(await Result(run).outcome == .stopped)
            #expect(await eventually { !isAlive(pid) })
            // What the console says about Stop is true: the program over there does not end with the connection
            let program = try #require(pid_t(server.text("pid").trimmingCharacters(in: .whitespacesAndNewlines)))
            #expect(isAlive(program))
            // Only what this test started
            let children = Process(), pipe = Pipe()
            children.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            children.arguments = ["-P", String(program)]
            children.standardOutput = pipe
            try children.run()
            children.waitUntilExit()
        }
    }

    @Test func aFloodOverSSHIsStopped() async throws {
        try await withServer { server in
            let run = server.runner(Passphrases("open sesame"), Trust(true)).start(try RemoteCommand("yes", in: place(server.folder)))
            #expect(await isRunning(run))
            #expect(await eventually { run.output.take().isCut })
            run.stop()
            #expect(await Result(run).outcome == .stopped)
        }
    }

    @Test func anAccountForSFTPOnlyIsRefused() async throws {
        // The first is how accounts for SFTP only are made with OpenSSH, which then says so itself
        for rule in ["ForceCommand internal-sftp", "ForceCommand echo 'This service allows sftp connections only.'; exit 1"] {
            try await withServer(rule) { server in
                let run = server.runner(Passphrases("open sesame"), Trust(true)).start(try RemoteCommand("touch ran", in: place(server.folder)))
                #expect(await Result(run).outcome == .notStarted(.noShell("This service allows sftp connections only.")))
                #expect(!FileManager.default.fileExists(atPath: server.folder.appendingPathComponent("ran").path))
            }
        }
        try await withServer("ForceCommand /usr/libexec/sftp-server") { server in
            let run = server.runner(Passphrases("open sesame"), Trust(true), limit: .seconds(3)).start(try RemoteCommand("touch ran", in: place(server.folder)))
            #expect(await Result(run).outcome == .notStarted(.silent))
        }
    }

    /// It takes the connection and says nothing
    @Test func aSilentServerIsGivenUp() async throws {
        try await ScriptedServer.run([.hold("ever")]) { silent in
            try await withServer { server in
                let runner = server.runner(Passphrases(), Trust(true), port: Int(silent.port), limit: .seconds(1))
                let command = try RemoteCommand("touch ran", in: place(server.folder))
                #expect(await Result(runner.start(command)).outcome == .notStarted(.silent))
            }
        }
    }

    /// Bytes this Mac sends show in no list of processes
    @Test func theCommandIsNotInTheArguments() async throws {
        try await withServer { server in
            let run = server.runner(Passphrases("open sesame"), Trust(true)).start(try RemoteCommand("sleep 30 # tellnobody", in: place(server.folder)))
            #expect(await isRunning(run))
            let tool = Process(), pipe = Pipe()
            tool.executableURL = URL(fileURLWithPath: "/bin/ps")
            tool.arguments = ["-axww", "-o", "command="]
            tool.standardOutput = pipe
            try tool.run()
            let list = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(list.contains("exec /bin/sh -c 'echo nspace") && !list.contains("tellnobody"))
            run.stop()
        }
    }
}
