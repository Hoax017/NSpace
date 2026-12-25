import Foundation
import NSpaceContracts
import Testing
@testable import FTP

/// What a server says, without a server. The lists are written after public documentation, not copied from real servers.
@Suite struct FTPParsingTests {
    private func reply(_ code: Int, _ lines: String...) -> Reply { Reply(code: code, lines: lines.map { Data($0.utf8) }) }
    private func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    @Test func aCodeIsThreeDigitsAndASpaceOrAHyphen() {
        #expect(Reply.head(Data("220 Hi".utf8))! == (220, false))
        #expect(Reply.head(Data("220-Hi".utf8))! == (220, true))
        #expect(Reply.head(Data("220".utf8))! == (220, false))
        for line in ["", "22", "2200", "22a x", " 220 x", "099 x", "700 x", "220xHi", "+20 x", "SSH-2.0"] { #expect(Reply.head(Data(line.utf8)) == nil, "\(line)") }
    }

    @Test func aCommandCannotHoldASecondOne() throws {
        #expect(try Command.line("CWD", Data("/a b".utf8)) == Data("CWD /a b\r\n".utf8))
        for bad: [UInt8] in [[13], [10], [0], [255], [13, 10]] {
            #expect(throws: FileSystemError.self) { try Command.line("CWD", Data("/a".utf8) + Data(bad) + Data("DELE b".utf8)) }
        }
    }

    @Test func onlyThePortOfAnAnswerCounts() {
        #expect(Answers.extendedPort(reply(229, "Extended (|||6446|)")) == 6446)
        #expect(Answers.extendedPort(reply(229, "Extended (|1|8.8.8.8|6446|)")) == 6446)
        #expect(Answers.extendedPort(reply(229, "Extended (!!!6446!)")) == 6446)
        for text in ["Extended", "(|||22|)", "(|||0|)", "(|||70000|)", "(|||-6446|)", "(||6446|)", "(|||6446|x|)", "(|||6446", "()", ")("] {
            #expect(Answers.extendedPort(reply(229, text)) == nil, "\(text)")
        }
        #expect(Answers.extendedPort(reply(200, "(|||6446|)")) == nil)

        #expect(Answers.passivePort(reply(227, "Passive (8,8,8,8,25,46).")) == 25 * 256 + 46)
        #expect(Answers.passivePort(reply(227, "Passive 8,8,8,8,25,46")) == 25 * 256 + 46)
        for text in ["Passive", "(1,2,3,4,0,22)", "(1,2,3,4,256,1)", "(1,2,3,4,5)", "(1,2,3,4,5,6,7)", "(1,2,3,4,,46)", "(1,2,3,4,99999999999999999999,1)"] {
            #expect(Answers.passivePort(reply(227, text)) == nil, "\(text)")
        }
    }

    @Test func aFolderIsInQuotes() {
        #expect(Answers.folder(reply(257, "\"/home/me\" is current")) == Data("/home/me".utf8))
        #expect(Answers.folder(reply(257, "\"/a \"\"b\"\"\" is current")) == Data("/a \"b\"".utf8))
        #expect(Answers.folder(reply(257, "/home/me")) == nil)
        #expect(Answers.folder(reply(257, "\"/home")) == nil)
    }

    @Test func datesAreCheckedAndGoBothWays() {
        #expect(Answers.date("20260112103325".utf8) == utc(2026, 1, 12, 10, 33, 25))
        #expect(Answers.date("20240229000000.123".utf8) == utc(2024, 2, 29))
        #expect(Answers.date("19690720201740".utf8) == utc(1969, 7, 20, 20, 17, 40))
        #expect(Answers.date("20001231235959".utf8) == utc(2000, 12, 31, 23, 59, 59))
        for text in ["20250229000000", "20260001000000", "20261301000000", "20260100000000", "20260101240000", "20260101006000", "2026010100000", "202601010000000", "", "2026010100000x"] {
            #expect(Answers.date(text.utf8) == nil, "\(text)")
        }
        #expect(Answers.text(of: utc(2026, 1, 12, 10, 33, 25)) == Data("20260112103325".utf8))
    }

    @Test func featuresAreReadWithCare() {
        let all = Facts(reply(211, "Features:", " MLST type*;size*;modify*;perm;", " REST STREAM", " utf8", " MFMT", " SIZE", " MDTM", "End"))
        #expect(all.hasMachineListing && all.canRestart && all.hasUTF8 && all.canDate && all.hasSize && all.hasDate && all.wantedFacts == nil)
        #expect(Facts(reply(211, "Features:", " MLST type*;size;modify*;", "End")).wantedFacts != nil, "one is there but off")
        #expect(!Facts(reply(211, "Features:", " MLST type*;perm*;", "End")).hasMachineListing, "without the size")
        #expect(Facts(reply(500, "What?")) == Facts())
    }

    // MARK: MLSD

    private func machine(_ line: String) -> Row? { Listing.machineRow(Data(line.utf8))?.row }

    @Test func machineLines() {
        #expect(machine("type=file;size=12;modify=20260112103325; a  b;c=d ") ==
            Row(name: Data("a  b;c=d ".utf8), kind: .file, size: 12, modified: utc(2026, 1, 12, 10, 33, 25), isExact: true))
        #expect(machine("Type=dir;Size=4096;Modify=20260112103325; x")?.size == nil)
        #expect(machine("type=OS.unix=slink:/a/b; x")?.kind == .symlink(target: "/a/b"))
        #expect(machine("type=OS.unix=chr-1/2; x")?.kind == .other)
        #expect(machine("type=file;size=-1;modify=yesterday; x") == Row(name: Data("x".utf8), kind: .file))
        #expect(machine("size=1; x") == nil, "no type")
        #expect(machine("type=file;size=1;") == nil, "no name")
        #expect(machine("garbage; x") == nil)
    }

    @Test func unsafeAndDoubleNamesAreCountedAndNotShown() throws {
        var data = Data()
        for name in ["good", "a/b", "good", "..", "", "nul\0", "cr\rx"] { data += Data("type=file;size=1;modify=20260101000000; \(name)\r\n".utf8) }
        data += Data("type=file; ".utf8) + Data([0xFF, 0xFE]) + Data("\r\ntype=file; caf".utf8) + Data([0xE9]) + Data("\r\nnonsense\r\n".utf8)
        let listing = try Listing(machine: data)
        #expect(listing.rows.map(\.name) == [Data("good".utf8), Data("caf".utf8) + Data([0xE9])])
        #expect(listing.unusable == 7)
    }

    // MARK: LIST

    private func people(_ line: String, _ now: Date) throws -> Row? { try Listing(forPeople: Data((line + "\r\n").utf8), now: now).rows.first }

    @Test func unixLines() throws {
        let now = utc(2026, 3, 10, 12)
        let file = try people("-rw-r--r--    1 me       staff        1234 Jan 12 10:33 a  b", now)
        #expect(file == Row(name: Data("a  b".utf8), kind: .file, size: 1234, modified: utc(2026, 1, 12, 10, 33)))
        #expect(try people("-rw-r--r-- 1 me staff 1234 Nov 12 10:33 x", now)?.modified == utc(2025, 11, 12, 10, 33), "the last November")
        #expect(try people("-rw-r--r-- 1 me staff 1234 Mar 11 01:00 x", now)?.modified == utc(2026, 3, 11, 1), "a server that is ahead")
        #expect(try people("-rw-r--r-- 1 me staff 1234 Feb 29 10:00 x", now)?.modified == utc(2024, 2, 29, 10), "the last year that had one")
        let old = try people("drwxr-xr-x+ 2 me Domain Users 4096 Jan 12  2019 x", now)
        #expect(old == Row(name: Data("x".utf8), kind: .folder, modified: utc(2019, 1, 12), isDayOnly: true))
        #expect(try people("lrwxrwxrwx 1 0 0 4 Jan 12 10:33 link -> /a/b", now).map { [$0.kind == .symlink(target: "/a/b"), $0.name == Data("link".utf8)] } == [true, true])
        #expect(try people("-rw-r--r-- 1 me 2024 1234 2026-01-12 10:33 x", now)?.size == 1234, "a group that is a number")
        #expect(try people("-rw-r--r-- 1 me staff 1234 12 Jan 10:33 x", now)?.modified == utc(2026, 1, 12, 10, 33))
        #expect(try people("-rw-r--r-- 1 me staff 1234 Jan 12 10:33  leading space", now)?.name == Data(" leading space".utf8))
        #expect(try people("brw-r--r-- 1 me staff 8, 1 Jan 12 10:33 disk", now)?.kind == .other)
    }

    @Test func windowsLines() throws {
        let now = utc(2026, 3, 10)
        #expect(try people("01-12-26  10:33AM       <DIR>          a  b", now) == Row(name: Data("a  b".utf8), kind: .folder, modified: utc(2026, 1, 12, 10, 33)))
        #expect(try people("01-12-2026  12:05PM                 1234 x y", now) == Row(name: Data("x y".utf8), kind: .file, size: 1234, modified: utc(2026, 1, 12, 12, 5)))
        #expect(try people("01-12-99  12:05AM                 1 x", now)?.modified == utc(1999, 1, 12, 0, 5))
        #expect(try people("01-12-26  10:33AM    <SYMLINKD>     there [C:\\x]", now)?.name == Data("there".utf8))
    }

    @Test func aListNobodyKnowsIsRefusedAndABadLineIsCounted() throws {
        #expect(throws: Listing.Failure.unknownStyle) { try Listing(forPeople: Data("+i8388621.48594,m825718503,r,s280,\tdjb.html\r\n".utf8), now: .now) }
        let mixed = try Listing(forPeople: Data("total 4\r\n-rw-r--r-- 1 me staff 1 Jan 12 10:33 x\r\nls: cannot open y\r\n-rw-r--r-- 1 me staff 1 Foo 99 10:33 z\r\n".utf8), now: .now)
        #expect(mixed.rows.count == 1 && mixed.unusable == 2)
        #expect(try Listing(forPeople: Data(), now: .now).rows.isEmpty)
        #expect(try Listing(forPeople: Data("total 0\r\n".utf8), now: .now).unusable == 0)
    }

    @Test func aNameKeepsItsBytes() {
        let latin = Data("caf".utf8) + Data([0xE9]), component = ServerName.component(latin)
        #expect(component?.id != nil && component.flatMap(ServerName.bytes) == latin)
        #expect(ServerName.component(Data("café".utf8))?.id == nil)
        // An id from a file on this Mac, that no server gave
        for id in ["bytes:" + Data("../x".utf8).base64EncodedString(), "bytes:" + Data("a\r\nDELE b".utf8).base64EncodedString(), "bytes:?", "other",
                   "bytes:" + Data("plain".utf8).base64EncodedString()] {
            #expect(ServerName.bytes(.init(name: RemoteName("x")!, id: ItemID(rawValue: id))) == nil, "\(id)")
        }
    }
}
