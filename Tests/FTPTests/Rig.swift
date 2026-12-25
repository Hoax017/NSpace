import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import FTP

// What the tests share. No test reaches another computer, reads a Keychain or knows a real password.

/// Answers from a list, and then with the last one. Remembers the questions.
actor Credentials: CredentialSource {
    private var answers: [String?]
    private(set) var asked: [Bool] = []
    init(_ answers: String?...) { self.answers = answers }

    func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret? {
        asked.append(rejected)
        return (answers.count > 1 ? answers.removeFirst() : answers.first ?? nil).map { Secret($0) }
    }

    func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {}
}

actor Trust: ServerTrust {
    private let answer: Bool
    private(set) var identities: [ServerIdentity] = []
    private(set) var clearText = 0
    init(_ answer: Bool = true) { self.answer = answer }

    func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool {
        identities.append(identity)
        return answer
    }

    func allowsClearText(host: String, port: Int, for connection: ConnectionID) async -> Bool {
        clearText += 1
        return answer
    }
}

let quick = FTPPatience(connecting: .seconds(30), silence: .seconds(30), work: .seconds(60), cleaning: .seconds(10), crowd: .seconds(30))

func files(port: Int, _ protection: TinyFTP.Habits.Protection = .none, host: String = "127.0.0.1", user: String? = "me",
           credentials: Credentials = Credentials("secret"), trust: Trust = Trust(), patience: FTPPatience = quick) throws -> FTP {
    let options = protection == .implicit ? ["implicitTLS": "true"] : [:]
    return try FTP(profile: ConnectionProfile(name: "test", kind: protection == .none ? "ftp" : "ftps", host: host, port: port, user: user, options: options),
                   credentials: credentials, trust: trust, patience: patience)
}

extension FTP {
    var root: FileLocation { .remote(RemoteLocation(connection: connection)) }

    @discardableResult
    func save(_ text: String, to file: FileLocation, _ disposition: WriteDisposition = .createNew) async throws -> FileEntry {
        let writer = try await write(file, options: WriteOptions(disposition: disposition))
        do {
            try await writer.write(Data(text.utf8))
            return try await writer.commit()
        } catch {
            try await writer.abort()
            throw error
        }
    }

    func text(_ file: FileLocation, _ range: ByteRange = .all) async throws -> String {
        let reader = try await read(file, range: range, expecting: nil)
        var data = Data()
        do {
            while let part = try await reader.read(upTo: 1 << 16) { data += part }
        } catch {
            await reader.close()
            throw error
        }
        await reader.close()
        return String(decoding: data, as: UTF8.self)
    }
}

extension FileLocation {
    func child(_ name: String) -> FileLocation { .remote(remote!.appending(RemoteName(name)!)) }
}

/// A server and a provider for it
func withServer(_ habits: TinyFTP.Habits = .init(), credentials: Credentials = Credentials("secret"), trust: Trust = Trust(), patience: FTPPatience = quick,
                _ body: (TinyFTP, FTP) async throws -> Void) async throws {
    let server = try TinyFTP(habits)
    defer { server.stop() }
    let files = try files(port: server.port, habits.protection, credentials: credentials, trust: trust, patience: patience)
    try await body(server, files)
    await files.disconnect()
}

func failure(_ body: () async throws -> Void) async -> FileSystemError? {
    do { try await body() } catch { return error as? FileSystemError }
    return nil
}
