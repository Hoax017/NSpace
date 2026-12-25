import Foundation

/// What a command writes, as text that is safe to show, and never more of it than fits. Whoever shows it takes the changes at its
/// own pace; meanwhile old text makes room for new, so a flood costs neither memory nor time on the main thread.
public final class CommandOutput: @unchecked Sendable {
    public enum Stream: Sendable, Equatable { case output, errors }

    public struct Piece: Sendable, Equatable {
        public let stream: Stream
        public let text: String
        /// In UTF-16 units, as the text views of macOS count
        public let length: Int
    }

    public struct Update: Sendable, Equatable {
        /// How much of what was taken before is no longer kept. It goes from the beginning.
        public var dropped = 0
        public var added: [Piece] = []
        /// Something is missing at the beginning, now or since an earlier update
        public var isCut = false
        public init() {}
        public var isEmpty: Bool { dropped == 0 && added.isEmpty }
    }

    /// The text that is kept, in UTF-16 units. A little more can stay, since only whole pieces go.
    public static let limit = 1_000_000
    private static let mostPieces = 4096

    private let lock = NSLock()
    private let limit: Int
    private var cleaners: (output: OutputCleaner, errors: OutputCleaner) = (OutputCleaner(), OutputCleaner())
    private var pieces: ArraySlice<Piece> = []
    /// How many of them were taken
    private var taken = 0
    private var length = 0
    private var dropped = 0
    private var isCut = false
    private var hasNews = false
    private var tell: (@Sendable () -> Void)?

    public init(limit: Int = CommandOutput.limit) { self.limit = limit }

    /// Called from any thread when there is something to take, and then not again before `take`
    public func onNews(_ tell: @escaping @Sendable () -> Void) {
        let isLate = lock.withLock {
            self.tell = tell
            return hasNews
        }
        if isLate { tell() }
    }

    /// What changed since the last call. For one reader.
    public func take() -> Update {
        lock.withLock {
            defer {
                taken = pieces.count
                dropped = 0
                hasNews = false
            }
            var update = Update()
            (update.dropped, update.added, update.isCut) = (dropped, Array(pieces.dropFirst(taken)), isCut)
            return update
        }
    }

    func append(_ data: Data, from stream: Stream) {
        add(stream) { $0.clean(data) }
    }

    /// Nothing follows, so half a character at the end is shown as one that cannot be read
    func close() {
        add(.output) { $0.finish() }
        add(.errors) { $0.finish() }
    }

    private func add(_ stream: Stream, _ clean: (inout OutputCleaner) -> String) {
        let news = lock.withLock { () -> (@Sendable () -> Void)? in
            let text = stream == .output ? clean(&cleaners.output) : clean(&cleaners.errors)
            guard !text.isEmpty else { return nil }
            append(text, stream)
            guard !hasNews else { return nil }
            hasNews = true
            return tell
        }
        news?()
    }

    private func append(_ text: String, _ stream: Stream) {
        let count = text.utf16.count
        length += count
        // What was taken stays as it is
        if pieces.count > taken, let last = pieces.last, last.stream == stream, last.length + count <= 1 << 16 {
            pieces[pieces.endIndex - 1] = Piece(stream: stream, text: last.text + text, length: last.length + count)
        } else {
            pieces.append(Piece(stream: stream, text: text, length: count))
        }
        while pieces.count > 1, length > limit || pieces.count > Self.mostPieces, let first = pieces.first {
            pieces.removeFirst()
            length -= first.length
            isCut = true
            guard taken > 0 else { continue }
            taken -= 1
            dropped += first.length
        }
    }
}

/// Turns the bytes of a command into text that only is text: escape sequences are taken out, other control characters and those
/// that change the direction of text are written as symbols, and what is no UTF-8 as U+FFFD. Sequences and characters may be cut
/// anywhere between two calls. NSpace is no terminal, so a carriage return alone starts a new line.
struct OutputCleaner {
    /// After this many characters a line is broken, for the text view, which lays out whole lines
    static let longestLine = 16_384
    /// A sequence that does not end is given up, and what follows is text again
    private static let longestSequence = 4096

    private enum State {
        case text
        case escape
        /// ESC [
        case control(Int)
        /// ESC ] and others that carry a string, up to BEL or ESC \
        case string(Int)
        case stringEscape(Int)
        /// ESC and what comes before its last letter, such as ESC ( B
        case intermediate
    }

    private var state = State.text
    private var lastWasReturn = false
    private var lineLength = 0
    /// Of a character whose last bytes have not come yet
    private var unfinished: [UInt8] = []

    mutating func clean(_ data: Data) -> String {
        var kept = unfinished
        kept.reserveCapacity(unfinished.count + data.count)
        unfinished = []
        var isPlain = kept.isEmpty
        for byte in data {
            // Nearly all bytes, in nearly all output
            if case .text = state, byte >= 0x20, byte != 0x7F {
                if byte >= 0x80 { isPlain = false }
                lastWasReturn = false
                kept.append(byte)
            } else {
                take(byte, &kept)
                if kept.last ?? 0 >= 0x80 { isPlain = false }
            }
        }
        if !isPlain { keepUnfinished(&kept) }
        return broken(isPlain ? String(decoding: kept, as: UTF8.self) : Self.visible(String(decoding: kept, as: UTF8.self)))
    }

    mutating func finish() -> String {
        defer { unfinished = [] }
        return broken(String(decoding: unfinished, as: UTF8.self))
    }

    private mutating func take(_ byte: UInt8, _ kept: inout [UInt8]) {
        switch state {
        case .text:
            break
        case .escape:
            switch byte {
            case 0x5B: return state = .control(0)                               // [
            case 0x5D, 0x50, 0x58, 0x5E, 0x5F: return state = .string(0)        // ] P X ^ _
            case 0x20...0x2F: return state = .intermediate
            case 0x30...0x7E: return state = .text
            default: state = .text      // Not a sequence, so the byte counts
            }
        case .intermediate:
            switch byte {
            case 0x20...0x2F: return
            case 0x30...0x7E: return state = .text
            default: state = .text
            }
        case .control(let length):
            switch byte {
            case 0x40...0x7E: return state = .text
            case 0x20...0x3F where length < Self.longestSequence: return state = .control(length + 1)
            default: state = .text
            }
        case .stringEscape(let length):
            if byte == 0x5C { return state = .text }    // The end: ESC \
            state = .string(length)
            return take(byte, &kept)
        case .string(let length):
            switch byte {
            case 0x07: return state = .text
            case 0x1B: return state = .stringEscape(length + 1)
            case 0x18, 0x1A: return state = .text       // Cancels it
            case 0x0A, 0x0D: state = .text              // No title or link has a line break: it was cut off
            default:
                guard length >= Self.longestSequence else { return state = .string(length + 1) }
                state = .text
            }
        }
        plain(byte, &kept)
    }

    private mutating func plain(_ byte: UInt8, _ kept: inout [UInt8]) {
        defer { lastWasReturn = byte == 0x0D }
        switch byte {
        case 0x1B: state = .escape
        case 0x0A: if !lastWasReturn { kept.append(byte) }      // The return before it was the line break
        case 0x0D: kept.append(0x0A)
        case 0x09: kept.append(byte)
        // Symbols of Unicode for them: U+2400 and on, and U+2421
        case 0x00...0x1F: kept += [0xE2, 0x90, 0x80 + byte]
        case 0x7F: kept += [0xE2, 0x90, 0xA1]
        default: kept.append(byte)
        }
    }

    /// Holds back the beginning of a character at the end
    private mutating func keepUnfinished(_ kept: inout [UInt8]) {
        for back in 1...3 where kept.count >= back {
            let byte = kept[kept.count - back]
            if byte & 0xC0 == 0x80 { continue }         // In the middle of one
            let needed = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC2 ? 2 : 1
            if needed > back, byte < 0xF5 {
                unfinished = Array(kept.suffix(back))
                kept.removeLast(back)
            }
            return
        }
    }

    /// The control characters beyond ASCII, and those that hide or turn text around
    private static func visible(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isHidden) else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if isHidden(scalar) {
                out.append(contentsOf: "<U+\(String(format: "%04X", scalar.value))>".unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        guard scalar.value >= 0x80 else { return false }
        switch scalar.value {
        case 0x80...0x9F, 0x061C, 0x200B, 0x200E, 0x200F, 0x2028...0x202E, 0x2060...0x2069, 0xFEFF, 0xE0000...0xE007F: return true
        default: return false
        }
    }

    private mutating func broken(_ text: String) -> String {
        // The common case: every line ends in time
        var length = lineLength, needsBreak = false
        for byte in text.utf8 {
            if byte == 0x0A { length = 0 } else if byte & 0xC0 != 0x80 {
                length += 1
                if length > Self.longestLine { needsBreak = true; break }
            }
        }
        guard needsBreak else {
            lineLength = length
            return text
        }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                lineLength = 0
            } else {
                if lineLength == Self.longestLine {
                    out.append("\n")
                    lineLength = 0
                }
                lineLength += 1
            }
            out.append(scalar)
        }
        return String(out)
    }
}
