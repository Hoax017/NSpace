import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import SFTP

// What the tests share. No test reaches a real host or reads the user's ~/.ssh: the server is macOS's own sftp-server on a
// socket, a script on the loopback address, or a private sshd on it.

let serverPath = "/usr/libexec/sftp-server"

/// Answers from a list, and remembers the questions
actor Credentials: CredentialSource {
    private var answers: [Secret?]
    private(set) var asked: [(kind: CredentialKind, rejected: Bool)] = []
    private(set) var prompts: [String] = []

    init(_ answers: Secret?...) { self.answers = answers }

    func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret? {
        asked.append((kind, rejected))
        if let prompt { prompts.append(prompt.text) }
        return answers.isEmpty ? nil : answers.removeFirst()
    }

    func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {}
}

actor Trust: ServerTrust {
    private let answer: Bool
    private let types: [String]
    private(set) var asked: [ServerIdentity] = []
    private(set) var conflicts: [HostKeyConflict] = []

    init(_ answer: Bool, types: [String] = []) {
        self.answer = answer
        self.types = types
    }

    func hostKeyTypes(host: String, port: Int) async -> [String] { types }
    func report(_ conflict: HostKeyConflict, for connection: ConnectionID) async { conflicts.append(conflict) }

    func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool {
        asked.append(identity)
        return answer
    }
}

/// A provider without ssh in between
func fileSystem(_ program: String, _ arguments: [String] = [], silenceLimit: Duration = .seconds(60), connectLimit: Duration = .seconds(60),
                pageSize: Int = 1000) -> SFTPFileSystem {
    SFTPFileSystem(profile: ConnectionProfile(name: "test", kind: "sftp", host: "test.invalid"), credentials: Credentials(), trust: Trust(false),
                   settings: SFTPSettings(route: .program(program, arguments: arguments), connectLimit: connectLimit,
                                          silenceLimit: silenceLimit, pageSize: pageSize))
}

extension SFTPFileSystem {
    var root: FileLocation { .remote(RemoteLocation(connection: connection)) }

    func location(_ url: URL) throws -> FileLocation { try root.appending(url.path) }
}

extension FileLocation {
    func appending(_ path: String) throws -> FileLocation { try path.split(separator: "/").reduce(self) { try $0.child(String($1)) } }

    func child(_ name: String) throws -> FileLocation { .remote(try #require(remote).appending(try #require(RemoteName(name)))) }
}

/// A folder on this Mac, seen through a real sftp-server
struct RealServer {
    let files: SFTPFileSystem
    let folder: URL
    let place: FileLocation

    static func run(_ arguments: [String] = [], pageSize: Int = 1000, _ body: (RealServer) async throws -> Void) async throws {
        let folder = try FaultFixture.tempDir("nspace-sftp")
        defer { FaultFixture.remove(folder) }
        let files = fileSystem(serverPath, arguments, pageSize: pageSize)
        try await body(RealServer(files: files, folder: folder, place: try files.location(folder)))
        await files.disconnect()
    }

    func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    func at(_ name: String) throws -> FileLocation { try place.child(name) }
    var names: [String] { get throws { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() } }

    @discardableResult
    func save(_ data: Data, to name: String, _ disposition: WriteDisposition = .createNew) async throws -> FileEntry {
        let writer = try await files.write(at(name), options: WriteOptions(disposition: disposition, size: Int64(data.count)))
        try await writer.write(data)
        return try await writer.commit()
    }
}

func readAll(_ reader: any FileReader, by count: Int = 100_000) async throws -> Data {
    var data = Data()
    while let part = try await reader.read(upTo: count) { data += part }
    await reader.close()
    return data
}

func failure(_ body: () async throws -> Void) async -> FileSystemError? {
    do { try await body() } catch { return error as? FileSystemError }
    return nil
}

func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

/// Predictable, and different everywhere
func pattern(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8 &+ $0 >> 16) }) }
