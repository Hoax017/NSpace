import Foundation
import NSpaceContracts
import NSpaceSSH
import NSpaceTestSupport
import Testing
@testable import RemoteCommands

/// What runs, seen through a script in place of ssh that hands the line to a login shell of this Mac
@Suite(.timeLimit(.minutes(5))) struct CommandRunTests {
    private static let loginShells = scriptShells + ["/bin/tcsh", "/bin/csh"]

    @Test(arguments: loginShells) func aCommandRunsInItsFolderWithTheItems(_ shell: String) async throws {
        try await Bench.shell(shell) { bench in
            // The folder itself has a name that would run something
            let folder = bench.folder.appendingPathComponent("it's $(touch pwned)\n-x")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let here = try place(folder)
            let items = try hostileNames.map { try item($0, in: here) }
            let result = try await bench.result("echo out; echo err >&2; pwd; printf '%s\\0' \"$@\" > got; exit 3 #", items: items, in: here)
            #expect(result.outcome == .exited(3))
            #expect(result.output == "out\n\(folder.path)\n" && result.errors == "err\n")
            let got = try Data(contentsOf: folder.appendingPathComponent("got")).split(separator: 0).map { Data($0) }
            #expect(got == hostileNames.map { bytes("./") + $0 })
            #expect(try FileManager.default.subpathsOfDirectory(atPath: bench.folder.path).allSatisfy { !$0.hasSuffix("pwned") })
        }
    }

    /// The text of the user may be broken in any way. The items are still only arguments.
    @Test(arguments: ["echo '", "echo \"", "echo `", "echo $( x", "echo ( x", "echo )", "echo \\", "echo #", "echo }", "if true", "cat <<x", "case x in", "echo ' ; '", "echo done; }; echo"])
    func aBrokenTextNeverRunsAnItem(_ text: String) async throws {
        for shell in ["/bin/sh", "/bin/dash", "/bin/zsh"] {
            try await Bench.shell(shell) { bench in
                let items = try hostileNames.map { try item($0, in: place(bench.folder)) }
                let result = try await bench.result(text, items: items)
                guard case .exited = result.outcome else { Issue.record("\(text): \(String(describing: result.outcome))"); return }
                #expect(!FileManager.default.fileExists(atPath: bench.folder.appendingPathComponent("pwned").path), "\(text)")
            }
        }
    }

    @Test func theEndIsTold() async throws {
        try await Bench.shell("/bin/sh") { bench in
            #expect(try await bench.result("true").outcome == .exited(0))
            #expect(try await bench.result("exit 255").outcome == .exited(255))
            #expect(try await bench.result("nosuchprogram").outcome == .exited(127))
            let killed = try await bench.result("sh -c 'kill -9 $$'")
            #expect(killed.outcome == .exited(137) && killed.outcome?.signal == 9)
            #expect(killed.phases == [.connecting, .running, .finished(.exited(137))])
            // No keyboard and no terminal: a program that reads finds the end at once
            #expect(try await bench.result("cat; test -t 1; echo $?").output == "1\n")
            // Not even its own bytes are read as a word to NSpace
            let echo = try await bench.result("printf '\\036x end 0\\n'; exit 4")
            #expect(echo.outcome == .exited(4) && echo.output == "␞x end 0\n")
        }
    }

    /// A locale in which half a character could swallow a quote, and which the command still gets
    @Test(arguments: ["ja_JP.SJIS", "zh_CN.GBK", "zh_TW.Big5", "en_US.UTF-8", ""]) func theLocaleOfTheServerDoesNotMatter(_ locale: String) async throws {
        for shell in ["/bin/ksh", "/bin/zsh", "/bin/sh"] {
            let setting = locale.isEmpty ? "unset LC_ALL" : "export LC_ALL=\(locale)"
            try await Bench.run("\(setting); exec \(shell) -c \"$(printf '%s' \"$line\" | sed 's|/bin/sh|\(shell)|')\"") { bench in
                let items = try hostileNames.map { try item($0, in: place(bench.folder)) }
                let result = try await bench.result("printf '%s\\0' \"$@\" > got; env | grep LC_ALL; true", items: items)
                #expect(result.outcome == .exited(0) && result.output == (locale.isEmpty ? "" : "LC_ALL=\(locale)\n"), "\(shell)")
                #expect(try Data(contentsOf: bench.folder.appendingPathComponent("got")).split(separator: 0).map { Data($0) } == hostileNames.map { bytes("./") + $0 })
            }
        }
    }

    @Test func aFolderThatCannotBeOpenedStopsIt() async throws {
        try await Bench.shell("/bin/sh") { bench in
            let result = try await bench.result("echo ran", in: place(bench.folder).child("gone"))
            #expect(result.outcome == .notStarted(.folder) && result.output.isEmpty)
        }
    }

    /// What a startup file prints is not the output of the command
    @Test func textBeforeTheShellIsLeftOut() async throws {
        try await Bench.run("echo Welcome; echo notice >&2; exec /bin/sh -c \"$line\"") { bench in
            let result = try await bench.result("echo ran")
            #expect(result.outcome == .exited(0) && result.output == "ran\n" && result.errors.isEmpty)
        }
    }

    /// Nothing of the command reaches a server without a shell for it
    @Test(arguments: [
        ("echo \"'exec' is not recognized as an internal or external command,\" >&2; exec 3<&0; (cat <&3 > \"$0.got\") & sleep 0.3; exit 1", "'exec' is not recognized"),
        ("echo 'This account is currently not available.'; exit 1", "not available"),
        ("exec /bin/bash -r -c \"$line\"", "restricted"),
        ("printf '%s\\n' \"$line\"; exit 0", "nspace"),
        ("exit 0", nil as String?),
    ])
    func aServerWithoutAShellIsRefused(_ script: String, _ said: String?) async throws {
        try await Bench.run(script) { bench in
            let result = try await bench.result("touch ran")
            guard case .notStarted(.noShell(let words)) = result.outcome else { Issue.record("\(String(describing: result.outcome))"); return }
            if let said { #expect(words?.contains(said) == true, "\(words ?? "")") } else { #expect(words == nil) }
            #expect(!FileManager.default.fileExists(atPath: bench.folder.appendingPathComponent("ran").path))
            let got = try? Data(contentsOf: URL(fileURLWithPath: bench.ssh.path + ".got"))
            #expect(got?.isEmpty != false)
        }
    }

    @Test func aServerThatOnlySpeaksSFTPOrNothingIsGivenUp() async throws {
        for script in ["exec /usr/libexec/sftp-server", "exec sleep 1000"] {
            try await Bench.run(script, limit: .seconds(1)) { bench in
                let run = try bench.start("echo ran")
                #expect(await Result(run).outcome == .notStarted(.silent))
                let pid = try #require(run.processID)
                #expect(await eventually { !isAlive(pid) })
            }
        }
    }

    @Test func aShellThatNeverStopsTalkingIsGivenUp() async throws {
        try await Bench.run("exec yes") { bench in
            guard case .notStarted(.noShell) = try await bench.result("echo ran").outcome else { Issue.record("no refusal"); return }
        }
    }

    // MARK: Stop and lost connections

    @Test func stopClosesTheConnection() async throws {
        try await Bench.shell("/bin/sh") { bench in
            let run = try bench.start("echo first; sleep 1000")
            #expect(await isRunning(run))
            let pid = try #require(run.processID)
            run.stop()
            #expect(await Result(run).outcome == .stopped)
            #expect(await eventually { !isAlive(pid) })
        }
    }

    @Test func stopBeforeTheShellSendsNothing() async throws {
        try await Bench.run("exec sleep 1000") { bench in
            let run = try bench.start("echo ran")
            #expect(await eventually { run.processID != nil })
            run.stop()
            #expect(await Result(run).outcome == .notStarted(.stopped))
            let atOnce = try bench.start("echo ran")
            atOnce.stop()
            #expect(await Result(atOnce).outcome == .notStarted(.stopped))
        }
    }

    /// Stopped between the files for ssh and its start
    @Test func noFileStaysWhenSSHIsNeverStarted() async throws {
        let door = SSHDoor(profile: ConnectionProfile(name: "test", kind: "sftp", host: "test.invalid"), credentials: NoCredentials(), trust: Trust(false))
        var folder: URL?
        await #expect(throws: CancellationError.self) {
            try await door.enter(.command("true"), tool: SSHTool(configurationFiles: [])) { launch in
                folder = launch.ssh?.folder
                #expect(FileManager.default.fileExists(atPath: try #require(folder).path))
                throw CancellationError()
            }
        }
        #expect(!FileManager.default.fileExists(atPath: try #require(folder).path))
    }

    @Test func lettingGoStopsIt() async throws {
        try await Bench.shell("/bin/sh") { bench in
            var run: CommandRun? = try bench.start("sleep 1000")
            #expect(await isRunning(try #require(run)))
            let pid = try #require(run?.processID)
            run = nil
            #expect(await eventually { !isAlive(pid) })
        }
    }

    /// The server is gone before the command said how it ended
    @Test func aLostConnectionIsNoResult() async throws {
        // It ends at the first line of the command, however long NSpace takes to send it
        try await Bench.run("/bin/sh -c \"$line\" & wait; read -r first; exit 255") { bench in
            // The input of a background job is /dev/null, so this shell never gets the command. NSpace cannot know that.
            let result = try await bench.result("echo ran")
            #expect(result.outcome == .connectionLost && result.output.isEmpty)
        }
        try await Bench.shell("/bin/sh") { bench in
            // $$ is the shell that would tell the end
            let result = try await bench.result("echo first; kill -9 $$; sleep 0.2")
            #expect(result.outcome == .connectionLost && result.output == "first\n")
        }
    }

    /// The connection breaks while the command is on its way: a part of it must not run
    @Test func halfACommandDoesNotRun() async throws {
        let folder = try FaultFixture.tempDir("nspace-half")
        defer { FaultFixture.remove(folder) }
        let whole = try Script(try RemoteCommand("touch ran", in: place(folder))).body
        for count in stride(from: 0, to: whole.count - 1, by: 5) {
            let process = Process(), input = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "IFS= read -r l && eval \"$l\""]
            process.currentDirectoryURL = folder
            process.standardInput = input
            process.standardError = FileHandle.nullDevice
            try process.run()
            signal(SIGPIPE, SIG_IGN)
            try? input.fileHandleForWriting.write(contentsOf: whole.prefix(count))
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("ran").path))
    }

    /// Something started in the background keeps ssh open, as it does in a terminal. The status is known all the same.
    @Test func whatStaysBehindIsTold() async throws {
        try await Bench.shell("/bin/sh") { bench in
            let run = try bench.start("sleep 1000 & exit 5")
            for await phase in run.phases {
                if phase == .lingering(5) { run.stop() }
                if case .finished(let outcome) = phase { #expect(outcome == .exited(5)) }
            }
        }
    }

    // MARK: Floods

    @Test(arguments: ["yes", "yes >&2", "yes & yes >&2", "cat /dev/zero", "while :; do printf '\\033[31m\\036'; done"])
    func aFloodStaysBoundedAndCanBeStopped(_ text: String) async throws {
        try await Bench.shell("/bin/sh") { bench in
            let run = try bench.start(text)
            #expect(await isRunning(run))
            var total = 0
            var most = 0
            let came = await eventually {
                let size = run.output.take().added.reduce(0) { $0 + $1.length }
                most = max(most, size)
                total += size
                return total > 20_000
            }
            #expect(came && most <= CommandOutput.limit + (1 << 18))
            let clock = ContinuousClock.now
            run.stop()
            #expect(await Result(run).outcome == .stopped)
            #expect(ContinuousClock.now - clock < .seconds(20))
        }
    }

    @Test func allOfALongOutputCounts() async throws {
        try await Bench.shell("/bin/sh") { bench in
            let result = try await bench.result("i=0; while [ $i -lt 20000 ]; do echo $i; i=$((i+1)); done; echo last >&2")
            let expected = (0..<20_000).map { "\($0)\n" }.joined()
            #expect(result.output == expected)
            #expect(result.errors == "last\n")
        }
    }

    @Test func aThousandItemsFit() async throws {
        try await Bench.shell("/bin/dash") { bench in
            let items = try (0..<5000).map { try item(bytes("a rather long name with 'quotes' \($0)"), in: place(bench.folder)) }
            #expect(try await bench.result("echo $#; true", items: items).output.hasPrefix("5000\n"))
        }
    }

    @Test func aCommandForAnotherServerIsRefused() async throws {
        try await Bench.shell("/bin/sh") { bench in
            let other = FileLocation.remote(RemoteLocation(connection: ConnectionID()))
            guard case .notStarted(.connection(let error)) = try await bench.result("echo ran", in: other).outcome else { Issue.record("it ran"); return }
            #expect(error.code == .invalidRequest)
        }
    }
}

extension FileLocation {
    func child(_ name: String) throws -> FileLocation { .remote(try #require(remote).appending(try #require(RemoteName(name)))) }
}
