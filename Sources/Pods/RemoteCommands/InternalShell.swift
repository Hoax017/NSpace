import Foundation
import NSpaceSSH

// Private concern: what is sent to the server, so that nothing but the user's text is ever read as a command.
//
// The login shell gets one fixed line, which starts /bin/sh and has it work out a sum. Only when the sum comes back, NSpace sends
// the command, on the standard input. So a server without such a shell never sees any of it, and it is in no list of processes,
// neither here nor there: sh reads it, and its argument is the fixed line.

enum Shell {
    /// Where the items go in the text of the user
    static let items = "\"$@\""

    /// One word for a POSIX shell, which stands for exactly these bytes. nil for NUL, which no argument can hold.
    /// Between single quotes every byte stands for itself, except the single quote.
    static func quoted(_ word: Data) -> Data? {
        guard !word.contains(0) else { return nil }
        let quote = UInt8(ascii: "'")
        var out = Data([quote])
        for byte in word {
            if byte == quote { out.append(contentsOf: Array(#"'\''"#.utf8)) } else { out.append(byte) }
        }
        out.append(quote)
        return out
    }

    /// The text with a place for the items: where the user wrote "$@", else at its end. nil when that could split them up, or run them.
    static func placesItems(_ text: String) -> String? {
        let rest = text.replacingOccurrences(of: items, with: "")
        guard !["$@", "$*", "${@", "${*"].contains(where: rest.contains) else { return nil }
        if rest != text { return text }
        guard let last = text.last, !";&|({!".contains(last) else { return nil }
        return text + " " + items
    }

    /// `./name` for what is in the folder, and the whole path for the rest. Neither begins with a dash.
    static func argument(_ path: Data, from folder: Data) -> Data {
        let base = folder == ServerPath.root ? folder : folder + ServerPath.root
        guard path.count > base.count, path.starts(with: base) else { return path }
        return Data("./".utf8) + path.dropFirst(base.count)
    }
}

/// The words of one run. Random, so that no output can pass for them.
struct Script {
    /// Before a word to NSpace in the output of the command. The first byte is rare in text, which makes it quick to look for.
    static let separator: UInt8 = 0x1E

    /// The answer that proves a shell. It is not in what is sent, so a device that only repeats what it gets is not taken for one.
    let ready: Data
    /// For the login shell, which can be any: a word it has to know, and one argument in single quotes without anything special
    let greeting: String
    /// Starts each word to NSpace once the command runs
    let mark: Data
    let body: Data

    init(_ command: RemoteCommand) throws {
        let word = Self.random(), end = "end" + Self.random(), secret = Self.random()
        let a = Int.random(in: 1000...9999), b = Int.random(in: 1000...9999)
        ready = Data("nspace\(word)x\(a + b)\n".utf8)
        greeting = "exec /bin/sh -c 'echo nspace\(word)x$((\(a)+\(b))); IFS= read -r l && eval \"$l\"'"
        mark = Data([Self.separator]) + Data((secret + " ").utf8)

        let typed = command.arguments.isEmpty ? command.text : Shell.placesItems(command.text)
        guard let folder = Shell.quoted(command.folderPath), let typed, let text = Shell.quoted(Data(typed.utf8)) else {
            throw RemoteCommand.Problem.place
        }
        var body = Data()
        func add(_ text: String) { body.append(contentsOf: Array(text.utf8)) }
        // The first line makes sh read up to the last one before it runs anything. When the connection ends in between, nothing runs.
        // The quotes are read in the C locale: where a character can take two bytes, some shells let half a one swallow a quote.
        add(#"h=${LC_ALL+x}; o=${LC_ALL-}; LC_ALL=C; n=$(printf "\nx"); n=${n%x}; s=; while :; do IFS= read -r l || exit 125; "#)
        add(#"case $l in "# + end + #") break;; esac; s=$s$l$n; done; eval "$s""# + "\n")
        add("cd ")
        body.append(folder)
        add(" 2>/dev/null || { printf '\\036%s folder\\n' \(secret); exit 126; }\nset --")
        for argument in command.arguments {
            guard let word = Shell.quoted(argument) else { throw RemoteCommand.Problem.place }
            add(" ")
            body.append(word)
        }
        add("\nnspace_command=")
        body.append(text)
        add("\nif [ -n \"$h\" ]; then LC_ALL=$o; else unset LC_ALL; fi\nunset h o n l s\n")
        // eval keeps an open quote or a stray bracket in the text to itself, and the brackets do so for `exit`
        add("( eval \"$nspace_command\" ) </dev/null\nprintf '\\036%s end %s\\n' \(secret) \"$?\"\n\(end)\n")
        self.body = body
    }

    private static func random() -> String {
        (0..<4).map { _ in String(UInt32.random(in: .min ... .max), radix: 16) }.joined()
    }
}

/// Takes the words to NSpace out of the output
struct MarkReader {
    enum Piece: Equatable {
        case output(Data)
        case word(String)
    }

    private static let longestWord = 32
    private let mark: [UInt8]
    /// The beginning of what may become a mark
    private var held: [UInt8] = []

    init(_ mark: Data) { self.mark = Array(mark) }

    mutating func read(_ data: Data) -> [Piece] {
        let bytes = held + data
        held = []
        var pieces: [Piece] = [], start = 0, position = 0
        func output(to end: Int) { if end > start { pieces.append(.output(Data(bytes[start..<end]))) } }
        while let found = bytes[position...].firstIndex(of: Script.separator) {
            let rest = bytes[found...]
            if rest.count < mark.count ? mark.starts(with: rest) : rest.starts(with: mark) {
                let word = rest.dropFirst(mark.count)
                if let end = word.prefix(Self.longestWord).firstIndex(of: UInt8(ascii: "\n")) {
                    output(to: found)
                    pieces.append(.word(String(decoding: word[..<end], as: UTF8.self)))
                    start = end + 1
                    position = start
                    continue
                }
                if word.count < Self.longestWord {
                    output(to: found)
                    held = Array(rest)
                    return pieces
                }
            }
            position = found + 1
        }
        output(to: bytes.count)
        return pieces
    }

    /// What was held back and never became a mark
    mutating func rest() -> Data {
        defer { held = [] }
        return Data(held)
    }
}

public enum CommandHints {
    /// Whether these last words are those of a program that found no terminal
    public static func wantsTerminal(_ errors: String) -> Bool {
        let text = errors.lowercased()
        return ["not a terminal", "not to a terminal", "not from a terminal", "not a tty", "terminal is required", "opening terminal", "term environment variable",
                "tty get", "no tty present", "connected to a terminal"].contains(where: text.contains)
    }
}
