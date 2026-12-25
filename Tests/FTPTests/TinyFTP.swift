import Foundation
import NSpaceTestSupport

/// An FTP server for the tests, since macOS has none any more. It keeps its files in memory and listens on 127.0.0.1 only.
/// What real servers differ in is in its `Habits`. It is not one of them: no test here says that a real server works.
final class TinyFTP: @unchecked Sendable {
    struct Habits: Sendable {
        enum Protection: Sendable { case none, explicit, implicit }
        /// A rename onto a file that exists
        enum Overwrite: Sendable { case replaces, refuses, deletesFirst }
        enum Style: Sendable {
            case machine
            /// `ls -l`, with hidden files only after "-a"
            case unix
            /// The same, but "-a" is taken for the name of a file, and nothing is found
            case unixWithoutOptions
            case windows
        }

        var protection = Protection.none
        var overwrite = Overwrite.replaces
        var style = Style.machine
        /// The data connection has to resume the TLS session of its control connection
        var wantsResumption = false
        /// No TLS session is kept, so the data connection shows a certificate again
        var forgetsSessions = false
        /// Someone else answers the data connection
        var isIntercepted = false
        var hasMFMT = true
        var hasRestart = true
        var hasEPSV = true
        /// In the answer to PASV, where the client must not look at it
        var address = "127,0,0,1"
        var mostConnections = Int.max
        var password: String?
        /// Hours that a list is ahead of UTC
        var zone = 0
        /// Words for a missing item. Not every server speaks English.
        var missing = "No such file or directory."
        /// Answers the command itself. Return nil to go on as usual, or "" to break the connection off.
        var override: (@Sendable (TinyFTP, String, String) -> String?)?
        /// What the server does to a STOR before it stores the bytes
        var damage: (@Sendable (Data) -> Data)?
        /// Ends encrypted data without saying goodbye
        var isRude = false
        /// Sends only so much of a file or a list, and says that all is well
        var cut: Int?
    }

    struct Node {
        var data: Data?
        var modified = Date()
        var link: String?
        var isForbidden = false
        var isFolder: Bool { data == nil && link == nil }
    }

    let port: Int
    let identity = TestIdentity.one
    private let listener: Int32
    private let lock = NSLock()
    private var habitsNow: Habits
    /// By the raw bytes of the path, which begins with "/"
    private var nodes: [Data: Node] = [Data("/".utf8): Node()]
    private var commands: [String] = []
    private var open: Set<Int32> = []
    private var signedIn = 0
    private var resumptions: [Bool] = []
    private var isStopped = false

    init(_ habits: Habits = Habits()) throws {
        habitsNow = habits
        (listener, port) = try Self.listen()
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { break }
                Self.prepare(client)
                guard lock.withLock({ isStopped ? false : open.insert(client).inserted }) else {
                    close(client)
                    break
                }
                Thread.detachNewThread { Session(self, client).run() }
            }
            close(listener)
        }
    }

    func stop() {
        lock.withLock {
            isStopped = true
            for client in open { shutdown(client, SHUT_RDWR) }
        }
        // Wakes `accept`, which then sees that it is over
        if let last = try? Self.connect(port) { close(last) }
    }

    /// Breaks every connection, as a server that is started again does
    func hangUp() { lock.withLock { for client in open { shutdown(client, SHUT_RDWR) } } }

    // MARK: What the tests see and set

    var habits: Habits {
        get { lock.withLock { habitsNow } }
        set { lock.withLock { habitsNow = newValue } }
    }

    subscript(path: String) -> Node? {
        get { self[Data(path.utf8)] }
        set { self[Data(path.utf8)] = newValue }
    }

    subscript(path: Data) -> Node? {
        get { lock.withLock { nodes[path] } }
        set { lock.withLock { nodes[path] = newValue } }
    }

    /// Names in the folder, hidden ones too
    func names(_ folder: String = "/") -> [String] { children(Data(folder.utf8)).map { String(decoding: $0.name, as: UTF8.self) }.sorted() }
    var log: [String] { lock.withLock { commands } }
    func count(_ verb: String) -> Int { log.filter { $0 == verb || $0.hasPrefix(verb + " ") }.count }
    var connections: Int { lock.withLock { open.count } }
    /// For each encrypted data connection, whether it resumed the session
    var resumed: [Bool] { lock.withLock { resumptions } }

    fileprivate func children(_ folder: Data) -> [(name: Data, node: Node)] {
        let start = folder.last == UInt8(ascii: "/") ? folder : folder + Data("/".utf8)
        return lock.withLock {
            nodes.compactMap { path, node in
                guard path.count > start.count, path.starts(with: start), !path.dropFirst(start.count).contains(UInt8(ascii: "/")) else { return nil }
                return (Data(path.dropFirst(start.count)), node)
            }
        }
    }

    private static func parent(_ path: Data) -> Data {
        guard let slash = path.lastIndex(of: UInt8(ascii: "/")), slash > path.startIndex else { return Data("/".utf8) }
        return Data(path[..<slash])
    }

    fileprivate func edit<T>(_ body: (inout [Data: Node]) -> T) -> T { lock.withLock { body(&nodes) } }
    fileprivate func note(_ command: String) { lock.withLock { commands.append(command) } }
    fileprivate func noteResumption(_ isResumed: Bool) { lock.withLock { resumptions.append(isResumed) } }
    fileprivate func signIn() -> Bool {
        lock.withLock {
            guard signedIn < habitsNow.mostConnections else { return false }
            signedIn += 1
            return true
        }
    }
    fileprivate func leave(_ client: Int32, wasIn: Bool) {
        lock.withLock {
            open.remove(client)
            if wasIn { signedIn -= 1 }
            close(client)
        }
    }

    // MARK: Sockets

    fileprivate static func prepare(_ client: Int32) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &on, 4)
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
    }

    private static func address(_ port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        return address
    }

    fileprivate static func listen() throws -> (Int32, Int) {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        prepare(listener)
        var address = address(0), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isReady = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && Darwin.listen(listener, 64) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard isReady else { throw POSIXError(.EIO) }
        return (listener, Int(UInt16(bigEndian: address.sin_port)))
    }

    private static func connect(_ port: Int) throws -> Int32 {
        let client = socket(AF_INET, SOCK_STREAM, 0)
        var address = address(port)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return client
    }

    // MARK: One client

    private final class Session {
        private let server: TinyFTP
        private let client: Int32
        private let id = UUID().uuidString
        private var link: any TestConnection
        private var buffer = Data()
        private var isIn = false
        private var isProtected = false
        private var user = ""
        private var folder = Data("/".utf8)
        private var renaming: Data?
        private var restart = 0
        private var listener: Int32 = -1

        init(_ server: TinyFTP, _ client: Int32) {
            self.server = server
            self.client = client
            link = PlainTestConnection(client)
        }

        private func say(_ text: String) -> Bool { link.write(Data((text + "\r\n").utf8)) }

        private var session: String? { server.habits.forgetsSessions || server.habits.isIntercepted ? nil : id }

        private func encrypt() -> Bool {
            guard let identity = server.identity, let secure = testTLS.make(client, identity, session: session) else { return false }
            link = secure
            return true
        }

        private func line() -> Data? {
            while true {
                if let end = buffer.firstIndex(of: 10) {
                    defer { buffer = Data(buffer[(end + 1)...]) }
                    let line = Data(buffer[..<end])
                    return line.last == 13 ? Data(line.dropLast()) : line
                }
                guard let more = link.read(), !more.isEmpty else { return nil }
                buffer += more
            }
        }

        func run() {
            defer {
                if listener >= 0 { close(listener) }
                server.leave(client, wasIn: isIn)
            }
            if case .implicit = server.habits.protection { guard encrypt() else { return } }
            guard say("220 Tiny") else { return }
            while let line = line() {
                let split = line.firstIndex(of: 32)
                let verb = String(decoding: line[..<(split ?? line.endIndex)], as: UTF8.self).uppercased()
                let argument = split.map { Data(line[(line.index(after: $0))...]) } ?? Data()
                server.note(verb == "PASS" ? "PASS" : String(decoding: line, as: UTF8.self))
                if let own = server.habits.override?(server, verb, String(decoding: argument, as: UTF8.self)) {
                    guard !own.isEmpty, say(own) else { return }
                    continue
                }
                guard let answer = answer(verb, argument) else { return }
                guard answer.isEmpty || say(answer) else { return }
                if verb == "AUTH", answer.hasPrefix("234") { guard encrypt() else { return } }
            }
        }

        private func path(_ argument: Data) -> Data {
            let text = argument.first == UInt8(ascii: "/") ? argument : folder == Data("/".utf8) ? folder + argument : folder + Data("/".utf8) + argument
            return text.count > 1 && text.last == UInt8(ascii: "/") ? Data(text.dropLast()) : text
        }

        private var isForbidden: String { "550 Permission denied." }

        /// "" when the answer was given already, and nil to end
        private func answer(_ verb: String, _ argument: Data) -> String? {
            let habits = server.habits, text = String(decoding: argument, as: UTF8.self), missing = "550 " + habits.missing
            switch verb {
            case "AUTH":
                guard habits.protection == .explicit, text == "TLS" else { return "502 Not here." }
                return "234 Go on."
            case "USER":
                if habits.protection == .explicit, link is PlainTestConnection { return "530 Encrypt first." }
                user = text
                return "331 Password?"
            case "PASS":
                if let password = habits.password, password != text { return "530 Login incorrect." }
                guard server.signIn() else { return "530 Sorry, too many connections." }
                isIn = true
                return "230 Welcome."
            case "QUIT": return nil
            default: break
            }
            guard isIn else { return "530 Not signed in." }
            let path = path(argument), node = server[path]
            switch verb {
            case "NOOP": return "200 Yes."
            case "PBSZ": return "200 PBSZ=0"
            case "PROT":
                isProtected = text == "P"
                return "200 Fine."
            case "FEAT":
                var lines = [" UTF8", " SIZE", " MDTM"]
                if habits.style == .machine { lines.append(" MLST type*;size*;modify*;perm*;") }
                if habits.hasMFMT { lines.append(" MFMT") }
                if habits.hasRestart { lines.append(" REST STREAM") }
                return (["211-Features:"] + lines + ["211 End"]).joined(separator: "\r\n")
            case "OPTS", "TYPE": return "200 Fine."
            case "PWD": return "257 \"/\" is the current directory."
            case "CWD":
                guard let node else { return missing }
                guard node.isFolder else { return "550 Not a directory." }
                guard !node.isForbidden else { return isForbidden }
                folder = path
                return "250 Fine."
            case "MLST":
                guard habits.style == .machine else { return "500 Unknown." }
                guard let node else { return missing }
                guard !node.isForbidden else { return isForbidden }
                return "250-Here:\r\n " + machine(node) + " " + text + "\r\n250 End"
            case "SIZE":
                guard let data = node?.data else { return "550 Could not get file size." }
                return "213 \(data.count)"
            case "MDTM":
                guard let node, node.data != nil else { return "550 Could not get file time." }
                return "213 " + Self.stamp(node.modified)
            case "MFMT":
                let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
                let place = self.path(Data(argument.dropFirst(15)))
                guard habits.hasMFMT, parts.count == 2, let date = Self.date(parts[0]) else { return "501 What?" }
                return server.edit { nodes in
                    guard nodes[place] != nil else { return missing }
                    nodes[place]!.modified = date
                    return "213 Modify=\(parts[0]); there"
                }
            case "MKD":
                return server.edit { nodes in
                    guard nodes[path] == nil else { return "550 File exists." }
                    guard let above = nodes[TinyFTP.parent(path)], above.isFolder else { return missing }
                    guard !above.isForbidden else { return isForbidden }
                    nodes[path] = Node()
                    return "257 Made."
                }
            case "RMD":
                guard let node, node.isFolder else { return missing }
                guard server.children(path).isEmpty else { return "550 Directory not empty." }
                server[path] = nil
                return "250 Gone."
            case "DELE":
                guard let node, !node.isFolder else { return missing }
                guard !node.isForbidden else { return isForbidden }
                server[path] = nil
                return "250 Gone."
            case "RNFR":
                guard node != nil else { return missing }
                renaming = path
                return "350 And to?"
            case "RNTO":
                guard let from = renaming else { return "503 From where?" }
                renaming = nil
                return server.edit { nodes in
                    guard let above = nodes[TinyFTP.parent(path)], above.isFolder else { return missing }
                    guard !path.starts(with: from + Data("/".utf8)) else { return "550 Invalid argument." }
                    if let old = nodes[path] {
                        guard !old.isFolder, habits.overwrite != .refuses else { return "550 File exists." }
                    }
                    for (old, node) in nodes where old == from || old.starts(with: from + Data("/".utf8)) {
                        nodes[old] = nil
                        nodes[path + old.dropFirst(from.count)] = node
                    }
                    return "250 Renamed."
                }
            case "REST":
                guard habits.hasRestart, let offset = Int(text) else { return "501 No." }
                restart = offset
                return "350 From there."
            case "EPSV":
                guard habits.hasEPSV else { return "500 Unknown." }
                return listenForData().map { "229 Extended (|||\($0)|)" } ?? "425 No."
            case "PASV":
                return listenForData().map { "227 Passive (\(habits.address),\($0 / 256),\($0 % 256))." } ?? "425 No."
            case "MLSD", "LIST": return list(verb, text, habits)
            case "RETR":
                defer { restart = 0 }
                guard let node, let data = node.data else { return missing }
                guard !node.isForbidden else { return isForbidden }
                return sendData(Data(data.dropFirst(restart)), habits)
            case "STOR":
                guard let above = server[TinyFTP.parent(path)], above.isFolder, node?.isFolder != true else { return "553 Could not create file." }
                guard !above.isForbidden else { return "553 Could not create file." }
                server[path] = Node(data: Data())
                guard say("150 Go."), let (data, finish) = openData(habits) else { return "" }
                var all = Data(), isWhole = true
                while true {
                    guard let part = data.read() else { isWhole = false; break }
                    if part.isEmpty { break }
                    all += part
                }
                let stored = habits.damage?(all) ?? all
                server.edit { nodes in if nodes[path] != nil { nodes[path] = Node(data: stored) } }
                finish()
                return isWhole ? "226 Stored." : "426 Broken off."
            default: return "500 Unknown."
            }
        }

        // MARK: Data

        private func listenForData() -> Int? {
            if listener >= 0 { close(listener) }
            guard let (new, port) = try? TinyFTP.listen() else { return nil }
            listener = new
            return port
        }

        private func openData(_ habits: Habits) -> ((any TestConnection), () -> Void)? {
            guard listener >= 0 else { _ = say("425 Passive first."); return nil }
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 30_000) == 1 else { _ = say("425 Nobody came."); return nil }
            let data = accept(listener, nil, nil)
            close(listener)
            listener = -1
            guard data >= 0 else { return nil }
            TinyFTP.prepare(data)
            guard habits.protection != .none else { return (PlainTestConnection(data), { close(data) }) }
            guard isProtected else { close(data); _ = say("521 Protect it."); return nil }
            guard let identity = habits.isIntercepted ? TestIdentity.other : server.identity,
                  let secure = testTLS.make(data, identity, session: session) else {
                close(data)
                _ = say("522 No handshake.")
                return nil
            }
            server.noteResumption(secure.isResumed)
            if habits.wantsResumption, !secure.isResumed {
                close(data)
                _ = say("522 SSL connection failed; session reuse required.")
                return nil
            }
            return (secure, { close(data) })
        }

        private func sendData(_ all: Data, _ habits: Habits) -> String {
            guard say("150 Here it comes."), let (data, finish) = openData(habits) else { return "" }
            let isSent = data.write(habits.cut.map { Data(all.prefix($0)) } ?? all)
            data.end(goodbye: !habits.isRude)
            finish()
            return isSent ? "226 Done." : "426 Broken off."
        }

        private func list(_ verb: String, _ argument: String, _ habits: Habits) -> String {
            guard (verb == "MLSD") == (habits.style == .machine) else { return "500 Unknown." }
            var rows = server.children(folder).sorted { $0.name.lexicographicallyPrecedes($1.name) }
            var lines: [Data] = []
            switch habits.style {
            case .machine:
                lines = [Data("type=cdir;modify=20260101000000; .".utf8)] + rows.map { Data((machine($0.node) + " ").utf8) + $0.name }
            case .windows:
                guard argument.isEmpty else { return "501 What is \(argument)?" }
                lines = rows.map { Data(Self.windows($0.node, habits.zone).utf8) + $0.name }
            case .unix, .unixWithoutOptions:
                if argument == "-a", habits.style == .unix {
                    lines = [Data("total 8".utf8), Data("drwxr-xr-x    2 0        0            4096 Jan 01  2026 .".utf8),
                             Data("drwxr-xr-x    2 0        0            4096 Jan 01  2026 ..".utf8)]
                } else if !argument.isEmpty {
                    rows = []
                } else {
                    rows.removeAll { $0.name.first == UInt8(ascii: ".") && habits.style == .unix }
                }
                lines += rows.map { Data(Self.unix($0.node, habits.zone).utf8) + $0.name + Data(($0.node.link.map { " -> " + $0 } ?? "").utf8) }
            }
            return sendData(lines.reduce(into: Data()) { $0 += $1 + Data("\r\n".utf8) }, habits)
        }

        private func machine(_ node: Node) -> String {
            let kind = node.isFolder ? "dir" : node.link.map { "OS.unix=slink:\($0)" } ?? "file"
            return "type=\(kind);" + (node.data.map { "size=\($0.count);" } ?? "") + "modify=\(Self.stamp(node.modified));perm=adfrw;"
        }

        private static func format(_ format: String, _ date: Date, _ hours: Int = 0) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: hours * 3600)
            formatter.dateFormat = format
            return formatter.string(from: date)
        }

        private static func stamp(_ date: Date) -> String { format("yyyyMMddHHmmss", date) }

        private static func date(_ text: String) -> Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyyMMddHHmmss"
            return formatter.date(from: text)
        }

        private static func unix(_ node: Node, _ zone: Int) -> String {
            let isRecent = abs(node.modified.timeIntervalSinceNow) < 180 * 86_400
            let kind = node.isFolder ? "d" : node.link == nil ? "-" : "l"
            return "\(kind)rw-r--r--    1 me       Domain Users   \(node.data?.count ?? 4096) " + format(isRecent ? "MMM dd HH:mm" : "MMM dd  yyyy", node.modified, zone) + " "
        }

        private static func windows(_ node: Node, _ zone: Int) -> String {
            format("MM-dd-yy  hh:mma", node.modified, zone)
                + (node.data.map { String($0.count).leftPadded(to: 21) + " " } ?? "       <DIR>          ")
        }
    }
}

extension String {
    fileprivate func leftPadded(to width: Int) -> String { String(repeating: " ", count: max(0, width - count)) + self }
}
