import CryptoKit
import Foundation
import NSpaceContracts

// Private concern: who we are. NSpace makes the Authorization header itself. URLSession could, but it would send the start of an
// upload twice to learn the server's challenge, and it decides on its own when a password travels.

/// One way to sign in that a 401 offers
struct Challenge: Sendable, Equatable {
    var scheme: String
    /// Keys in lowercase
    var parameters: [String: String] = [:]

    /// Several challenges can share one header line, separated by the same commas as their parameters
    static func all(in header: String) -> [Challenge] {
        var found: [Challenge] = []
        var rest = Array(header.unicodeScalars)[...]
        func skip(_ characters: String) { rest = rest.drop { characters.unicodeScalars.contains($0) } }
        func word() -> String {
            let word = rest.prefix { !" \t,=\"".unicodeScalars.contains($0) }
            rest = rest.dropFirst(word.count)
            return String(String.UnicodeScalarView(word))
        }
        while !rest.isEmpty {
            skip(" \t,")
            let name = word().lowercased()
            guard !name.isEmpty else {
                _ = rest.popFirst()
                continue
            }
            skip(" \t")
            guard rest.first == "=" else {
                found.append(Challenge(scheme: name))
                continue
            }
            rest = rest.dropFirst()
            skip(" \t")
            var value = ""
            if rest.first == "\"" {
                rest = rest.dropFirst()
                while let next = rest.popFirst(), next != "\"" { value.unicodeScalars.append(next == "\\" ? rest.popFirst() ?? next : next) }
            } else {
                value = word()
            }
            if !found.isEmpty { found[found.count - 1].parameters[name] = value }
        }
        return found
    }
}

/// How to answer a digest challenge (RFC 7616, and RFC 2069 for a server that offers no `qop`)
struct Digest: Sendable, Equatable {
    enum Hash: Int, Sendable { case md5, sha256 }

    let hash: Hash
    let isSession: Bool
    let realm: String
    let nonce: String
    let opaque: String?
    let algorithm: String?
    let hasQuality: Bool

    /// nil when it asks for something NSpace cannot do, or holds text that would break out of the header
    init?(_ challenge: Challenge) {
        guard challenge.scheme == "digest", let realm = challenge.parameters["realm"], let nonce = challenge.parameters["nonce"], !nonce.isEmpty,
              challenge.parameters.values.allSatisfy({ $0.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 } }) else { return nil }
        algorithm = challenge.parameters["algorithm"]
        switch algorithm?.lowercased() {
        case nil, "md5": (hash, isSession) = (.md5, false)
        case "md5-sess": (hash, isSession) = (.md5, true)
        case "sha-256": (hash, isSession) = (.sha256, false)
        case "sha-256-sess": (hash, isSession) = (.sha256, true)
        default: return nil
        }
        // "auth-int" alone would need the whole body before its first byte is sent
        let qualities = challenge.parameters["qop"].map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } }
        guard qualities?.contains("auth") != false else { return nil }
        hasQuality = qualities != nil
        self.realm = realm
        self.nonce = nonce
        opaque = challenge.parameters["opaque"]
    }

    func header(user: String, password: Data, method: String, path: String, count: Int, clientNonce: String) -> String {
        var identity = hex(Data("\(user):\(realm):".utf8) + password)
        if isSession { identity = hex(Data("\(identity):\(nonce):\(clientNonce)".utf8)) }
        let request = hex(Data("\(method):\(path)".utf8))
        let turn = String(format: "%08x", count)
        let response = hex(Data((hasQuality ? "\(identity):\(nonce):\(turn):\(clientNonce):auth:\(request)" : "\(identity):\(nonce):\(request)").utf8))
        var parts = [user.utf8.allSatisfy { $0 < 128 } ? "username=\(quoted(user))" : "username*=UTF-8''\(RemoteName(user).map(Address.encoded) ?? "")",
                     "realm=\(quoted(realm))", "nonce=\(quoted(nonce))", "uri=\(quoted(path))", "response=\"\(response)\""]
        if let algorithm { parts.append("algorithm=\(algorithm)") }
        if let opaque { parts.append("opaque=\(quoted(opaque))") }
        if hasQuality { parts += ["qop=auth", "nc=\(turn)", "cnonce=\"\(clientNonce)\""] }
        return "Digest " + parts.joined(separator: ", ")
    }

    private func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func hex(_ data: Data) -> String {
        func text(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        return switch hash {
        case .md5: text(Insecure.MD5.hash(data: data))
        case .sha256: text(SHA256.hash(data: data))
        }
    }
}

/// Keeps how to sign in, in memory only, and asks for the secret when the server wants one
actor SignIn {
    /// What was sent with a request, to tell a refused answer from one that was overtaken by a newer login
    struct Ticket: Sendable {
        let header: String?
        fileprivate let login: Int
    }

    private enum Scheme { case basic, bearer, digest(Digest) }

    private let connection: ConnectionID
    private let user: String?
    private let usesToken: Bool
    private let isSecure: Bool
    private let credentials: any CredentialSource
    private let acceptsClearText: @Sendable () async -> Bool
    private let turn = Gate(1)

    private var scheme: Scheme?
    private var secret: Secret?
    /// Counts logins, and new nonces of one login
    private var login = 0
    private var hasWorked = false
    private var uses = 0

    init(_ profile: ConnectionProfile, isSecure: Bool, credentials: any CredentialSource, acceptsClearText: @escaping @Sendable () async -> Bool) {
        connection = profile.id
        user = profile.user
        usesToken = profile.options["authentication"] == "token"
        self.isSecure = isSecure
        self.credentials = credentials
        self.acceptsClearText = acceptsClearText
    }

    func ticket(method: String, path: String) -> Ticket {
        guard let scheme, let secret else { return Ticket(header: nil, login: login) }
        let header: String
        switch scheme {
        case .bearer: header = "Bearer " + String(decoding: secret.reveal(), as: UTF8.self)
        case .basic: header = "Basic " + (Data("\(user ?? ""):".utf8) + secret.reveal()).base64EncodedString()
        case .digest(let digest):
            uses += 1
            header = digest.header(user: user ?? "", password: secret.reveal(), method: method, path: path, count: uses,
                                   clientNonce: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        }
        return Ticket(header: header, login: login)
    }

    func accepted(_ ticket: Ticket) { if ticket.header != nil, ticket.login == login { hasWorked = true } }

    /// After a 401. Returns when the request is worth sending again, and throws when it is not.
    func renew(after ticket: Ticket, challenges: [Challenge]) async throws {
        // One question at a time: the calls that wait then find the new login
        try await turn.enter()
        defer { turn.leave() }
        guard ticket.login == login else { return }

        let digest = challenges.compactMap(Digest.init).max { $0.hash.rawValue < $1.hash.rawValue }
        let wanted: Scheme
        if usesToken {
            wanted = .bearer
        } else if let digest {
            wanted = .digest(digest)
        } else if challenges.contains(where: { $0.scheme == "basic" }) {
            wanted = .basic
        } else {
            throw FileSystemError(.authenticationFailed, detail: Message.noSignIn)
        }

        // The nonce ran out. The password was right a moment ago, so nobody is asked.
        if case .digest(let new) = wanted, case .digest(let old)? = scheme, new.nonce != old.nonce, ticket.header != nil,
           hasWorked || challenges.contains(where: { $0.parameters["stale"]?.lowercased() == "true" }) {
            return begin(wanted, secret)
        }
        // A digest does not show the password. The other two do.
        if case .digest = wanted {} else if !isSecure {
            guard await acceptsClearText() else { throw FileSystemError(.untrustedServer, detail: Message.clearText) }
        }
        guard usesToken || user != nil else { throw FileSystemError(.authenticationRequired) }
        let isRefused = ticket.header != nil
        let answer: Secret?
        do {
            answer = try await credentials.secret(usesToken ? .accessToken : .password, for: connection, rejected: isRefused)
        } catch let error as FileSystemError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FileSystemError(.authenticationRequired, detail: error.localizedDescription)
        }
        try Task.checkCancellation()
        guard let answer else { throw FileSystemError(isRefused ? .authenticationFailed : .authenticationRequired) }
        if usesToken, answer.reveal().contains(where: { $0 <= 32 || $0 >= 127 }) { throw FileSystemError(.authenticationFailed) }
        begin(wanted, answer)
    }

    private func begin(_ scheme: Scheme, _ secret: Secret?) {
        self.scheme = scheme
        self.secret = secret
        login += 1
        uses = 0
        hasWorked = false
    }

    /// A nonce can run out at any moment, and an upload cannot begin again
    var usesNonce: Bool { if case .digest? = scheme { true } else { false } }
}
