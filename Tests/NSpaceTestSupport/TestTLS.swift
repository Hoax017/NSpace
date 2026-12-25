import CryptoKit
import Foundation
import Security

// The server's side of TLS on a socket, for tests of what URLSession does not speak. The certificate is made for the test run, is
// trusted by nobody, and stays in memory: the login Keychain is never touched.

public final class TestIdentity: @unchecked Sendable {
    /// Two, to tell "the same server" from "another one". nil where openssl cannot make them.
    public static let one = try? TestIdentity(), other = try? TestIdentity()

    fileprivate let identity: SecIdentity
    /// SHA-256 of the certificate
    public let sha256: Data

    private init() throws {
        let folder = try FaultFixture.tempDir("nspace-tls")
        defer { FaultFixture.remove(folder) }
        func openssl(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
        }
        let key = folder.path + "/key.pem", certificate = folder.path + "/cert.pem", both = folder.path + "/both.p12"
        try openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=NSpace test", "-keyout", key, "-out", certificate)
        try openssl("pkcs12", "-export", "-inkey", key, "-in", certificate, "-out", both, "-passout", "pass:test")
        var items: CFArray?
        let options = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true] as CFDictionary
        guard SecPKCS12Import(try Data(contentsOf: URL(fileURLWithPath: both)) as CFData, options, &items) == errSecSuccess,
              let found = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String] else { throw CocoaError(.fileReadUnknown) }
        identity = found as! SecIdentity
        var shown: SecCertificate?
        SecIdentityCopyCertificate(identity, &shown)
        guard let shown else { throw CocoaError(.fileReadUnknown) }
        sha256 = Data(SHA256.hash(data: SecCertificateCopyData(shown) as Data))
    }
}

/// Bytes both ways over a connected socket. Calls block. Used on one thread.
public protocol TestConnection: AnyObject {
    /// Empty at the end, nil when it broke
    func read() -> Data?
    func write(_ data: Data) -> Bool
    /// Says that nothing more comes. Without `goodbye`, encryption ends as if someone had cut the line.
    func end(goodbye: Bool)
}

public final class PlainTestConnection: TestConnection {
    private let descriptor: Int32
    public init(_ descriptor: Int32) { self.descriptor = descriptor }

    public func read() -> Data? {
        var part = Data(count: 1 << 16)
        let count = part.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
        return count < 0 ? nil : part.prefix(count)
    }

    public func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(descriptor, bytes.baseAddress! + sent, bytes.count - sent, 0)
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    public func end(goodbye: Bool) { shutdown(descriptor, SHUT_WR) }
}

/// Made through this, since Secure Transport is deprecated and each use would warn
public protocol TestTLSMaker: TestConnection {
    /// Does the handshake. nil when it fails. With a `session` it can be resumed by a later connection.
    static func make(_ descriptor: Int32, _ identity: TestIdentity, session: String?) -> (any TestTLSMaker)?
    /// Whether the client came back with a session, so that no certificate was shown
    var isResumed: Bool { get }
}

public nonisolated(unsafe) let testTLS: any TestTLSMaker.Type = TLSTestConnection.self

private final class TLSTestConnection: TestTLSMaker {
    private let descriptor: Int32
    private let context: SSLContext
    /// What was sent before the encryption began
    private var hello = Data()
    private var isBeginning = true

    var isResumed: Bool {
        // Records of type 22 with messages in them: 11 is the certificate
        var records = hello[...], messages = Data()
        while records.count > 5, records.first == 22 {
            let bytes = Data(records.prefix(5)), length = Int(bytes[3]) << 8 | Int(bytes[4])
            messages += records.dropFirst(5).prefix(length)
            records = records.dropFirst(5 + length)
        }
        while messages.count >= 4 {
            let bytes = Data(messages.prefix(4))
            if bytes[0] == 11 { return false }
            messages = messages.dropFirst(4 + Int(bytes[1]) << 16 + Int(bytes[2]) << 8 + Int(bytes[3]))
        }
        return true
    }

    @available(macOS, deprecated: 10.15)
    static func make(_ descriptor: Int32, _ identity: TestIdentity, session: String?) -> (any TestTLSMaker)? {
        guard let context = SSLCreateContext(nil, .serverSide, .streamType) else { return nil }
        let connection = TLSTestConnection(descriptor, context)
        SSLSetIOFuncs(context, { layer, bytes, count in
            let descriptor = Unmanaged<TLSTestConnection>.fromOpaque(layer).takeUnretainedValue().descriptor, wanted = count.pointee
            count.pointee = 0
            while count.pointee < wanted {
                // Waits for the first byte only, or a read would last until its buffer is full
                let received = recv(descriptor, bytes + count.pointee, wanted - count.pointee, 0)
                guard received > 0 else { return received == 0 ? errSSLClosedNoNotify : errSSLClosedAbort }
                count.pointee += received
            }
            return errSecSuccess
        }, { layer, bytes, count in
            let own = Unmanaged<TLSTestConnection>.fromOpaque(layer).takeUnretainedValue(), data = Data(bytes: bytes, count: count.pointee)
            if own.isBeginning { own.hello += data }
            return PlainTestConnection(own.descriptor).write(data) ? errSecSuccess : errSSLClosedAbort
        })
        SSLSetConnection(context, Unmanaged.passUnretained(connection).toOpaque())
        SSLSetProtocolVersionMin(context, .tlsProtocol12)
        SSLSetCertificate(context, [identity.identity] as CFArray)
        // The cache is shared by the whole process, whatever the name here: a connection without one leaves nothing in it to resume
        if let session { _ = Data(session.utf8).withUnsafeBytes { SSLSetPeerID(context, $0.baseAddress, $0.count) } }
        guard SSLHandshake(context) == errSecSuccess else { return nil }
        connection.isBeginning = false
        return connection
    }

    private init(_ descriptor: Int32, _ context: SSLContext) {
        self.descriptor = descriptor
        self.context = context
    }

    @available(macOS, deprecated: 10.15)
    func read() -> Data? {
        // One byte, and then what is already decrypted with it
        var first: UInt8 = 0, count = 0
        let status = SSLRead(context, &first, 1, &count)
        guard count == 1 else { return status == errSSLClosedGraceful ? Data() : nil }
        var waiting = 0
        SSLGetBufferedReadSize(context, &waiting)
        guard waiting > 0 else { return Data([first]) }
        var rest = Data(count: waiting)
        _ = rest.withUnsafeMutableBytes { SSLRead(context, $0.baseAddress!, waiting, &count) }
        return Data([first]) + rest.prefix(count)
    }

    @available(macOS, deprecated: 10.15)
    func write(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                var count = 0
                guard SSLWrite(context, bytes.baseAddress! + sent, bytes.count - sent, &count) == errSecSuccess else { return false }
                sent += count
            }
            return true
        }
    }

    @available(macOS, deprecated: 10.15)
    func end(goodbye: Bool) {
        if goodbye { SSLClose(context) }
        shutdown(descriptor, SHUT_WR)
    }
}
