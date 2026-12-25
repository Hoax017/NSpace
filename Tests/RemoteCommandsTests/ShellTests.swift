import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
@testable import RemoteCommands

/// Runs a script from a file, so that nothing on the way changes a byte of it
private func output(of shell: String, _ script: Data, locale: String = "C", in folder: URL) throws -> Data {
    let file = folder.appendingPathComponent(UUID().uuidString)
    try script.write(to: file)
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: shell)
    process.arguments = [file.path]
    process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": locale]
    process.currentDirectoryURL = folder
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return data
}

@Suite struct ShellQuotingTests {
    /// Every name comes back as the same bytes, as one word, and nothing runs
    @Test(arguments: scriptShells, ["C", "en_US.UTF-8", "ja_JP.SJIS", "zh_CN.GBK", "zh_TW.Big5"])
    func aQuotedWordStandsForItself(_ shell: String, _ locale: String) throws {
        let folder = try FaultFixture.tempDir("nspace-quote")
        defer { FaultFixture.remove(folder) }
        var random = SystemRandomNumberGenerator()
        let made = (0..<200).map { _ in
            Data((0..<Int.random(in: 1...40, using: &random)).map { _ in
                Bool.random(using: &random) ? Array(#"'"\$`;&|(){}<>*?!#~ -"#.utf8 + [10, 13]).randomElement(using: &random)! : UInt8.random(in: 1...255, using: &random)
            })
        }
        let names = hostileNames + made + [Data()]
        // As the script does it: the arguments of "set", which a program then gets
        var script = Data("LC_ALL=C\nset --".utf8)
        for name in names { script += bytes(" ") + (try #require(Shell.quoted(name))) }
        script += bytes("\nprintf '%s\\0' \"$@\"\n")
        let back = try output(of: shell, script, locale: locale, in: folder).split(separator: 0, omittingEmptySubsequences: false).dropLast().map { Data($0) }
        #expect(back.count == names.count)
        for (name, found) in zip(names, back) where name != found { Issue.record("\(Array(name)) became \(Array(found))") }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("pwned").path))
    }

    @Test func aWordWithNULIsRefused() {
        #expect(Shell.quoted(Data([0x61, 0, 0x62])) == nil)
        #expect(Shell.quoted(Data()) == bytes("''"))
        #expect(Shell.quoted(bytes("a'b")) == bytes(#"'a'\''b'"#))
    }

    @Test func anItemNeverStartsWithADash() throws {
        let folder = bytes("/srv/www")
        #expect(Shell.argument(bytes("/srv/www/-rf"), from: folder) == bytes("./-rf"))
        #expect(Shell.argument(bytes("/srv/www/sub/-x"), from: folder) == bytes("./sub/-x"))
        #expect(Shell.argument(bytes("/srv/www2/x"), from: folder) == bytes("/srv/www2/x"))
        #expect(Shell.argument(bytes("/srv/www"), from: folder) == bytes("/srv/www"))
        #expect(Shell.argument(bytes("/-rf"), from: bytes("/")) == bytes("./-rf"))
    }
}

@Suite struct RemoteCommandTests {
    private func problem(_ text: String, items: Bool = false) throws -> RemoteCommand.Problem? {
        let folder = try place("/srv")
        do { _ = try RemoteCommand(text, in: folder, items: items ? [try place("/srv/a")] : []); return nil } catch { return error as? RemoteCommand.Problem }
    }

    @Test func aCommandIsOneVisibleLine() throws {
        #expect(try problem("ls -l\t| wc") == nil)
        #expect(try problem(" \t ") == .empty)
        for text in ["ls\nrm x", "ls\rrm x", "ls\u{2028}rm", "ls\u{85}rm"] { #expect(try problem(text) == .severalLines) }
        for text in ["ls\u{1B}[0m", "ls \u{202E}x", "ls\u{7F}", "ls\0"] { #expect(try problem(text) == .hiddenCharacters) }
        #expect(try problem(String(repeating: "x", count: RemoteCommand.longestText + 1)) == .tooLong)
    }

    @Test func itemsHaveOnePlace() throws {
        for text in ["ls", "tar cf x.tar", "cp \"$@\" /tmp", "awk '{print $1}'"] { #expect(try problem(text, items: true) == nil) }
        // The first would split names at their spaces, the others would run an item
        for text in ["rm $@", "rm $*", "rm \"${@}\"", "cp \"$@\" $@", "ls;", "ls &", "ls |", "ls &&", "(", "!"] { #expect(try problem(text, items: true) == .itemsUnclear) }
        for text in ["rm $@", "ls &", "ls;"] { #expect(try problem(text) == nil) }
        #expect(Shell.placesItems("ls -l") == "ls -l \"$@\"")
        #expect(Shell.placesItems("cp \"$@\" /tmp") == "cp \"$@\" /tmp")
    }

    @Test func everythingIsOnOneServer() throws {
        #expect(throws: RemoteCommand.Problem.place) { try RemoteCommand("ls", in: FileLocation(onThisMac: URL(fileURLWithPath: "/tmp"))) }
        let other = FileLocation.remote(RemoteLocation(connection: ConnectionID()))
        #expect(throws: RemoteCommand.Problem.place) { try RemoteCommand("ls", in: place("/srv"), items: [other]) }
    }

    @Test func thePreviewShowsTheItems() throws {
        let folder = try place("/srv")
        #expect(try RemoteCommand("ls", in: folder).preview == "ls")
        #expect(try RemoteCommand("ls -l", in: folder, items: [try item(bytes("-a b"), in: folder), try item(bytes("it's\u{202E}"), in: folder)]).preview
                == #"ls -l './-a b' './it'\''s"# + "\u{FFFD}'")
        let many = try RemoteCommand("ls", in: folder, items: (0..<10_000).map { try place("/srv/file\($0)") }).preview
        #expect(many.count < 600 && many.hasSuffix(" …"))
    }

    /// The command is not in the line that shows in lists of processes, and that line means the same to every shell
    @Test func theGreetingHoldsNothingOfTheCommand() throws {
        let script = try Script(try RemoteCommand("mysql -psecret", in: place("/srv/private"), items: [try place("/srv/private/x")]))
        #expect(!script.greeting.contains("secret") && !script.greeting.contains("private"))
        #expect(!script.greeting.contains(where: "\\!\n".contains))
        #expect(script.greeting.filter { $0 == "'" }.count == 2)
        #expect(!script.greeting.contains(String(decoding: script.ready, as: UTF8.self).trimmingCharacters(in: .newlines)), "an echo is no proof")
    }

    @Test func signalsAreTold() {
        #expect(CommandOutcome.exited(0).signal == nil && CommandOutcome.exited(128).signal == nil && CommandOutcome.exited(255).signal == nil)
        #expect(CommandOutcome.exited(137).signal == 9 && CommandOutcome.exited(271).signal == 15)
        #expect(CommandOutcome.connectionLost.signal == nil)
    }

    @Test func programsThatWantATerminalAreRecognized() {
        for text in ["Vim: Warning: Output is not to a terminal", "sudo: a terminal is required to read the password; either use …",
                     "Error opening terminal: unknown.", "TERM environment variable not set.", "the input device is not a TTY", "top: failed tty get"] {
            #expect(CommandHints.wantsTerminal(text), "\(text)")
        }
        #expect(!CommandHints.wantsTerminal("ls: x: No such file or directory"))
    }
}

@Suite struct MarkReaderTests {
    private static let mark = Data([Script.separator]) + bytes("abc ")

    /// Cut at every place, the marks are found and the rest is untouched
    @Test func marksAreFoundWhereverTheyAreCut() {
        let text = bytes("one\u{1E}two\u{1E}ab\u{1E}abc end 3\n") + bytes("four\u{1E}abc folder\nfive\u{1E}abc") + Data([Script.separator])
        for cut in 0...text.count {
            for second in stride(from: cut, through: text.count, by: 7) {
                var reader = MarkReader(Self.mark), words: [String] = [], output = Data()
                for part in [text.prefix(cut), text[cut..<second], text.dropFirst(second)] {
                    for piece in reader.read(Data(part)) {
                        switch piece {
                        case .output(let data): output += data
                        case .word(let word): words.append(word)
                        }
                    }
                }
                output += reader.rest()
                #expect(words == ["end 3", "folder"])
                #expect(output == bytes("one\u{1E}two\u{1E}abfour" + "five\u{1E}abc\u{1E}"))
            }
        }
    }

    @Test func whatOnlyLooksLikeOneIsOutput() {
        var reader = MarkReader(Self.mark)
        let long = bytes("\u{1E}abc " + String(repeating: "x", count: 100) + "\n")
        #expect(reader.read(long) == [.output(long)])
        #expect(reader.rest().isEmpty)
    }
}
