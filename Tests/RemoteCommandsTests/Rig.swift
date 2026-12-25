import Foundation
import NSpaceContracts
import NSpaceSSH
import NSpaceTestSupport
import Testing
@testable import RemoteCommands

// What the tests share. No test reaches a real host or reads the user's ~/.ssh: "ssh" is a small script that hands the line to a
// shell of this Mac, as sshd would, or the real one, to a private sshd on the loopback address.

let connection = ConnectionID()

func place(_ path: String) throws -> FileLocation {
    .remote(try path.split(separator: "/").reduce(RemoteLocation(connection: connection)) { $0.appending(try #require(RemoteName(String($1)))) })
}

func place(_ url: URL) throws -> FileLocation { try place(url.path) }

/// An item with any bytes as its name, as the SFTP pod makes them
func item(_ name: Data, in folder: FileLocation) throws -> FileLocation {
    let component = try #require(ServerName.component(name))
    let parent = try #require(folder.remote)
    return .remote(RemoteLocation(connection: parent.connection, components: parent.components + [component]))
}

struct NoCredentials: CredentialSource {
    func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret? { nil }
    func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {}
}

actor Trust: ServerTrust {
    private let answer: Bool
    private(set) var asked = 0
    init(_ answer: Bool) { self.answer = answer }
    func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool {
        asked += 1
        return answer
    }
}

/// A folder, and an ssh that is a script in it: `$line` is what the server was asked to run
struct Bench {
    let folder: URL
    let ssh: URL
    var limit: Duration = .seconds(60)

    static func run(_ script: String, limit: Duration = .seconds(60), _ body: (Bench) async throws -> Void) async throws {
        let folder = try FaultFixture.tempDir("nspace-command")
        defer { FaultFixture.remove(folder) }
        let ssh = folder.appendingPathComponent("ssh")
        try Data("#!/bin/sh\nfor line; do :; done\n\(script)\n".utf8).write(to: ssh)
        chmod(ssh.path, 0o755)
        try await body(Bench(folder: folder, ssh: ssh, limit: limit))
    }

    /// With this login shell on the server
    static func shell(_ path: String, _ body: (Bench) async throws -> Void) async throws { try await run("exec \(path) -c \"$line\"", body) }

    var runner: CommandRunner {
        CommandRunner(profile: ConnectionProfile(id: connection, name: "test", kind: "sftp", host: "test.invalid"), credentials: NoCredentials(), trust: Trust(false),
                      settings: CommandSettings(tool: SSHTool(executable: ssh.path, configurationFiles: []), connectLimit: limit))
    }

    func start(_ text: String, items: [FileLocation] = [], in place: FileLocation? = nil) throws -> CommandRun {
        runner.start(try RemoteCommand(text, in: place ?? RemoteCommandsTests.place(folder), items: items))
    }

    func result(_ text: String, items: [FileLocation] = [], in place: FileLocation? = nil) async throws -> Result {
        await Result(try start(text, items: items, in: place))
    }
}

/// All a run said, once it is over
struct Result {
    var output = "", errors = ""
    var phases: [CommandPhase] = []
    var outcome: CommandOutcome?

    init(_ run: CommandRun) async {
        for await phase in run.phases {
            phases.append(phase)
            if case .finished(let outcome) = phase { self.outcome = outcome }
        }
        for piece in run.output.take().added {
            if piece.stream == .output { output += piece.text } else { errors += piece.text }
        }
    }
}

/// Waits for a run to begin, or to end before that
func isRunning(_ run: CommandRun) async -> Bool {
    for await phase in run.phases where phase != .connecting { return phase == .running }
    return false
}

func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

func bytes(_ text: String) -> Data { Data(text.utf8) }

/// Names that would run something, end something or mean something, if a shell ever read them
let hostileNames: [Data] = [
    "plain", "two words", " lead", "trail ", "-rf", "--", "-", "$(touch pwned)", "`touch pwned`", "; touch pwned", "& touch pwned &", "| touch pwned",
    "a'b", "'", "''", "'; touch pwned; '", "\"", "a\"b$(touch pwned)\"", "\\", "\\'", "a\\", "new\nline", "\n", "\n\n", "end\n", "touch pwned\n", "\r", "\t",
    "*", "?", "[a-z]", "{a,b}", "~", "~root", "$HOME", "${IFS}", "$$", "!!", "!x", "#x", "=ls", ">pwned", "<x", "(x)", "%s%n", "\u{1B}[31m", "\u{7F}",
    "é", "e\u{301}", "\u{202E}gpj", "日本語", "👩‍👩‍👧",
].map(bytes) + [
    Data([0xFF]), Data([0xFF, 0x27, 0xFE]), Data([0xC3]), Data([0xC3, 0x27]), Data([0x81, 0x27, 0x3B]), Data([0x81]), Data([0xE2, 0x82]), Data([0x01, 0x02, 0x7F, 0x80]),
    Data([UInt8](1...255).filter { $0 != 0x2F }),
]

let scriptShells = ["/bin/sh", "/bin/dash", "/bin/zsh", "/bin/bash", "/bin/ksh"]
