import CryptoKit
import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import WebDAV

/// The httpd that comes with macOS, run as the user with a configuration of its own: on 127.0.0.1, on free ports, in a temporary
/// folder. It has nothing to do with the system's own web server, which is never started or touched.
///
/// `plain` serves "/open" without a login, "/basic" and "/digest" with one. `secure` serves "/open" over TLS, with a certificate that
/// macOS does not trust.
final class ApacheServer: Sendable {
    static let user = "tester"
    static let password = "s3cret:\u{E9}"

    /// nil when it cannot run here, and the tests that need it are then skipped
    static let shared: ApacheServer? = {
        do {
            // Two ports, chosen a moment before they are used, so somebody else can be faster
            for _ in 0..<3 { if let server = try ApacheServer() { return server } }
        } catch {
            print("No Apache for the WebDAV tests: \(error)")
        }
        return nil
    }()

    let folder: URL
    let plainPort: Int
    let securePort: Int
    let certificate: Data
    private let process: Process

    private init?() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/httpd") else { return nil }
        folder = try FaultFixture.tempDir("nspace-httpd").resolvingSymlinksInPath()
        (plainPort, securePort) = (try Self.freePort(), try Self.freePort())
        for name in ["open", "basic", "digest", "logs"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let openssl = Process()
        openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        openssl.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=NSpace test",
                             "-keyout", folder.path + "/key.pem", "-out", folder.path + "/cert.pem"]
        openssl.standardError = FileHandle.nullDevice
        openssl.standardOutput = FileHandle.nullDevice
        try openssl.run()
        openssl.waitUntilExit()
        let pem = try String(contentsOf: folder.appendingPathComponent("cert.pem"), encoding: .utf8)
        certificate = Data(base64Encoded: pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()) ?? Data()

        let sha = Data(Insecure.SHA1.hash(data: Data(Self.password.utf8))).base64EncodedString()
        try "\(Self.user):{SHA}\(sha)\n".write(to: folder.appendingPathComponent("basic.users"), atomically: true, encoding: .utf8)
        let md5 = Insecure.MD5.hash(data: Data("\(Self.user):test realm:\(Self.password)".utf8)).map { String(format: "%02x", $0) }.joined()
        try "\(Self.user):test realm:\(md5)\n".write(to: folder.appendingPathComponent("digest.users"), atomically: true, encoding: .utf8)
        let configuration = folder.appendingPathComponent("httpd.conf")
        try Self.configuration(folder.path, plainPort, securePort).write(to: configuration, atomically: true, encoding: .utf8)

        // The shell waits for its input to end, which happens even when the tests crash, and then takes the server with it
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "/usr/sbin/httpd -f \"$1\" -DFOREGROUND </dev/null & server=$!; cat >/dev/null; kill $server; wait $server; rm -rf \"$2\"",
                             "sh", configuration.path, folder.path]
        process.standardInput = Pipe()
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()

        let deadline = Date(timeIntervalSinceNow: 30)
        while Date() < deadline {
            if Self.answers(plainPort), Self.answers(securePort) { return }
            usleep(20_000)
        }
        try (process.standardInput as? Pipe)?.fileHandleForWriting.close()
        return nil
    }

    private static func configuration(_ folder: String, _ plain: Int, _ secure: Int) -> String {
        let modules = ["mpm_event", "unixd", "authz_core", "authn_core", "authn_file", "authz_user", "auth_basic", "auth_digest", "dav", "dav_fs",
                       "socache_shmcb", "ssl"].map { "LoadModule \($0)_module libexec/apache2/mod_\($0).so" }.joined(separator: "\n")
        return """
            Mutex "file:\(folder)/logs" default
            DefaultRuntimeDir "\(folder)/logs"
            ServerRoot "/usr"
            PidFile "\(folder)/logs/pid"
            ErrorLog "\(folder)/logs/error"
            ServerName 127.0.0.1
            Listen 127.0.0.1:\(plain)
            Listen 127.0.0.1:\(secure)
            \(modules)
            # One process that stays. Apache otherwise ends spare ones, and closes connections that wait when many tests run at once.
            ServerLimit 1
            StartServers 1
            ThreadLimit 400
            ThreadsPerChild 400
            MaxRequestWorkers 400
            MinSpareThreads 1
            MaxSpareThreads 400
            AsyncRequestWorkerFactor 10
            MaxKeepAliveRequests 0
            KeepAliveTimeout 120
            DocumentRoot "\(folder)"
            DavLockDB "\(folder)/logs/locks"
            <Directory "\(folder)">
              Require all denied
            </Directory>
            <Directory "\(folder)/open">
              Dav On
              Require all granted
            </Directory>
            <Directory "\(folder)/basic">
              Dav On
              AuthType Basic
              AuthName "test realm"
              AuthUserFile "\(folder)/basic.users"
              Require valid-user
            </Directory>
            <Directory "\(folder)/digest">
              Dav On
              AuthType Digest
              AuthName "test realm"
              AuthUserFile "\(folder)/digest.users"
              Require valid-user
            </Directory>
            <VirtualHost 127.0.0.1:\(secure)>
              DocumentRoot "\(folder)"
              SSLEngine on
              SSLCertificateFile "\(folder)/cert.pem"
              SSLCertificateKeyFile "\(folder)/key.pem"
            </VirtualHost>
            """
    }

    private static func withSocket<T>(_ port: Int, _ body: (Int32, UnsafePointer<sockaddr>, socklen_t) throws -> T) rethrows -> T {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    private static func answers(_ port: Int) -> Bool { withSocket(port) { connect($0, $1, $2) == 0 } }

    private static func freePort() throws -> Int {
        try withSocket(0) { descriptor, address, length in
            var found = sockaddr_in(), size = length
            let isBound = bind(descriptor, address, length) == 0 && withUnsafeMutablePointer(to: &found) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &size) == 0 }
            }
            guard isBound else { throw POSIXError(.EADDRNOTAVAIL) }
            return Int(UInt16(bigEndian: found.sin_port))
        }
    }

    // MARK: For the tests

    /// A new folder on the disk, and the path a connection to it begins with
    func newFolder(in area: String = "open") throws -> (disk: URL, path: String) {
        let name = UUID().uuidString
        let disk = folder.appendingPathComponent(area).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: false)
        return (disk, "/\(area)/\(name)")
    }
}

/// Answers from memory, and remembers the questions
actor TestCredentials: CredentialSource {
    private var answers: [String?]
    private(set) var questions: [Bool] = []

    /// One answer for each question, and the last one for all that follow. nil = the user declines.
    init(_ answers: String?...) { self.answers = answers }

    func secret(_ kind: CredentialKind, for connection: ConnectionID, rejected: Bool, prompt: ServerPrompt?) async throws -> Secret? {
        questions.append(rejected)
        let answer = answers.count > 1 ? answers.removeFirst() : answers.first ?? nil
        return answer.map { Secret($0) }
    }

    func store(_ secret: Secret, as kind: CredentialKind, for connection: ConnectionID) async throws {}
}

actor TestTrust: ServerTrust {
    private let answer: Bool
    private(set) var asked: [ServerIdentity] = []
    private let delay: Duration
    private let clearText: Bool
    private(set) var askedForClearText: [String] = []
    init(_ answer: Bool, clearText: Bool = false, after delay: Duration = .zero) { (self.answer, self.clearText, self.delay) = (answer, clearText, delay) }

    func allowsClearText(host: String, port: Int, for connection: ConnectionID) async -> Bool {
        askedForClearText.append("\(host):\(port)")
        return clearText
    }

    func isTrusted(_ identity: ServerIdentity, for connection: ConnectionID) async -> Bool {
        asked.append(identity)
        do { try await Task.sleep(for: delay) } catch { return false }
        return answer
    }
}

func profile(port: Int, path: String = "", tls: Bool = false, user: String? = nil, token: Bool = false) -> ConnectionProfile {
    ConnectionProfile(name: "test", kind: "webdav", host: "127.0.0.1", port: port, user: user,
                      options: ["tls": String(tls), "authentication": token ? "token" : "password", "initialPath": path])
}

extension ConnectionProfile {
    var root: FileLocation { .remote(RemoteLocation(connection: id)) }
}

extension FileLocation {
    func child(_ name: String) -> FileLocation { .remote(remote!.appending(RemoteName(name)!)) }
}

/// The code of the error the body throws, with its effect
func failure(_ body: () async throws -> Void) async -> FileSystemError? {
    do {
        try await body()
        return nil
    } catch {
        return error as? FileSystemError
    }
}

func readAll(_ reader: any FileReader, by count: Int = 1 << 16) async throws -> Data {
    var data = Data()
    while let part = try await reader.read(upTo: count) { data += part }
    await reader.close()
    return data
}
