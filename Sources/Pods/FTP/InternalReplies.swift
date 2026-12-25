import Foundation
import NSpaceContracts

// Private concern: the words of the protocol, without a connection. What a server says is checked and never acted on as text.

enum Command {
    /// CR, LF and NUL end a command or start a second one. 255 begins a Telnet command, which some servers take out of a line.
    static func canHold(_ bytes: Data) -> Bool { !bytes.contains { $0 == 13 || $0 == 10 || $0 == 0 || $0 == 255 } }

    /// The only place where a command is put together
    static func line(_ verb: StaticString, _ argument: Data?) throws -> Data {
        guard argument.map(canHold) != false else { throw FileSystemError(.invalidRequest) }
        return Data("\(verb)".utf8) + (argument.map { Data(" ".utf8) + $0 } ?? Data()) + Data("\r\n".utf8)
    }
}

struct Reply: Sendable, Equatable {
    static let longestLine = 1 << 13
    static let mostLines = 1000

    let code: Int
    /// Without the code in the first and the last one
    let lines: [Data]

    var isDone: Bool { code / 100 == 2 }
    var isBeginning: Bool { code / 100 == 1 }
    var wantsMore: Bool { code / 100 == 3 }
    /// The server knows no such command, or not in this form
    var isUnknown: Bool { [500, 501, 502, 504].contains(code) }

    var text: String { lines.map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ").trimmingCharacters(in: .whitespaces) }

    /// Code of a line, and whether more lines follow
    static func head(_ line: Data) -> (code: Int, goesOn: Bool)? {
        let digits = line.prefix(3)
        guard digits.count == 3, digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
              let code = Int(String(decoding: digits, as: UTF8.self)), (100..<700).contains(code) else { return nil }
        guard line.count > 3 else { return (code, false) }
        switch line[line.startIndex + 3] {
        case UInt8(ascii: " "): return (code, false)
        case UInt8(ascii: "-"): return (code, true)
        default: return nil
        }
    }
}

/// What the server can do, as it says itself (RFC 2389). Unknown features do not count.
struct Facts: Sendable, Equatable {
    /// MLSD and MLST (RFC 3659), with all that NSpace needs of an item
    var hasMachineListing = false
    /// To send when the facts NSpace needs are not on
    var wantedFacts: Data?
    var hasUTF8 = false
    var canRestart = false
    var hasSize = false
    var hasDate = false
    /// MFMT
    var canDate = false

    init() {}

    init(_ reply: Reply) {
        guard reply.isDone else { return }
        for line in reply.lines.dropFirst().dropLast() {
            let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            let parts = text.split(separator: " ", maxSplits: 1).map(String.init), rest = parts.count > 1 ? parts[1].lowercased() : ""
            switch parts.first?.uppercased() {
            case "UTF8": hasUTF8 = true
            case "REST": canRestart = rest.contains("stream")
            case "SIZE": hasSize = true
            case "MDTM": hasDate = true
            case "MFMT": canDate = true
            case "MLST":
                let facts = rest.split(separator: ";").map(String.init)
                let known = Set(facts.map { $0.replacingOccurrences(of: "*", with: "") })
                hasMachineListing = known.isSuperset(of: ["type", "size", "modify"])
                if hasMachineListing, !Set(facts).isSuperset(of: ["type*", "size*", "modify*"]) { wantedFacts = Data("MLST type;size;modify;".utf8) }
            default: break
            }
        }
    }
}

enum Answers {
    /// The port in "229 Entering Extended Passive Mode (|||6446|)". The fields before it could name another host, and are not read.
    static func extendedPort(_ reply: Reply) -> Int? {
        guard reply.code == 229 else { return nil }
        let line = reply.lines.last ?? Data()
        guard let open = line.lastIndex(of: UInt8(ascii: "(")), let close = line[open...].firstIndex(of: UInt8(ascii: ")")) else { return nil }
        let inside = line[line.index(after: open)..<close]
        guard let mark = inside.first, (33...126).contains(mark) else { return nil }
        let fields = inside.split(separator: mark, omittingEmptySubsequences: false)
        guard fields.count == 5, fields[4].isEmpty else { return nil }
        return port(number(fields[3]))
    }

    /// The port in "227 Entering Passive Mode (192,168,1,2,25,46)". The address in it is not used: it is wrong behind many routers,
    /// and a hostile server could send NSpace to somebody else's.
    static func passivePort(_ reply: Reply) -> Int? {
        guard reply.code == 227 else { return nil }
        for run in (reply.lines.last ?? Data()).split(whereSeparator: { !(48...57).contains($0) && $0 != UInt8(ascii: ",") }) {
            let numbers = run.split(separator: UInt8(ascii: ","), omittingEmptySubsequences: false).map { number($0) }
            guard numbers.count == 6 else { continue }
            guard let high = numbers[4], let low = numbers[5], high < 256, low < 256 else { return nil }
            return port(high * 256 + low)
        }
        return nil
    }

    /// Below 1024 are other services of that host, and no server uses them for this
    private static func port(_ number: Int?) -> Int? { number.flatMap { (1024...65_535).contains($0) ? $0 : nil } }

    /// Digits only: `Int` would also take a sign
    static func number(_ bytes: some Collection<UInt8>) -> Int? {
        guard !bytes.isEmpty, bytes.count <= 18, bytes.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return bytes.reduce(0) { $0 * 10 + Int($1 - 48) }
    }

    /// The path in `257 "/home/me" is the current directory`. A quote in it is written twice.
    static func folder(_ reply: Reply) -> Data? {
        guard reply.code == 257, let line = reply.lines.first, let open = line.firstIndex(of: UInt8(ascii: "\"")) else { return nil }
        var path = Data(), index = line.index(after: open)
        while index < line.endIndex {
            if line[index] == UInt8(ascii: "\"") {
                let next = line.index(after: index)
                guard next < line.endIndex, line[next] == UInt8(ascii: "\"") else { return path }
                index = next
            }
            path.append(line[index])
            index = line.index(after: index)
        }
        return nil
    }

    /// "20260112103325" with or without a fraction: the time in UTC that MLSD, MDTM and MFMT share
    static func date(_ bytes: some Collection<UInt8>) -> Date? {
        let digits = Array(bytes.prefix { $0 != UInt8(ascii: ".") })
        guard digits.count == 14, let all = number(digits) else { return nil }
        return date(year: all / 10_000_000_000, month: all / 100_000_000 % 100, day: all / 1_000_000 % 100,
                    hour: all / 10_000 % 100, minute: all / 100 % 100, second: all % 100)
    }

    /// nil for a day that does not exist
    static func date(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0) -> Date? {
        let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...9999).contains(year), (1...12).contains(month), (1...days[month - 1]).contains(day), (0...23).contains(hour), (0...59).contains(minute),
              (0...60).contains(second) else { return nil }
        // Days since 1970, counted in years that begin in March
        let y = month > 2 ? year : year - 1, m = (month + 9) % 12
        let count = 365 * y + y / 4 - y / 100 + y / 400 + (m * 306 + 5) / 10 + day - 1 - 719_468
        return Date(timeIntervalSince1970: Double(count * 86_400 + hour * 3600 + minute * 60 + second))
    }

    static func text(of date: Date) -> Data? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = calendar.dateComponents([.era, .year, .month, .day, .hour, .minute, .second], from: date)
        guard parts.era == 1, let year = parts.year, (1...9999).contains(year) else { return nil }
        return Data(String(format: "%04d%02d%02d%02d%02d%02d", year, parts.month!, parts.day!, parts.hour!, parts.minute!, parts.second!).utf8)
    }
}

extension Reply {
    /// Texts that leave no doubt. With any other, NSpace looks for itself. The text only spares that look.
    var saysMissing: Bool {
        let text = text.lowercased()
        return ["no such file", "not found", "does not exist", "doesn't exist", "cannot find the"].contains { text.contains($0) }
    }

    /// A refused connection, or a refused sign-in that has nothing to do with the password
    var saysCrowded: Bool {
        let text = text.lowercased()
        return code == 421 || ["too many", "maximum", "max clients", "already connected", "connection limit"].contains { text.contains($0) }
    }

    /// What the code alone says. 550 stands for everything from "missing" to "not allowed".
    func error(at location: FileLocation) -> FileSystemError {
        let code: FileSystemError.Code = switch self.code {
        case 421, 425, 426: .interrupted
        case 452, 552: .quotaExceeded
        case 500, 501, 502, 504: .unsupported
        case 530, 532, 550: saysMissing ? .notFound : .permissionDenied
        case 553: .invalidName
        default: .serverFailure
        }
        return FileSystemError(code, at: location, detail: text.isEmpty ? nil : text)
    }
}
