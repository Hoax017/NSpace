import Foundation
import NSpaceTestSupport
import Testing
@testable import RemoteCommands

private func cleaned(_ data: Data, by count: Int = .max) -> String {
    var cleaner = OutputCleaner(), out = "", rest = data[...]
    while !rest.isEmpty {
        out += cleaner.clean(Data(rest.prefix(count)))
        rest = rest.dropFirst(count)
    }
    return out + cleaner.finish()
}

@Suite struct OutputCleanerTests {
    /// Whole, and one byte at a time
    @Test(arguments: [
        ("plain\ttext\n", "plain\ttext\n"),
        ("\u{1B}[1;31mred\u{1B}[0m", "red"),
        ("\u{1B}]0;title\u{07}a", "a"),
        ("\u{1B}]8;;https://example.com\u{1B}\\link\u{1B}]8;;\u{1B}\\", "link"),
        ("\u{1B}P1$r0m\u{1B}\\b", "b"),
        ("\u{1B}(Bc\u{1B}=d\u{1B}cE", "cdE"),
        ("\u{1B}[2J\u{1B}[H\u{1B}[?1049hx", "x"),
        ("\u{1B}[31\nnext", "\nnext"),
        ("\u{1B}]0;cut off\nnext", "\nnext"),
        ("\u{1B}\u{1B}[31mx", "x"),
        ("\u{1B}]52;c;cm0gLXJm\u{1B}[31m\u{07}z", "z"),
        ("a\r\nb\rc\r\r\nd", "a\nb\nc\n\nd"),
        ("a\u{08}b\0c\u{07}\u{7F}", "a␈b␀c␇␡"),
        ("é日👩‍👩‍👧\u{1B}[0mé", "é日👩‍👩‍👧é"),
        ("a\u{202E}b\u{9B}31mc\u{200B}\u{2028}", "a<U+202E>b<U+009B>31mc<U+200B><U+2028>"),
    ])
    func onlyTextIsLeft(_ raw: String, _ text: String) {
        #expect(cleaned(bytes(raw)) == text)
        #expect(cleaned(bytes(raw), by: 1) == text)
        #expect(cleaned(bytes(raw), by: 3) == text)
    }

    @Test func bytesThatAreNoTextAreMarked() {
        #expect(cleaned(Data([0x61, 0xFF, 0x62])) == "a\u{FFFD}b")
        #expect(cleaned(Data([0x61, 0xE2, 0x82])).hasPrefix("a\u{FFFD}"))
        #expect(cleaned(Data([0xE2, 0x82, 0x61]), by: 1).hasSuffix("a"))
        #expect(cleaned(Data([0x80, 0x80, 0x80, 0x80, 0x61]), by: 1).hasSuffix("a"))
    }

    /// Whatever comes, no control character is left, and a sequence without an end hides at most 4 KB
    @Test func nothingGetsThrough() {
        for _ in 0..<200 {
            let noise = Data((0..<2000).map { _ in Bool.random() ? UInt8.random(in: 0...255) : [0x1B, 0x5B, 0x5D, 0x50, 0x07, 0x5C, 0x0D, 0xC2, 0x9B].randomElement()! })
            let text = cleaned(noise, by: Int.random(in: 1...300))
            #expect(!text.unicodeScalars.contains { $0.value < 0x20 && $0 != "\n" && $0 != "\t" || (0x7F...0x9F).contains($0.value) || $0.value == 0x202E })
        }
        let endless = bytes("\u{1B}]0;" + String(repeating: "x", count: 10_000) + "seen")
        #expect(cleaned(endless).hasSuffix("seen"))
    }

    @Test func anEndlessLineIsBroken() {
        for by in [Int.max, 1000] {
            let lines = cleaned(bytes(String(repeating: "é", count: 40_000)), by: by).split(separator: "\n")
            #expect(lines.count == 3 && lines.allSatisfy { $0.count <= OutputCleaner.longestLine })
            #expect(lines.reduce(0) { $0 + $1.count } == 40_000)
        }
    }
}

@Suite struct CommandOutputTests {
    /// A reader that follows the updates always has what is kept, however the text came
    @Test func aReaderKeepsUp() {
        let output = CommandOutput(limit: 1000)
        var shown = "", all = ""
        for round in 0..<500 {
            for _ in 0..<Int.random(in: 1...4) {
                let text = String(repeating: ["a", "é", "👩"].randomElement()!, count: Int.random(in: 1...150)) + "\(round)\n"
                all += text
                output.append(bytes(text), from: Bool.random() ? .output : .errors)
            }
            let update = output.take()
            shown = String(decoding: Array(shown.utf16.dropFirst(update.dropped)), as: UTF16.self) + update.added.map(\.text).joined()
            #expect(all.hasSuffix(shown))
            #expect(shown.utf16.count <= 1000 + 700)
            #expect(update.isCut == (shown != all))
        }
        #expect(output.take().isEmpty)
    }

    @Test func aFloodIsBounded() {
        let output = CommandOutput(limit: 100_000), line = bytes(String(repeating: "y\n", count: 32_000))
        for _ in 0..<100 { output.append(line, from: .output) }
        #expect(output.take().added.reduce(0) { $0 + $1.length } <= 100_000 + 1 << 16)
        // Two streams that take turns make many pieces
        for number in 0..<20_000 { output.append(bytes("x"), from: number % 2 == 0 ? .output : .errors) }
        #expect(output.take().added.count <= 4096)
    }

    @Test func newsComeOnceUntilTheyAreTaken() {
        final class Count: @unchecked Sendable { var value = 0 }
        let output = CommandOutput(), count = Count()
        output.append(bytes("early"), from: .output)
        output.onNews { count.value += 1 }
        output.append(bytes("more"), from: .errors)
        #expect(count.value == 1)
        #expect(output.take().added == [.init(stream: .output, text: "early", length: 5), .init(stream: .errors, text: "more", length: 4)])
        output.append(bytes("again"), from: .output)
        #expect(count.value == 2)
    }
}
