import Foundation
import NSpaceContracts
import NSpaceSSH

// RemoteCommands pod's sole public contract surface (Axiom 3): one command, typed by the user, run on a server over SSH.
// Reasons: docs/design/virtual-file-system.md, 3.11.

/// What the user typed, the folder it runs in, and the items it is given.
///
/// The items never become part of the text a shell reads as the command: they are its arguments, "$@". So no name can change
/// what runs, whatever is in it and however the text ends. Those in the folder are passed as `./name`, so that a name with a
/// leading dash is no option.
public struct RemoteCommand: Sendable, Equatable {
    public enum Problem: String, Error, Sendable, CaseIterable {
        case empty
        /// A line break, which would be a second command
        case severalLines
        /// Control or direction characters: what runs would not be what is shown
        case hiddenCharacters
        /// `$@` without its quotes, or an end such as `;` after which an item would be run as a program
        case itemsUnclear
        case tooLong
        /// A place that is not on one and the same server
        case place
    }

    static let longestText = 64 * 1024
    static let mostItemBytes = 1024 * 1024

    public let text: String
    public let folder: FileLocation
    public let items: [FileLocation]
    let connection: ConnectionID
    let folderPath: Data
    let arguments: [Data]

    public init(_ text: String, in folder: FileLocation, items: [FileLocation] = []) throws(Problem) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { throw .empty }
        guard !text.unicodeScalars.contains(where: CharacterSet.newlines.contains) else { throw .severalLines }
        let visible = text.replacingOccurrences(of: "\t", with: " ")
        guard UntrustedText.display(visible) == visible else { throw .hiddenCharacters }
        guard text.utf8.count <= Self.longestText else { throw .tooLong }
        guard let place = folder.remote, let path = place.serverPath else { throw .place }
        var arguments: [Data] = [], size = 0
        for item in items {
            guard let remote = item.remote, remote.connection == place.connection, let full = remote.serverPath else { throw .place }
            let argument = Shell.argument(full, from: path)
            size += argument.count
            guard size <= Self.mostItemBytes else { throw .tooLong }
            arguments.append(argument)
        }
        guard arguments.isEmpty || Shell.placesItems(text) != nil else { throw .itemsUnclear }
        self.text = text
        self.folder = folder
        self.items = items
        self.arguments = arguments
        connection = place.connection
        folderPath = path
    }

    /// What runs, with the items written out. For the screen only: cut short, and hidden characters are replaced.
    public var preview: String {
        guard !arguments.isEmpty, let line = Shell.placesItems(text) else { return text }
        var words = "", isCut = false
        for argument in arguments {
            guard words.count < 400 else { isCut = true; break }
            words += (words.isEmpty ? "" : " ") + String(decoding: Shell.quoted(argument) ?? Data(), as: UTF8.self)
        }
        return UntrustedText.display(line.replacingOccurrences(of: Shell.items, with: words + (isCut ? " …" : "")))
    }
}

/// How a command ended, as far as anyone can know
public enum CommandOutcome: Sendable, Equatable {
    /// The status its shell gave. Above 128 it usually stands for a signal.
    case exited(Int)
    /// The user stopped it after it was sent. Only the connection is closed: the program on the server may go on.
    case stopped
    /// The connection ended before the command did, or before it could say so. Nobody knows whether it finished.
    case connectionLost
    /// Nothing of it was sent, or its folder could not be opened
    case notStarted(Reason)

    public enum Reason: Error, Sendable, Equatable {
        case stopped
        /// No connection, or no login
        case connection(FileSystemError)
        /// The server answered, but not with a shell that understands the rules of POSIX. What it said, if anything.
        case noShell(String?)
        /// It said nothing for as long as `CommandSettings.connectLimit`. An account for SFTP only does that.
        case silent
        case folder

        public static func == (a: Self, b: Self) -> Bool {
            switch (a, b) {
            case (.stopped, .stopped), (.silent, .silent), (.folder, .folder): true
            case (.connection(let a), .connection(let b)): a.code == b.code && a.detail == b.detail
            case (.noShell(let a), .noShell(let b)): a == b
            default: false
            }
        }
    }

    /// The signal that ended the program, by the custom of shells. A program can also choose such a status itself.
    public var signal: Int? {
        guard case .exited(let status) = self else { return nil }
        // ksh adds 256
        let number = status > 256 ? status - 256 : status - 128
        return (1...64).contains(number) ? number : nil
    }
}

public enum CommandPhase: Sendable, Equatable {
    case connecting
    case running
    /// The command ended with this status. Something it started still uses the connection.
    case lingering(Int)
    case finished(CommandOutcome)
}

public struct CommandSettings: Sendable {
    public var tool: SSHTool
    /// How long the server may stay silent before its shell answers. The time the user needs for a question does not count.
    public var connectLimit: Duration

    public init(tool: SSHTool = SSHTool(), connectLimit: Duration = .seconds(30)) {
        self.tool = tool
        self.connectLimit = connectLimit
    }
}

/// Starts commands on the server of one SFTP connection, through a connection of its own for each: the host keys, secrets and
/// questions are those of the SFTP connection. It never starts anything by itself, and never one twice.
public final class CommandRunner: Sendable {
    private let profile: ConnectionProfile
    private let settings: CommandSettings
    private let door: SSHDoor

    public init(profile: ConnectionProfile, credentials: any CredentialSource, trust: any ServerTrust, settings: CommandSettings = CommandSettings()) {
        self.profile = profile
        self.settings = settings
        door = SSHDoor(profile: profile, credentials: credentials, trust: trust)
    }

    /// Runs it once. Letting go of the result stops it.
    public func start(_ command: RemoteCommand) -> CommandRun {
        let run = Run()
        guard command.connection == profile.id else {
            run.finish(.notStarted(.connection(FileSystemError(.invalidRequest))))
            return CommandRun(run)
        }
        run.begin(command, door, settings)
        return CommandRun(run)
    }
}

/// One run of one command
public final class CommandRun: Sendable {
    private let run: Run

    init(_ run: Run) { self.run = run }
    deinit { run.stop() }

    public var output: CommandOutput { run.output }
    /// Ends after `.finished`. For one reader.
    public var phases: AsyncStream<CommandPhase> { run.phases }
    /// Closes the connection. The outcome says whether the command was on its way by then.
    public func stop() { run.stop() }
    /// The same, and returns once nothing of it runs on this Mac any more
    public func stopAndWait() async { await run.stopAndWait() }

    /// For tests
    var processID: pid_t? { run.processID }
}
