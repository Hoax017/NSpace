import AppKit
import Connections
import NSpaceContracts
import RemoteCommands

/// The commands of this run of the app, by connection, latest first. In memory only: a command can hold a password, so none of it
/// is written anywhere, neither in the session nor in the preferences.
@MainActor
final class CommandHistory {
    static let current = CommandHistory()
    private static let most = 20
    private var commands: [ConnectionID: [String]] = [:]

    subscript(connection: ConnectionID) -> [String] { commands[connection] ?? [] }

    func remember(_ text: String, on connection: ConnectionID) {
        commands[connection] = Array(([text] + self[connection].filter { $0 != text }).prefix(Self.most))
    }

    func forget(_ connection: ConnectionID) { commands[connection] = nil }
}

/// One console: a place on an SFTP server, and what the user runs there (P6). It starts nothing by itself: `run` is called for a
/// click on Run, or for Return after the command was changed, and nowhere else.
@MainActor
final class CommandConsole {
    enum State: Equatable {
        case idle
        case connecting
        case running
        /// Ended with this status, but something it started keeps the connection
        case lingering(Int)
        case finished(CommandOutcome)
        /// The app itself did not start it. The text says why.
        case refused(String)

        var isActive: Bool {
            switch self {
            case .connecting, .running, .lingering: true
            case .idle, .finished, .refused: false
            }
        }
    }

    typealias Make = @MainActor (ConnectionProfile, any CredentialSource, any ServerTrust) -> CommandRunner

    let folder: FileLocation
    let items: [FileLocation]
    /// As the connection was when the console opened. Another server later on is not the one the user chose for this command.
    let connection: SavedConnection
    var text = ""
    var passesItems = true

    private(set) var state = State.idle { didSet { if state != oldValue { onChange?() } } }
    private(set) var last: RemoteCommand?
    var onChange: (() -> Void)?
    /// A new run begins, and what was shown belongs to the one before
    var onStart: (() -> Void)?
    /// There is output to take. Called on the main actor, then not again before `takeOutput`.
    var onOutput: (() -> Void)?

    private let center: ConnectionCenter
    private let history: CommandHistory
    private let make: Make
    private var current: CommandRun?
    private var task: Task<Void, Never>?
    private var errorTail = ""

    init(folder: FileLocation, items: [FileLocation], connection: SavedConnection, center: ConnectionCenter, history: CommandHistory = .current,
         make: @escaping Make = { CommandRunner(profile: $0, credentials: $1, trust: $2) }) {
        self.folder = folder
        self.items = items
        self.connection = connection
        self.center = center
        self.history = history
        self.make = make
    }

    var recent: [String] { history[connection.id] }
    func forgetRecent() { history.forget(connection.id) }

    /// What a click on Run would start
    func command() throws(RemoteCommand.Problem) -> RemoteCommand {
        try RemoteCommand(text, in: folder, items: passesItems ? items : [])
    }

    /// Whether that is the same as before
    var isRepeat: Bool { last != nil && (try? command()) == last }

    /// Only for something the user just did
    func run() {
        guard !state.isActive, let command = try? command() else { return }
        last = command
        current = nil
        errorTail = ""
        history.remember(command.text, on: connection.id)
        onStart?()
        state = .connecting
        task = Task {
            do {
                let access = try await center.access(to: folder)
                try Task.checkCancellation()
                guard access.saved.opensLike(connection) else {
                    state = .refused(L10n.t("command.refused.connectionChanged"))
                    return
                }
                await follow(make(access.saved.profile, access.credentials, access.trust).start(command))
            } catch is CancellationError {
                state = .finished(.notStarted(.stopped))
            } catch {
                state = .refused(RemoteErrorText.message(for: error))
            }
        }
    }

    private func follow(_ run: CommandRun) async {
        current = run
        run.output.onNews { [weak self] in Task { @MainActor in self?.onOutput?() } }
        for await phase in run.phases {
            switch phase {
            case .connecting: break
            case .running: state = .running
            case .lingering(let status): state = .lingering(status)
            case .finished(let outcome): state = .finished(outcome)
            }
        }
    }

    func stop() {
        guard state.isActive else { return }
        if let current { current.stop() } else { task?.cancel() }
    }

    /// Returns once its ssh is gone, so that quitting leaves none behind
    func stopAndWait() async {
        guard state.isActive else { return }
        stop()
        await current?.stopAndWait()
    }

    func takeOutput() -> CommandOutput.Update {
        let update = current?.output.take() ?? .init()
        for piece in update.added where piece.stream == .errors { errorTail = String((errorTail + piece.text.suffix(2000)).suffix(2000)) }
        return update
    }

    /// The last words were those of a program without a terminal
    var wantsTerminal: Bool {
        guard case .finished(.exited(let status)) = state, status != 0 else { return false }
        return CommandHints.wantsTerminal(errorTail)
    }
}

/// The words of the console
@MainActor
enum CommandText {
    static func place(_ console: CommandConsole) -> String {
        UntrustedText.display(ConnectionDirectory.path(of: console.folder) ?? "\(console.connection.name): \(console.folder.remote?.displayPath ?? "")")
    }

    static func items(_ items: [FileLocation]) -> String {
        var names = items.prefix(5).compactMap(\.displayName).joined(separator: ", ")
        if items.count > 5 { names += ", …" }
        return L10n.f("command.items", items.count, names)
    }

    static func problem(_ problem: RemoteCommand.Problem) -> String { L10n.t("command.problem.\(problem.rawValue)") }

    /// `isTrouble`: it did not run, or nobody knows how it ended
    static func status(_ console: CommandConsole) -> (text: String, isTrouble: Bool) {
        switch console.state {
        case .idle: return (L10n.t("command.state.idle"), false)
        case .connecting: return (L10n.t("command.state.connecting"), false)
        case .running: return (L10n.t("command.state.running"), false)
        case .lingering(let status): return (exited(.exited(status), status) + " " + L10n.t("command.state.lingering"), false)
        case .refused(let reason): return (L10n.f("command.state.notStarted", reason), true)
        case .finished(let outcome):
            switch outcome {
            case .exited(let status):
                let text = exited(outcome, status)
                return (console.wantsTerminal ? text + " " + L10n.t("command.state.wantsTerminal") : text, false)
            case .stopped: return (L10n.t("command.state.stopped"), false)
            case .connectionLost: return (L10n.t("command.state.connectionLost"), true)
            case .notStarted(.stopped): return (L10n.t("command.state.stoppedBefore"), false)
            case .notStarted(let reason): return (L10n.f("command.state.notStarted", self.reason(reason)), true)
            }
        }
    }

    private static func exited(_ outcome: CommandOutcome, _ status: Int) -> String {
        guard let signal = outcome.signal else { return L10n.f("command.state.exited", String(status)) }
        return L10n.f("command.state.signal", String(status), String(signal))
    }

    private static func reason(_ reason: CommandOutcome.Reason) -> String {
        switch reason {
        case .stopped: ""
        case .connection(let error): RemoteErrorText.message(for: error)
        case .noShell(let said): L10n.t("command.reason.noShell") + (said.map { "\n" + L10n.f("remote.error.detail", $0) } ?? "")
        case .silent: L10n.t("command.reason.silent")
        case .folder: L10n.t("command.reason.folder")
        }
    }
}
