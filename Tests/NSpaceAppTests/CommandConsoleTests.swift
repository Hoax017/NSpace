import AppKit
import Connections
import NSpaceContracts
import NSpaceKernel
import NSpaceSSH
import NSpaceTestSupport
import RemoteCommands
import Testing
@testable import NSpaceApp

/// A saved SFTP connection whose "ssh" is a script that hands the line to a shell of this Mac, as sshd would. Its files are in memory.
@MainActor private final class Bench {
    let dir: URL
    let library: ConnectionLibrary
    let center: ConnectionCenter
    let history = CommandHistory()
    let server = InMemoryFileSystem()
    private(set) var saved: SavedConnection
    private var controllers: [CommandConsoleController] = []

    init(_ script: String = "exec /bin/sh -c \"$line\"", _ options: ConnectionOptions = .sftp(SFTPOptions())) async throws {
        dir = try FaultFixture.tempDir("nspace-console")
        let ssh = dir.appendingPathComponent("ssh")
        try Data("#!/bin/sh\nfor line; do :; done\necho started >> '\(dir.path)/starts'\n\(script)\n".utf8).write(to: ssh)
        chmod(ssh.path, 0o755)
        library = ConnectionLibrary(directory: dir.appendingPathComponent("support"), credentials: MemoryCredentialStore())
        saved = SavedConnection(name: "Work", host: "example.test", user: "me", options: options)
        let make: RemoteProviders.Make = { [server] _, _, _ in server }
        center = ConnectionCenter(library: library, trust: TrustStore(directory: dir.appendingPathComponent("support")),
                                  providers: RemoteProviders([(.sftp, make), (.ftp, make)]), desk: QuestionDesk(present: { _ in .no }))
        try await save { _ in }
    }

    func save(_ change: (inout SavedConnection) -> Void) async throws {
        change(&saved)
        try await library.save(saved, secrets: [:])
        #expect(await center.refresh() == nil)
    }

    func place(_ path: String) throws -> FileLocation { .remote(try #require(RemoteLocation(connection: saved.id).following(path))) }

    func console(items: [String] = []) throws -> CommandConsole {
        let ssh = dir.appendingPathComponent("ssh").path
        return CommandConsole(folder: try place(dir.path), items: try items.map { try place(dir.path + "/" + $0) }, connection: saved, center: center, history: history) {
            CommandRunner(profile: $0, credentials: $1, trust: $2, settings: CommandSettings(tool: SSHTool(executable: ssh, configurationFiles: [])))
        }
    }

    func window(items: [String] = []) throws -> CommandConsoleController {
        let controller = CommandConsoleController(try console(items: items))
        controllers.append(controller)
        return controller
    }

    /// How often ssh was started
    var starts: Int { ((try? String(contentsOf: dir.appendingPathComponent("starts"), encoding: .utf8)) ?? "").split(separator: "\n").count }

    func close() async {
        for controller in controllers { await controller.console.stopAndWait() }
        FaultFixture.remove(dir)
    }
}

@MainActor private func with(_ script: String = "exec /bin/sh -c \"$line\"", _ body: @MainActor (Bench) async throws -> Void) async throws {
    let bench = try await Bench(script)
    do { try await body(bench) } catch { Issue.record(error) }
    await bench.close()
}

@MainActor private func type(_ text: String, in window: CommandConsoleController) {
    window.field.stringValue = text
    window.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: window.field))
}

@MainActor private func pressReturn(in window: CommandConsoleController) {
    #expect(window.control(window.field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))))
}

@MainActor private func ended(_ console: CommandConsole) async { await eventually("ended") { !console.state.isActive } }

@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct CommandConsoleTests {
    @Test func nothingRunsUntilTheUserSaysSo() async throws {
        try await with { b in
            b.history.remember("echo earlier", on: b.saved.id)
            let window = try b.window()
            #expect(window.field.stringValue.isEmpty && !window.runButton.isEnabled)
            window.runClicked(nil)
            pressReturn(in: window)
            // An earlier command only fills in the field
            let entry = window.recentMenu().items[0]
            NSApplication.shared.sendAction(try #require(entry.action), to: entry.target, from: entry)
            #expect(window.field.stringValue == "echo earlier" && window.runButton.isEnabled)
            #expect(window.console.state == .idle && b.starts == 0)
        }
    }

    @Test func aCommandRunsAndIsRepeatedByAClickOnly() async throws {
        try await with { b in
            let window = try b.window()
            type("echo out; echo err >&2; exit 3", in: window)
            pressReturn(in: window)
            #expect(window.console.state == .connecting && window.stopButton.isEnabled && !window.runButton.isEnabled)
            await ended(window.console)
            #expect(window.console.state == .finished(.exited(3)))
            await eventually("shown") { window.outputView.string.utf8.count == 8 }
            #expect(Set(window.outputView.string.split(separator: "\n")) == ["out", "err"])
            #expect(window.status.stringValue == L10n.f("command.state.exited", "3"))
            #expect(window.runButton.title == L10n.t("command.runAgain") && window.runButton.isEnabled)

            pressReturn(in: window)
            #expect(window.console.state == .finished(.exited(3)) && b.starts == 1, "Return does not repeat")
            window.runClicked(nil)
            await ended(window.console)
            #expect(b.starts == 2)
            type("echo other", in: window)
            #expect(window.runButton.title == L10n.t("command.run"))
        }
    }

    @Test func theSelectedItemsAreArguments() async throws {
        try await with { b in
            let names = ["-rf", "$(touch pwned)", "it's; touch pwned"]
            let window = try b.window(items: names)
            type("printf '<%s>'", in: window)
            #expect(window.hint.stringValue == L10n.f("command.preview", #"printf '<%s>' './-rf' './$(touch pwned)' './it'\''s; touch pwned'"#))
            window.runClicked(nil)
            await ended(window.console)
            window.showOutput()
            #expect(window.outputView.string == names.map { "<./\($0)>" }.joined())
            #expect(!FileManager.default.fileExists(atPath: b.dir.appendingPathComponent("pwned").path))

            type("rm $@", in: window)
            #expect(!window.runButton.isEnabled && window.hint.stringValue == L10n.t("command.problem.itemsUnclear"))
            window.console.passesItems = false
            type("echo none", in: window)
            #expect(window.runButton.isEnabled)
        }
    }

    /// A command can hold a password
    @Test func commandsStayInMemory() async throws {
        try await with { b in
            let window = try b.window()
            type("true --password=hunter2", in: window)
            window.runClicked(nil)
            await ended(window.console)
            #expect(b.history[b.saved.id] == ["true --password=hunter2"])
            for file in try FileManager.default.subpathsOfDirectory(atPath: b.dir.path) {
                let data = FileManager.default.contents(atPath: b.dir.appendingPathComponent(file).path) ?? Data()
                #expect(data.range(of: Data("hunter2".utf8)) == nil, "\(file)")
            }
            #expect(!"\(UserDefaults.standard.dictionaryRepresentation())".contains("hunter2"))
            #expect(window.window?.isRestorable == false)
            for number in 0..<50 { b.history.remember("echo \(number)", on: b.saved.id) }
            #expect(b.history[b.saved.id].count == 20 && b.history[b.saved.id][0] == "echo 49")
            window.console.forgetRecent()
            #expect(window.recentMenu().items.map(\.title) == [L10n.t("command.recent.empty")])
        }
    }

    /// The user chose a server, and the connection now leads to another
    @Test func aChangedConnectionIsNotUsed() async throws {
        try await with { b in
            let window = try b.window()
            type("echo ran", in: window)
            try await b.save { $0.name = "Renamed" }
            window.runClicked(nil)
            await ended(window.console)
            #expect(window.console.state == .finished(.exited(0)), "a name is no server")
            try await b.save { $0.host = "other.test" }
            window.runClicked(nil)
            await ended(window.console)
            #expect(window.console.state == .refused(L10n.t("command.refused.connectionChanged")) && b.starts == 1)
        }
    }

    @Test func stopIsHonest() async throws {
        try await with { b in
            let window = try b.window()
            type("sleep 1000", in: window)
            window.runClicked(nil)
            await eventually("running") { window.console.state == .running }
            window.stopClicked(nil)
            await ended(window.console)
            #expect(window.status.stringValue == L10n.t("command.state.stopped"))
            #expect(b.starts == 1, "nothing is run again by itself")
        }
    }

    @Test func aLostConnectionIsAnUnknownResult() async throws {
        try await with { b in
            let window = try b.window()
            type("kill -9 $$; sleep 0.1", in: window)
            window.runClicked(nil)
            await ended(window.console)
            #expect(window.console.state == .finished(.connectionLost) && window.status.stringValue == L10n.t("command.state.connectionLost"))
            #expect(b.starts == 1)
        }
    }

    @Test func aServerWithoutAShellIsExplained() async throws {
        try await with("echo 'no \u{1B}[31mshell' >&2; exit 1") { b in
            let window = try b.window()
            type("echo ran", in: window)
            window.runClicked(nil)
            await ended(window.console)
            guard case .finished(.notStarted(.noShell(let said?))) = window.console.state else { Issue.record("\(window.console.state)"); return }
            #expect(said == "no \u{FFFD}[31mshell")
            #expect(CommandText.status(window.console).isTrouble)
        }
    }

    @Test func aProgramThatWantsATerminalGetsAHint() async throws {
        try await with { b in
            let window = try b.window()
            type("echo 'Error opening terminal: unknown.' >&2; exit 1", in: window)
            window.runClicked(nil)
            await ended(window.console)
            window.showOutput()
            #expect(CommandText.status(window.console).text.hasSuffix(L10n.t("command.state.wantsTerminal")))
        }
    }

    // MARK: Output

    @Test func outputIsOnlyText() async throws {
        try await with { b in
            let window = try b.window()
            type(#"printf 'see https://example.com \033]8;;https://evil.test\033\\here\033]8;;\033\\ \033[31mred\033[0m'"#, in: window)
            window.runClicked(nil)
            await ended(window.console)
            window.showOutput()
            #expect(window.outputView.string == "see https://example.com here red")
            var links = 0
            let storage = try #require(window.outputView.textStorage)
            storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, _, _ in if value != nil { links += 1 } }
            #expect(links == 0 && !window.outputView.isAutomaticLinkDetectionEnabled && !window.outputView.isEditable)
        }
    }

    /// The main actor stays free, the text stays bounded, and Clear works in the middle of it
    @Test func aFloodDoesNotBlockTheWindow() async throws {
        try await with { b in
            let window = try b.window()
            type("yes 'a line of some length'", in: window)
            window.runClicked(nil)
            await eventually("cut") { window.status.stringValue.contains(L10n.t("command.output.cut")) }
            var longest = Duration.zero
            for round in 0..<100 {
                let clock = ContinuousClock.now
                try await Task.sleep(for: .milliseconds(5))
                longest = max(longest, ContinuousClock.now - clock)
                if round == 50 { window.clearOutput(nil) }
                #expect(window.outputView.string.utf16.count <= CommandOutput.limit + 1 << 17)
            }
            print("longest wait of the main actor in a flood: \(longest)")
            #expect(longest < .seconds(5))
            window.stopClicked(nil)
            await ended(window.console)
            window.showOutput()
            let lines = window.outputView.string.split(separator: "\n")
            #expect(lines.dropFirst().dropLast().allSatisfy { $0 == "a line of some length" })
        }
    }

    // MARK: Closing and quitting

    @Test func closingAndQuittingAsk() async throws {
        try await with { b in
            let window = try b.window(), other = try b.window()
            #expect(window.windowShouldClose(try #require(window.window)))
            for one in [window, other] { type("sleep 1000", in: one); one.runClicked(nil) }
            await eventually("running") { window.console.state == .running && other.console.state == .running }

            var asked = 0
            #expect(await CommandConsoleController.mayQuit([]) { _ in asked += 1; return false })
            #expect(asked == 0)
            #expect(await !CommandConsoleController.mayQuit([window.console, other.console]) { asked += $0.count; return false })
            #expect(asked == 2 && window.console.state == .running)
            for isQuitting in [true, false] {
                let alert = CommandConsoleController.stopAlert([window.console], isQuitting: isQuitting)
                #expect(alert.buttons.map(\.title) == [L10n.t("common.cancel"), L10n.t(isQuitting ? "command.ask.quit" : "command.ask.close")])
                #expect(alert.messageText == L10n.f("command.ask.titleOne", "Work") && alert.buttons[0].keyEquivalent == "\r" && alert.buttons[1].keyEquivalent.isEmpty)
            }
            await CommandConsoleController.stopAll([window.console, other.console])
            await ended(window.console)
            await ended(other.console)
            #expect(window.console.state == .finished(.stopped) && other.console.state == .finished(.stopped))
        }
    }

    // MARK: Where it is offered

    private func entry(_ menu: NSMenu) -> NSMenuItem? { menu.items.first { $0.identifier?.rawValue == "runCommand" } }

    @Test func onlyFoldersOfAnSSHConnectionOfferIt() async throws {
        for (options, isOffered) in [(ConnectionOptions.sftp(SFTPOptions()), true), (.ftp(FTPOptions()), false)] {
            let b = try await Bench("exit 1", options), defaults = try ScratchDefaults()
            _ = try await b.server.seed("docs/a.txt", "hello")
            let wc = MainWindowController(kernel: OperationKernel(), initialLocation: FileLocation(onThisMac: b.dir), fileSystems: AppFileSystems(connections: b.center),
                                          connections: b.center, supportDirectory: b.dir, defaults: defaults.defaults)
            wc.window?.isReleasedWhenClosed = false
            let item = NSMenuItem(title: "x", action: #selector(MainWindowController.showRunCommand(_:)), keyEquivalent: "")
            #expect(!wc.validateMenuItem(item), "not on this Mac")
            wc.grid.activePane.navigate(to: .remote(RemoteLocation(connection: b.saved.id)))
            #expect(wc.validateMenuItem(item) == isOffered)
            #expect(item.toolTip == (isOffered ? nil : RemoteGate.Reason.unsupported.text))

            let list = wc.grid.activePane.activeTab.listVC
            let folder = FileLocation.remote(RemoteLocation(connection: b.saved.id))
            #expect(entry(FileContextMenuBuilder.menu(selection: [], folder: folder, target: list))?.tag == RunCommandMenu.folderTag)
            #expect(entry(FileContextMenuBuilder.menu(selection: [], folder: FileLocation(onThisMac: b.dir), target: list)) == nil)
            wc.grid.visiblePanes.forEach { $0.activeTab.model.stopWatching() }
            wc.teardown()
            wc.window?.close()
            defaults.remove()
            #expect(b.starts == 0)
            await b.close()
        }
    }

    @Test func theFieldTakesWhatIsTyped() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let field = CommandField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(!editor.isAutomaticQuoteSubstitutionEnabled && !editor.isAutomaticDashSubstitutionEnabled && !editor.isAutomaticTextReplacementEnabled
            && !editor.isAutomaticSpellingCorrectionEnabled)
        window.close()
    }

    @Test func everythingInTheWindowHasAName() async throws {
        try await with { b in
            let window = try b.window()
            let problems = AccessibilityAudit.problems(in: window.window)
            #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
        }
    }
}
