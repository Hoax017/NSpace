import Foundation
import NSpaceContracts

// Private concern: from the bytes of a listing to items. A line that cannot be read is counted, and never guessed at.

/// One item as a server lists it
struct Row: Sendable, Equatable {
    var name = Data()
    var kind = FileEntry.Kind.other
    var size: Int64?
    var modified: Date?
    /// Whether the date is one to tell two versions by
    var isExact = false
    /// Only to the day, so it says nothing about the server's time zone
    var isDayOnly = false
}

struct Listing: Sendable, Equatable {
    static let mostBytes = 64 << 20
    static let mostRows = 500_000

    var rows: [Row] = []
    /// Items left out, since their name is unsafe or their line cannot be read
    var unusable = 0
    /// The folder itself was in the list, which only a server does that shows hidden files too
    var hasDots = false

    private mutating func add(_ row: Row, _ seen: inout Set<Data>) {
        if row.name == Data(".".utf8) || row.name == Data("..".utf8) { return hasDots = true }
        // Two items of one name cannot be told apart
        guard ServerName.isSafe(row.name), seen.insert(row.name).inserted else { return unusable += 1 }
        rows.append(row)
    }

    private static func lines(_ data: Data) -> [Data] {
        data.split(separator: UInt8(ascii: "\n")).map { $0.last == UInt8(ascii: "\r") ? Data($0.dropLast()) : Data($0) }.filter { !$0.isEmpty }
    }

    // MARK: MLSD

    init(machine data: Data) throws {
        var seen: Set<Data> = []
        for line in Self.lines(data) {
            guard rows.count < Self.mostRows else { throw Failure.tooMany }
            guard let (row, isFolderItself) = Self.machineRow(line) else { unusable += 1; continue }
            if !isFolderItself { add(row, &seen) }
        }
    }

    enum Failure: Error { case tooMany, unknownStyle }

    /// "type=file;size=12;modify=20260112103325; name": everything after the first space is the name
    static func machineRow(_ line: Data) -> (row: Row, isFolderItself: Bool)? {
        guard let space = line.firstIndex(of: UInt8(ascii: " ")) else { return nil }
        var row = Row(name: Data(line[line.index(after: space)...])), type: String?, target: String?
        for fact in line[..<space].split(separator: UInt8(ascii: ";")) {
            guard let equals = fact.firstIndex(of: UInt8(ascii: "=")) else { return nil }
            let value = fact[fact.index(after: equals)...]
            switch String(decoding: fact[..<equals], as: UTF8.self).lowercased() {
            case "type":
                let text = String(decoding: value, as: UTF8.self)
                type = text.lowercased()
                // Not in the standard, and common: "OS.unix=slink:/where/it/leads"
                if type!.hasPrefix("os.unix=slink:") { target = String(text.dropFirst("os.unix=slink:".count)) }
            case "size": row.size = Answers.number(value).map(Int64.init)
            case "modify": row.modified = Answers.date(value)
            default: break
            }
        }
        guard let type else { return nil }
        switch type {
        case "file": row.kind = .file
        case "dir", "cdir", "pdir": row.kind = .folder
        case _ where type.hasPrefix("os.unix=slink") || type.hasPrefix("os.unix=symlink"): row.kind = .symlink(target: target)
        default: row.kind = .other
        }
        if row.kind == .folder { row.size = nil }
        row.isExact = row.modified != nil
        return (row, type == "cdir" || type == "pdir")
    }

    // MARK: LIST

    /// `now` fills in the year that the list leaves out. The dates are in the server's time zone, taken for UTC here.
    init(forPeople data: Data, now: Date) throws {
        var seen: Set<Data> = []
        for line in Self.lines(data) {
            guard rows.count < Self.mostRows else { throw Failure.tooMany }
            if let row = Self.unixRow(line, now) ?? Self.dosRow(line) { add(row, &seen) } else if !Self.isTotal(line) { unusable += 1 }
        }
        guard !rows.isEmpty || hasDots || unusable == 0 else { throw Failure.unknownStyle }
    }

    private static func isTotal(_ line: Data) -> Bool {
        let words = String(decoding: line, as: UTF8.self).lowercased().split(separator: " ")
        return words.count == 2 && words[0] == "total" && Int(words[1]) != nil
    }

    private struct Word {
        let text: String
        /// Of the byte after it
        let end: Data.Index
    }

    /// The first words, and where each ends: what follows the date can hold any number of spaces
    private static func words(_ line: Data, _ most: Int) -> [Word] {
        var words: [Word] = [], index = line.startIndex
        while words.count < most {
            guard let start = line[index...].firstIndex(where: { $0 != 32 && $0 != 9 }) else { break }
            index = line[start...].firstIndex { $0 == 32 || $0 == 9 } ?? line.endIndex
            words.append(Word(text: String(decoding: line[start..<index], as: UTF8.self), end: index))
        }
        return words
    }

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// "-rw-r--r--  1 me staff  1234 Jan 12 10:33 name", as `ls -l` writes it. The words before the size differ, and can hold spaces, so
    /// the date is looked for: a number (the size), and then a day in one of three spellings.
    private static func unixRow(_ line: Data, _ now: Date) -> Row? {
        guard let first = line.first, "-dlbcps".utf8.contains(first) else { return nil }
        let words = words(line, 12)
        guard words.count >= 4, words[0].text.utf8.count >= 10, words[0].text.dropFirst().prefix(9).allSatisfy({ "rwxsStTl-".contains($0) }) else { return nil }
        for index in 1..<words.count {
            guard let size = Int64(words[index].text), size >= 0, let (when, isDayOnly, last) = unixDate(words[(index + 1)...], now) else { continue }
            guard last < line.endIndex else { return nil }
            var row = Row(name: Data(line[line.index(after: last)...]), size: size, modified: when, isDayOnly: isDayOnly)
            switch first {
            case UInt8(ascii: "-"): row.kind = .file
            case UInt8(ascii: "d"):
                row.kind = .folder
                row.size = nil
            case UInt8(ascii: "l"):
                // A name can hold the arrow too, but then nothing tells the two parts apart
                guard let arrow = row.name.range(of: Data(" -> ".utf8)) else { return nil }
                row.kind = .symlink(target: String(validating: row.name[arrow.upperBound...], as: UTF8.self))
                row.name = Data(row.name[..<arrow.lowerBound])
            default: row.kind = .other
            }
            return row
        }
        return nil
    }

    private static func unixDate(_ words: ArraySlice<Word>, _ now: Date) -> (Date, isDayOnly: Bool, end: Data.Index)? {
        let words = Array(words.prefix(3))
        guard words.count >= 2 else { return nil }
        // 2026-01-12 10:33
        let iso = words[0].text.split(separator: "-", omittingEmptySubsequences: false).map { Answers.number($0.utf8) }
        if iso.count == 3, let year = iso[0], let month = iso[1], let day = iso[2], let (hour, minute) = clock(words[1].text) {
            return Answers.date(year: year, month: month, day: day, hour: hour, minute: minute).map { ($0, false, words[1].end) }
        }
        // Jan 12 10:33, and 12 Jan 10:33
        guard words.count == 3, let month = (months.firstIndex(of: words[0].text.lowercased()) ?? months.firstIndex(of: words[1].text.lowercased())).map({ $0 + 1 }),
              let day = Answers.number(words[0].text.utf8) ?? Answers.number(words[1].text.utf8) else { return nil }
        if let (hour, minute) = clock(words[2].text) {
            // The year is left out for the last months. A day of slack, for a server that is ahead of this Mac.
            let latest = now + 86_400, current = Calendar(identifier: .gregorian).component(.year, from: latest)
            for year in stride(from: current, to: current - 9, by: -1) {
                if let date = Answers.date(year: year, month: month, day: day, hour: hour, minute: minute), date <= latest { return (date, false, words[2].end) }
            }
            return nil
        }
        guard words[2].text.utf8.count == 4, let year = Answers.number(words[2].text.utf8), let date = Answers.date(year: year, month: month, day: day) else { return nil }
        return (date, true, words[2].end)
    }

    /// 10:33, and 10:33:21
    private static func clock(_ text: String) -> (Int, Int)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Answers.number($0.utf8) }
        guard (2...3).contains(parts.count), let hour = parts[0], let minute = parts[1], hour < 24, minute < 60 else { return nil }
        return (hour, minute)
    }

    /// "01-12-26  10:33AM       <DIR>          name", as Windows writes it: month, day, year
    private static func dosRow(_ line: Data) -> Row? {
        let words = words(line, 3)
        guard words.count == 3 else { return nil }
        let day = words[0].text.split(separator: "-", omittingEmptySubsequences: false).map { Answers.number($0.utf8) }
        guard day.count == 3, let month = day[0], let date = day[1], var year = day[2] else { return nil }
        if year < 100 { year += year < 70 ? 2000 : 1900 }
        let time = words[1].text.uppercased(), half = time.hasSuffix("PM") ? 12 : time.hasSuffix("AM") ? 0 : nil
        guard let (shown, minute) = clock(half == nil ? time : String(time.dropLast(2))) else { return nil }
        var hour = shown
        if let half {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + half
        }
        guard let when = Answers.date(year: year, month: month, day: date, hour: hour, minute: minute), words[2].end < line.endIndex else { return nil }
        var row = Row(modified: when), rest = line[line.index(after: words[2].end)...]
        if words[2].text.hasPrefix("<") {
            // Filled up to where the names begin
            rest = rest.dropFirst(rest.prefix(9).prefix { $0 == 32 }.count)
            row.kind = words[2].text.uppercased() == "<DIR>" ? .folder : .symlink(target: nil)
            if row.kind != .folder, rest.last == UInt8(ascii: "]"), let open = rest.range(of: Data(" [".utf8), options: .backwards) { rest = rest[..<open.lowerBound] }
        } else {
            guard let size = Answers.number(words[2].text.replacingOccurrences(of: ",", with: "").utf8) else { return nil }
            (row.kind, row.size) = (.file, Int64(size))
        }
        row.name = Data(rest)
        return row
    }
}

extension Row {
    func entry(_ location: FileLocation) -> FileEntry {
        var version: ContentVersion?
        // The date of a folder changes with what is in it, and is no version of the folder
        if isExact, kind != .folder, let size, let modified { version = ContentVersion(token: "\(size)@\(Int64(modified.timeIntervalSince1970))", strength: .weak) }
        return FileEntry(location: location, kind: kind, size: size, modified: modified,
                         isHidden: location.remote?.name?.value.utf8.first == UInt8(ascii: "."), version: version)
    }
}
