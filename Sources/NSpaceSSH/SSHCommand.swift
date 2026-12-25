import CryptoKit
import Foundation
import NSpaceContracts

// How /usr/bin/ssh is started, and what it asks on the way. For every pod that goes through ssh, so that the rules about
// arguments, host keys and secrets are written once.
//
// ssh asks through a small script of ours, once as SSH_ASKPASS (a password or passphrase) and once as KnownHostsCommand
// (keys that NSpace trusts beside those in known_hosts). The script holds no secret. It inherits ssh's standard error, which
// is a socket to this process and to nobody else: the question goes out on it and the answer comes back on it. So a secret
// is never in an argument, an environment value or a file, and there is no name another process could connect to.
// ssh prints its own messages on the same socket. A random word per connection marks the questions, so that no text from a
// server can pass for one.
//
// See docs/design/virtual-file-system.md, 3.10.

/// The ssh of this Mac, and the configuration it reads
public struct SSHTool: Sendable {
    public var executable: String
    /// Read in this order, below NSpace's own settings and above its defaults. They are only read. A missing one is no error.
    public var configurationFiles: [String]

    public init(executable: String = "/usr/bin/ssh", configurationFiles: [String] = ["~/.ssh/config", "/etc/ssh/ssh_config"]) {
        self.executable = executable
        self.configurationFiles = configurationFiles
    }
}

package struct HostKey: Sendable, Hashable {
    /// As in known_hosts: "host", or "[host]:port"
    package let host: String
    package let type: String
    package let base64: String

    /// nil when a part could be more than one word of a known_hosts line
    init?(host: String, type: String, base64: String) {
        guard !host.isEmpty, host.utf8.allSatisfy({ $0 > 0x20 && $0 != 0x7F && $0 != UInt8(ascii: "*") && $0 != UInt8(ascii: "!") }),
              !host.contains(","), !type.isEmpty,
              type.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }), Data(base64Encoded: base64)?.isEmpty == false else { return nil }
        self.host = host
        self.type = type
        self.base64 = base64
    }

    var line: String { "\(host) \(type) \(base64)" }

    /// The connection's own server goes by the name the connection has for it, which may be a short one of ~/.ssh/config.
    /// A jump host has only the name ssh gives.
    func identity(of server: (host: String, port: Int)?) -> ServerIdentity {
        var name = server?.host ?? host, port = server?.port ?? 22
        if server == nil, host.hasPrefix("["), let end = host.range(of: "]:", options: .backwards), let number = Int(host[end.upperBound...]) {
            name = String(host[host.index(after: host.startIndex)..<end.lowerBound])
            port = number
        }
        return ServerIdentity(kind: .sshHostKey, host: name, port: port, label: type,
                              sha256: Data(SHA256.hash(data: Data(base64Encoded: base64) ?? Data())))
    }
}

/// A key that ssh was shown
package struct SeenKey: Sendable, Hashable {
    package let key: HostKey
    /// By the ssh of this connection, not by the one for a jump host
    package let isOwn: Bool
}

/// ssh stopped because neither known_hosts nor NSpace knows the server
package struct UnknownHostKey: Error {
    package let seen: SeenKey
}

/// ssh stopped because known_hosts has another key
package struct ChangedHostKey: Error {
    package let seen: SeenKey
    package let host: String
    package let records: [HostKeyConflict.Record]
}

/// What one start of ssh needs besides its arguments
package struct SSHContext: Sendable {
    package enum Authentication: String, Sendable { case password, key, agent }

    package let folder: URL
    let mark: String
    /// By host, as ssh spells it
    let approved: [String: HostKey]
    let authentication: Authentication?
    /// Expanded
    let identityPath: String?
    let secret: @Sendable (CredentialKind, _ rejected: Bool, ServerPrompt?) async throws -> Secret?
}

package struct Launch: Sendable {
    package var path: String
    package var arguments: [String]
    package var environment: [String: String]
    package var ssh: SSHContext?

    package init(path: String, arguments: [String], environment: [String: String], ssh: SSHContext? = nil) {
        self.path = path
        self.arguments = arguments
        self.environment = environment
        self.ssh = ssh
    }
}

// MARK: - Arguments and files

package enum SSHCommand {
    /// What the server is asked for
    package enum Service: Sendable, Equatable {
        case sftp
        /// A line for the login shell there. It shows in the list of processes on this Mac, so it may hold nothing of the user.
        case command(String)
    }

    package static func launch(_ profile: ConnectionProfile, _ service: Service = .sftp, tool: SSHTool, approved: [String: HostKey], knownTypes: [String] = [],
                       secret: @escaping @Sendable (CredentialKind, Bool, ServerPrompt?) async throws -> Secret?) throws -> Launch {
        let authentication = profile.options["authentication"].flatMap(SSHContext.Authentication.init)
        let identity = authentication == .key ? profile.options["identityPath"].map { ($0 as NSString).expandingTildeInPath } : nil
        var arguments = preferredKeys(knownTypes) + (try connectionArguments(profile, authentication, identity, service))

        let mark = (0..<4).map { _ in String(UInt32.random(in: .min ... .max), radix: 36) }.joined()
        let folder = try privateFolder()
        do {
            let helper = folder.appendingPathComponent("ask"), config = folder.appendingPathComponent("config")
            try write(script(mark: mark), to: helper, mode: 0o700)
            try write(configuration(helper: helper.path, tool: tool), to: config, mode: 0o600)
            arguments.insert(contentsOf: ["-F", config.path], at: 0)
            var environment = ProcessInfo.processInfo.environment
            environment["SSH_ASKPASS"] = helper.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            return Launch(path: tool.executable, arguments: arguments, environment: environment,
                          ssh: SSHContext(folder: folder, mark: mark, approved: approved, authentication: authentication,
                                          identityPath: identity, secret: secret))
        } catch {
            try? FileManager.default.removeItem(at: folder)     // Our own, and without a secret in it
            throw error
        }
    }

    /// Asks the server for the type of key that NSpace has on record. A server that gained another type would look changed.
    /// The others stay possible, behind it. ssh then no longer puts the types in known_hosts first, which is harmless: a key
    /// that known_hosts lacks goes to `ServerTrust`, which knows this server.
    static func preferredKeys(_ types: [String]) -> [String] {
        let algorithms = types.flatMap { type -> [String] in
            switch type {
            case "ssh-rsa": ["rsa-sha2-512", "rsa-sha2-256"]
            case "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
                 "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com": [type]
            default: []     // ssh refuses to start with a name it does not know
            }
        }
        return algorithms.isEmpty ? [] : ["-o", "HostKeyAlgorithms=^" + algorithms.joined(separator: ",")]
    }

    /// Only what belongs to this server. The rest is in the file, which ssh passes on to the jump hosts it starts ssh for.
    static func connectionArguments(_ profile: ConnectionProfile, _ authentication: SSHContext.Authentication?,
                                    _ identity: String?, _ service: Service = .sftp) throws -> [String] {
        var arguments: [String] = []
        if let port = profile.port {
            guard (1...65_535).contains(port) else { throw FileSystemError(.invalidRequest) }
            arguments += ["-p", String(port)]
        }
        if let user = profile.user {
            guard isUser(user) else { throw FileSystemError(.invalidRequest) }
            arguments += ["-l", user]
        }
        switch authentication {
        case .password:
            // Keys stay possible at the end, for a server that wants a key and a password
            arguments += ["-o", "PreferredAuthentications=password,keyboard-interactive,publickey", "-o", "NumberOfPasswordPrompts=3"]
        case .key:
            guard let identity, let path = quoted(identity) else { throw FileSystemError(.invalidRequest) }
            arguments += ["-o", "IdentityFile=\(path)", "-o", "IdentitiesOnly=yes"]
            fallthrough
        case .agent:
            // There is no password to give, and an empty one would count as a failed attempt
            arguments += ["-o", "PreferredAuthentications=gssapi-with-mic,hostbased,publickey"]
        case nil:
            break
        }
        // After "--" ssh takes no option, and the host has been checked as well
        let host = try host(profile.host)
        switch service {
        case .sftp: return arguments + ["-s", "--", host, "sftp"]
        // A command can be silent for hours, so only ssh can tell that the server is gone. ~/.ssh/config must not turn that off.
        case .command(let line): return arguments + ["-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3", "--", host, line]
        }
    }

    /// Letters, digits and what an address needs. So no "user@host", "ssh://", option, space or character of a shell:
    /// the user's ProxyCommand gets the name through one.
    static func host(_ host: String) throws -> String {
        var name = host
        if !host.utf8.allSatisfy({ $0 < 0x80 }) {
            var components = URLComponents()
            components.scheme = "ssh"
            components.host = host
            name = components.encodedHost ?? ""     // xn--…
        }
        let extra = Set(name.contains(":") ? ".-_:%" : ".-_")
        guard !name.isEmpty, name.utf8.count <= 255, let first = name.first, first != "-",
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || extra.contains($0)) }) else {
            throw FileSystemError(.invalidRequest)
        }
        return name
    }

    /// What ssh itself allows, and it is as strict for the same reason
    static func isUser(_ user: String) -> Bool {
        !user.isEmpty && !user.hasPrefix("-") && !user.hasSuffix("\\") && !user.contains(" -")
            && !user.unicodeScalars.contains { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) || "'`\"$;&<>|(){}".unicodeScalars.contains($0) }
    }

    /// One word of ssh's configuration, which stands for itself. nil when that cannot be written.
    static func quoted(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("${"), !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "%", with: "%%")
        return "\"\(escaped)\""
    }

    /// ssh keeps the first value it reads, so what stands above the user's file cannot be changed by it, and what stands
    /// below is a default.
    static func configuration(helper: String, tool: SSHTool) -> String {
        """
        StrictHostKeyChecking yes
        KnownHostsCommand \(helper) key %I %H %t %K
        UpdateHostKeys no
        VerifyHostKeyDNS no
        CheckHostIP no
        NoHostAuthenticationForLocalhost no
        BatchMode no
        LogLevel ERROR
        VisualHostKey no
        ControlMaster no
        ControlPath none
        ControlPersist no
        ClearAllForwardings yes
        ForwardAgent no
        ForwardX11 no
        Tunnel no
        PermitLocalCommand no
        RemoteCommand none
        RequestTTY no
        EscapeChar none
        ForkAfterAuthentication no
        StdinNull no
        \(tool.configurationFiles.compactMap(includedPath).map { "Include \($0)" }.joined(separator: "\n"))
        Match all
        ServerAliveInterval 15
        ServerAliveCountMax 3
        ConnectTimeout 20

        """
    }

    private static func includedPath(_ path: String) -> String? { quoted((path as NSString).expandingTildeInPath) }

    /// One argument is a prompt for SSH_ASKPASS, five are a question about a host key. `$PPID` is the ssh that asks.
    /// `read` and `printf` are part of the shell, so the answer never becomes an argument.
    static func script(mark: String) -> String {
        """
        #!/bin/sh
        LC_ALL=C
        export LC_ALL
        if [ $# -eq 1 ]; then
          [ -z "$SSH_ASKPASS_PROMPT" ] || exit 1
          printf '%s ask %s %s\\n' '\(mark)' "$PPID" "$(printf '%s' "$1" | /usr/bin/base64 | /usr/bin/tr -d '\\n')" >&2
        elif [ $# -eq 5 ]; then
          printf '%s key %s %s %s %s %s\\n' '\(mark)' "$PPID" "$2" "$3" "$4" "$5" >&2
        else
          exit 1
        fi
        IFS= read -r answer <&2 || exit 1
        case $answer in
          +*) printf '%s\\n' "${answer#+}" ;;
          *) exit 1 ;;
        esac

        """
    }

    /// Only this user can enter it. ssh reads the path of the file unquoted when it starts itself for a jump host.
    private static func privateFolder() throws -> URL {
        let own = FileManager.default.temporaryDirectory.path
        let isPlain = own.utf8.allSatisfy { ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x7A) || ($0 >= 0x2D && $0 <= 0x39) || $0 == 0x5F || $0 == 0x2B }
        var template = Array("\(isPlain ? own : "/private/tmp")/nspace-ssh-XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw LaunchFailure(reason: String(cString: strerror(errno))) }
        return URL(fileURLWithPath: template.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }, isDirectory: true)
    }

    private static func write(_ text: String, to file: URL, mode: mode_t) throws {
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard descriptor >= 0 else { throw LaunchFailure(reason: String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }
}

// MARK: - Questions and last words

/// What is said on ssh's standard error. Used on the queue of its session only.
package final class SSHDialog {
    private let context: SSHContext?
    private let pid: pid_t
    private let reply: (String) -> Void
    /// Asks for a secret, and ends the connection when there is none
    private let ask: (CredentialKind, _ rejected: Bool, ServerPrompt?) -> Void
    private let refuse: (FileSystemError) -> Void

    private var line = Data()
    private var said = ""
    private var lastKey: SeenKey?
    private var asked: [CredentialKind: Int] = [:]
    private var prompts: Set<String> = []
    private static let mostQuestions = 3, longestLine = 1 << 16, longestText = 1 << 14

    init(_ context: SSHContext?, pid: pid_t, reply: @escaping (String) -> Void,
         ask: @escaping (CredentialKind, Bool, ServerPrompt?) -> Void, refuse: @escaping (FileSystemError) -> Void) {
        self.context = context
        self.pid = pid
        self.reply = reply
        self.ask = ask
        self.refuse = refuse
    }

    package func receive(_ data: Data) {
        for byte in data {
            if byte == UInt8(ascii: "\n") {
                finishLine()
            } else if line.count < Self.longestLine {
                line.append(byte)
            }
        }
    }

    private func finishLine() {
        let text = String(decoding: line, as: UTF8.self)
        line = Data()
        if let context, let start = text.range(of: context.mark + " ") {
            note(String(text[..<start.lowerBound]))
            question(text[start.upperBound...].split(separator: " ", omittingEmptySubsequences: false).map(String.init), context)
        } else {
            note(text)
        }
    }

    private func note(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The last lines say why ssh gave up
        if !text.isEmpty { said = String((said + text + "\n").suffix(Self.longestText)) }
    }

    /// `ask <pid> <prompt in base64>` or `key <pid> <reason> <host> <type> <key in base64>`
    private func question(_ words: [String], _ context: SSHContext) {
        switch words.first {
        case "key" where words.count == 6:
            // ssh also asks which types to prefer, before it has a key: the type is then "NONE"
            if let key = HostKey(host: words[3], type: words[4], base64: words[5]) {
                lastKey = SeenKey(key: key, isOwn: words[1] == String(pid))
            }
            reply("+" + (context.approved[words[3]]?.line ?? ""))
        case "ask" where words.count == 3:
            // Another ssh of the same group is on its way to a jump host. This connection's secret is not for that server.
            guard words[1] == String(pid), let prompt = Data(base64Encoded: words[2]).map({ String(decoding: $0, as: UTF8.self) }) else {
                return reply("-")
            }
            answer(Self.request(prompt, context))
        default:
            reply("-")
        }
    }

    enum Request: Equatable {
        case secret(CredentialKind)
        /// Something else the server wants to know
        case code(ServerPrompt)
        /// ssh goes on without, for example with the next key
        case skip
        case refuse(detail: String)
    }

    /// The text after "(user@host) " is the server's own
    static func request(_ prompt: String, _ context: SSHContext) -> Request {
        if prompt.hasPrefix("Enter passphrase for key '") {
            // ssh cuts the path to 100 bytes. The contract has one passphrase, so only the connection's own key gets it.
            guard context.authentication == .key, let path = context.identityPath,
                  Data(prompt.utf8).starts(with: Data("Enter passphrase for key '".utf8) + Data(path.utf8).prefix(100)) else { return .skip }
            return .secret(.keyPassphrase)
        }
        guard context.authentication == nil || context.authentication == .password else { return .skip }
        let text = prompt.lowercased()
        if text.contains("password") {
            guard !["new ", "old ", "current", "retype"].contains(where: text.contains) else {
                return .refuse(detail: String(localized: "The server wants the password to be changed first."))
            }
            return .secret(.password)
        }
        guard prompt.hasPrefix("(") else { return .skip }     // From ssh itself: a security key's PIN, for example
        // What ssh put in front names the user and host, which the dialog shows by itself
        let words = prompt.range(of: ") ").map { String(prompt[$0.upperBound...]) } ?? prompt
        return ServerPrompt(words).map(Request.code) ?? .skip
    }

    private func answer(_ request: Request) {
        switch request {
        case .skip:
            reply("-")
        case .refuse(let detail):
            refuse(FileSystemError(.authenticationRequired, detail: detail))
        case .secret(let kind):
            let before = asked[kind, default: 0]
            guard before < Self.mostQuestions else { return refuse(FileSystemError(.authenticationFailed)) }
            asked[kind] = before + 1
            ask(kind, before > 0, nil)
        case .code(let prompt):
            let before = asked[.oneTimeCode, default: 0]
            guard before < Self.mostQuestions else { return refuse(FileSystemError(.authenticationFailed)) }
            asked[.oneTimeCode] = before + 1
            // The same question again means that the answer was wrong. Another one is the next step.
            ask(.oneTimeCode, !prompts.insert(prompt.text).inserted, prompt)
        }
    }

    /// Why ssh ended before the server answered
    package func reason() -> any Error {
        if !line.isEmpty { finishLine() }
        return Self.reason(said, lastKey: lastKey)
    }

    static func reason(_ said: String, lastKey: SeenKey?) -> any Error {
        let last = said.split(separator: "\n").last.map(String.init)
        func says(_ texts: String...) -> Bool { texts.contains { said.range(of: $0, options: .caseInsensitive) != nil } }

        // The two that must never lead to a question come first
        if says("REVOKED HOST KEY", "is revoked", "marked as revoked") {
            return FileSystemError(.untrustedServer, detail: String(localized: "The key of this server was revoked."))
        }
        if says("HOST IDENTIFICATION HAS CHANGED", "has changed and you have requested strict checking") {
            if let lastKey { return ChangedHostKey(seen: lastKey, host: recordedHost(said) ?? lastKey.key.host, records: records(said)) }
            return FileSystemError(.untrustedServer, detail: String(localized: "The key of this server is not the one in your known_hosts file. Someone may be in between, or the server was set up again."))
        }
        if says("host key is known for"), says("strict checking"), let lastKey { return UnknownHostKey(seen: lastKey) }
        if says("Host key verification failed") { return FileSystemError(.untrustedServer, detail: last) }
        if says("subsystem request failed") {
            return FileSystemError(.unsupported, detail: String(localized: "This server does not offer SFTP."))
        }
        if says("Permission denied (", "Too many authentication failures", "No more authentication methods") {
            return FileSystemError(.authenticationFailed, detail: last)
        }
        if says("timed out", "not responding") { return FileSystemError(.timedOut, detail: last) }
        if says("Could not resolve hostname", "Connection refused", "No route to host", "Network is unreachable", "Network is down",
                "Host is down", "Can't assign requested address") {
            return FileSystemError(.offline, detail: last)
        }
        if says("Connection closed", "Connection reset", "Broken pipe", "kex_exchange_identification") {
            return FileSystemError(.interrupted, detail: last)
        }
        return FileSystemError(.serverFailure, detail: last)
    }

    /// "Offending ED25519 key in /Users/me/.ssh/known_hosts:5"
    static func records(_ said: String) -> [HostKeyConflict.Record] {
        said.split(separator: "\n").compactMap { line in
            guard let match = line.wholeMatch(of: #/Offending (?:(\S+) )?key in (.+?)(?::(\d+))?/#) else { return nil }
            return HostKeyConflict.Record(type: match.1.map(String.init), file: String(match.2), line: match.3.flatMap { Int($0) })
        }
    }

    /// "Host key for [example.com]:2222 has changed and you have requested strict checking."
    private static func recordedHost(_ said: String) -> String? {
        said.split(separator: "\n").lazy.compactMap { $0.firstMatch(of: #/host key for (\S+) has changed and/#.ignoresCase()) }.first.map { String($0.1) }
    }

    package var lastWords: String? { said.split(separator: "\n").last.map(String.init) }
}
