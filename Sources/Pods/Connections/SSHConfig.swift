import Foundation

/// A host from an SSH configuration: its address, and the path of its key. Never the key.
public struct SSHConfigHost: Sendable, Equatable {
    public let alias: String
    public let host: String
    public let port: Int?
    /// Empty = the configuration names none
    public let user: String
    public let identityPath: String?

    /// `localUser` is who ssh would log in as when the configuration names nobody
    public func connection(localUser: String) -> SavedConnection {
        SavedConnection(name: alias, host: host, port: port, user: user.isEmpty ? localUser : user,
                        options: .sftp(SFTPOptions(authentication: identityPath == nil ? .agent : .key, identityPath: identityPath ?? "")))
    }
}

/// Reads HostName, Port, User and IdentityFile, and drops everything else unread. Only on the user's request.
public struct SSHConfig: Sendable, Equatable {
    public let hosts: [SSHConfigHost]
    /// The file has Include or Match lines, whose settings are not followed
    public let isPartial: Bool

    public static let maxBytes = 1_000_000

    public static func read(from url: URL) throws -> SSHConfig {
        func failure(_ why: LocalizedStringResource) -> ConnectionError {
            ConnectionError(.unreadableFile, "“\(url.path)” could not be read: \(why)")
        }
        let data: Data
        do {
            // Opening a pipe would wait forever
            let file = url.resolvingSymlinksInPath()
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw failure("it is not a file.") }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }   // read-only handle: closing cannot lose data
            data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        } catch let error as ConnectionError {
            throw error
        } catch CocoaError.fileReadNoSuchFile {
            throw ConnectionError(.notFound, "There is no SSH configuration at “\(url.path)”.")
        } catch {
            throw failure("\(error.localizedDescription)")
        }
        guard data.count <= maxBytes else { throw failure("it is too large to be an SSH configuration.") }
        return SSHConfig(parsing: String(decoding: data, as: UTF8.self))
    }

    private struct Block {
        /// nil = a Match block, which applies to nothing here
        let patterns: [String]?
        var settings: [(key: String, value: String)] = []
    }

    public init(parsing text: String) {
        var blocks = [Block(patterns: ["*"])]
        var partial = false
        for line in text.split(whereSeparator: \.isNewline) {
            let words = Self.words(line)
            guard let key = words.first?.lowercased(), words.count > 1 else { continue }
            switch key {
            case "host": blocks.append(Block(patterns: Array(words.dropFirst())))
            case "match":
                blocks.append(Block(patterns: nil))
                partial = true
            case "include": partial = true
            case "hostname", "port", "user", "identityfile": blocks[blocks.count - 1].settings.append((key, words[1]))
            default: break
            }
        }
        var seen = Set<String>()
        let aliases = blocks.dropFirst().compactMap(\.patterns).joined()
            .filter { !$0.contains { "*?!".contains($0) } && seen.insert($0).inserted }
        hosts = aliases.map { Self.host($0, in: blocks) }
        isPartial = partial
    }

    /// As ssh does it: the first value found wins, over every block that matches
    private static func host(_ alias: String, in blocks: [Block]) -> SSHConfigHost {
        var found: [String: String] = [:]
        for block in blocks where matches(alias, block.patterns ?? []) {
            for setting in block.settings where found[setting.key] == nil { found[setting.key] = setting.value }
        }
        let host = found["hostname"].map { expand($0, ["h": alias]) ?? $0 } ?? alias
        let user = found["user"] ?? ""
        return SSHConfigHost(alias: alias, host: host, port: found["port"].flatMap { Int($0) }, user: user,
                             identityPath: found["identityfile"].flatMap { path in
            guard path.lowercased() != "none" else { return nil }
            var tokens = ["h": host, "d": "~", "u": NSUserName()]
            if !user.isEmpty { tokens["r"] = user }
            guard let full = expand(path, tokens) else { return nil }
            // ssh reads a relative path from the current folder, which means nothing here
            return full.hasPrefix("/") || full.hasPrefix("~/") ? full : nil
        })
    }

    /// nil when the text has a token that is not known here
    private static func expand(_ text: String, _ tokens: [String: String]) -> String? {
        var result = "", rest = Substring(text)
        while let percent = rest.firstIndex(of: "%") {
            result += rest[..<percent]
            rest = rest[percent...].dropFirst()
            guard let token = rest.popFirst() else { return nil }
            if token == "%" { result += "%" } else if let value = tokens[String(token)] { result += value } else { return nil }
        }
        return result + rest
    }

    private static func matches(_ alias: String, _ patterns: [String]) -> Bool {
        var matched = false
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                if glob(Array(alias), Array(pattern.dropFirst())) { return false }
            } else if glob(Array(alias), Array(pattern)) {
                matched = true
            }
        }
        return matched
    }

    /// * and ? only. Backtracks to the last star, so it cannot blow up on a hostile pattern.
    private static func glob(_ text: [Character], _ pattern: [Character]) -> Bool {
        var t = 0, p = 0, star: Int?, mark = 0
        while t < text.count {
            if p < pattern.count, pattern[p] == "*" {
                star = p
                mark = t
                p += 1
            } else if p < pattern.count, pattern[p] == "?" || pattern[p] == text[t] {
                t += 1
                p += 1
            } else if let star {
                mark += 1
                t = mark
                p = star + 1
            } else {
                return false
            }
        }
        return pattern[p...].allSatisfy { $0 == "*" }
    }

    /// `Key value`, `Key=value`, "quoted words", and # to the end of the line
    private static func words(_ line: Substring) -> [String] {
        var words: [String] = [], current = "", quoted = false, open = false
        func close() {
            if open { words.append(current) }
            current = ""
            open = false
        }
        for character in line {
            if character == "\"" {
                quoted.toggle()
                open = true
            } else if quoted {
                current.append(character)
            } else if character == "#", !open {
                break
            } else if character.isWhitespace || (character == "=" && (words.isEmpty || (words.count == 1 && !open))) {
                close()
            } else {
                current.append(character)
                open = true
            }
        }
        close()
        return words
    }
}
