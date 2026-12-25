import Connections
import Foundation
import NSpaceContracts
import RemoteSession

extension Notification.Name {
    /// Saved connections changed, or one began or ended opening
    static let nspaceConnectionsChanged = Notification.Name("nspaceConnectionsChanged")
}

/// What the app refuses itself, before any server is asked. The text is for the user, and holds no address.
struct ConnectionRefusal: ClassifiedError, LocalizedError {
    let localizedDescription: String
    var errorClass: ErrorClass { .external }
    var errorDescription: String? { localizedDescription }
}

/// The saved connections by id, for the places that show a name and cannot wait for the file: titles, address bars, menus.
/// Ids are random, so the entries of two centers never meet.
@MainActor
enum ConnectionDirectory {
    private(set) static var entries: [ConnectionID: SavedConnection] = [:]

    fileprivate static func replace(_ old: [SavedConnection], with new: [SavedConnection]) {
        for connection in old { entries[connection.id] = nil }
        for connection in new { entries[connection.id] = connection }
    }

    static func connection(of location: FileLocation) -> SavedConnection? {
        location.remote.flatMap { entries[$0.connection] }
    }

    /// The address to copy, without account or secret. nil for a place that has none, or whose connection is gone.
    static func address(of location: FileLocation) -> String? {
        guard let place = location.remote, let connection = entries[place.connection] else { return nil }
        return ConnectionAddress.text(of: place, on: connection)
    }

    /// The name of the item, or of the connection at its root
    static func title(of location: FileLocation) -> String {
        location.displayName ?? connection(of: location)?.name ?? "—"
    }

    /// The path on the server, after the name of its connection
    static func path(of location: FileLocation) -> String? {
        guard let path = location.remote?.displayPath else { return nil }
        return connection(of: location).map { "\($0.name): \(path)" } ?? path
    }
}

/// Opens connections: one session for each, with its provider inside, made when a place on it is first asked for, with the user's answers behind it.
/// One per process. Nothing is read from the Keychain before a provider asks.
@MainActor
final class ConnectionCenter {
    /// Set once at launch. nil in tests, which hand their own to what they test.
    static var current: ConnectionCenter?

    let library: ConnectionLibrary
    let trust: TrustStore
    let providers: RemoteProviders
    let desk: QuestionDesk
    /// Opens the settings of a connection, from the dialog about a changed identity
    var onEdit: ((ConnectionID) -> Void)?
    /// Shows the sheet for a new connection, filled in from an address, and opens it in the window once saved
    var onNew: ((SavedConnection, Secret?) -> Void)?

    private(set) var connections: [SavedConnection] = []
    private var live: [ConnectionID: (saved: SavedConnection, session: RemoteSession, credentials: SavedCredentialSource)] = [:]
    /// The servers refused because their key changed, by connection: a jump host is found by this only
    private var changed: [ConnectionID: Set<ServerEndpoint>] = [:]
    private let sessionClock: SessionClock
    private var openings: [ConnectionID: [UUID: Task<FileEntry, any Error>]] = [:]
    /// Where shares are, or were, mounted in this run, and what has answered there. See `ConnectionCenter+Shares.swift`.
    var knownShares: [String: KnownShare] = [:]
    /// Grows with every change to the saved connections
    private var edition = 0

    init(library: ConnectionLibrary, trust: TrustStore, providers: RemoteProviders = .app, desk: QuestionDesk = QuestionDesk(),
         sessionClock: SessionClock = .system) {
        self.library = library
        self.trust = trust
        self.providers = providers
        self.desk = desk
        self.sessionClock = sessionClock
    }

    // MARK: Saved connections

    /// Reads the list again after a change, and lets go of what was opened with settings that no longer hold
    @discardableResult
    func refresh() async -> (any Error)? {
        let list: ConnectionList
        do { list = try await library.list() } catch { return error }
        edition += 1
        let old = connections
        connections = list.connections
        for gone in old where !connections.contains(where: { $0.id == gone.id }) {
            try? await trust.forgetExceptions(of: gone.id)      // One that stays names a connection nobody has any more
        }
        // Another host, port or scheme is another server, for which nothing was accepted. What cannot be removed now does not count
        // either, because it is compared with the server each time.
        for saved in connections { try? await trust.settle(saved) }
        ConnectionDirectory.replace(old, with: connections)
        for (id, open) in live where connections.first(where: { $0.id == id })?.opensLike(open.saved) != true {
            await disconnect(id)
        }
        noteChange()
        return nil
    }

    func noteChange() { NotificationCenter.default.post(name: .nspaceConnectionsChanged, object: self) }

    // MARK: Providers

    /// The file system of a place on a server. Its provider asks for trust, for secrets, and before it goes without encryption.
    func provider(for location: FileLocation) async throws -> RemoteSession {
        guard let id = location.remote?.connection else { throw FileSystemError(.invalidRequest, at: location) }
        while true {
            try Task.checkCancellation()
            if let open = live[id] { return open.session }
            let edition = edition
            let saved = try await existing(id)
            if let refusal = providers.refusal(of: saved.kind) { throw ConnectionRefusal(localizedDescription: refusal) }
            if saved.kind == .smb { throw await whyNoShare(at: location) }
            // Another caller, or an edit, was faster
            guard live[id] == nil, edition == self.edition, let make = providers[saved.kind] else { continue }
            let credentials = credentials()
            let provider = try make(saved.profile, credentials, serverTrust())
            let session = RemoteSession(provider, root: .remote(RemoteLocation(connection: id)), clock: sessionClock)
            live[id] = (saved, session, credentials)
            noteChange()        // Panes that show a folder of it go on with this session
            return session
        }
    }

    /// What a command on the server of a connection needs (P6): the settings it was opened with, and the secrets and answers its files
    /// use. Nothing connects yet.
    func access(to location: FileLocation) async throws -> (saved: SavedConnection, credentials: any CredentialSource, trust: any ServerTrust) {
        while true {
            _ = try await provider(for: location)
            guard let id = location.remote?.connection, let open = live[id] else { continue }     // Dropped in the meantime
            return (open.saved, open.credentials, serverTrust())
        }
    }

    /// The session, if there is one. Asks nobody.
    func openSession(_ id: ConnectionID) -> RemoteSession? { live[id]?.session }

    /// Goes to the place a path names on the connection, or to where it starts, and tells what is there
    func open(_ id: ConnectionID, at path: String? = nil) async throws -> FileEntry {
        let key = UUID()
        let task = Task { try await reach(id, path) }
        openings[id, default: [:]][key] = task
        noteChange()
        defer {
            openings[id]?[key] = nil
            if openings[id]?.isEmpty == true { openings[id] = nil }
            noteChange()
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func existing(_ id: ConnectionID) async throws -> SavedConnection {
        do { return try await library.connection(id) } catch let error as ConnectionError where error.reason == .notFound {
            throw FileSystemError(.notFound, at: .remote(RemoteLocation(connection: id)), detail: L10n.t("remote.noConnection"))
        }
    }

    private func reach(_ id: ConnectionID, _ path: String?) async throws -> FileEntry {
        let saved = try await existing(id)
        if saved.kind == .smb, let shares = providers.shares { return try await reach(saved, path, shares) }
        let root = FileLocation.remote(RemoteLocation(connection: id))
        let provider = try await provider(for: root)
        let start: String
        if let path { start = path } else { start = saved.startPath }
        return try await provider.stat(provider.locate(start, from: root))
    }

    /// Where browsing starts, for a pane. A file there cannot be shown as a folder.
    func openFolder(_ id: ConnectionID) async throws -> FileLocation {
        let entry = try await open(id)
        switch entry.kind {
        case .folder, .symlink: return entry.location
        case .file, .other: throw FileSystemError(.wrongKind, at: entry.location)
        }
    }

    func isOpening(_ id: ConnectionID) -> Bool { openings[id] != nil }
    /// Whether there is anything to let go of
    func isInUse(_ id: ConnectionID) -> Bool { live[id] != nil || isOpening(id) || !mountPoints(of: id).isEmpty }

    /// Stops what is opening and drops the connection. A pane that shows a folder of it keeps its list, and connects again when
    /// it is asked to read.
    func disconnect(_ id: ConnectionID) async {
        // Stopping an attempt leaves a share alone that was mounted before
        if !isOpening(id) { for point in mountPoints(of: id) { await disconnectShare(at: point) } }
        openings[id]?.values.forEach { $0.cancel() }
        let open = live.removeValue(forKey: id)
        open?.credentials.forget()
        await open?.session.close()
        noteChange()
    }

    // MARK: The user's answers

    func saved(_ id: ConnectionID) async -> SavedConnection? {
        if let known = connections.first(where: { $0.id == id }) { return known }
        return try? await library.connection(id)        // Without it there is nothing to ask about, which counts as a no
    }

    func credentials() -> SavedCredentialSource {
        SavedCredentialSource(library: library) { [weak self, library, desk] kind, saved, rejected, prompt in
            guard self != nil else { return nil }
            // A saved secret that was refused is replaced unless the user objects. Not knowing only leaves the box unticked.
            let isSaved = rejected ? (try? await library.savedSecrets(of: saved.id).contains(kind)) ?? false : false
            guard case .secret(let secret, let isKept) = await desk.ask(.secret(kind, saved, rejected: rejected, isSaved: isSaved, prompt: prompt)) else { return nil }
            return .init(secret, isKept: isKept)
        }
    }

    private func serverTrust() -> SavedServerTrust {
        SavedServerTrust(store: trust, confirm: { [weak self] identity, id in
            guard let self, let saved = await self.saved(id) else { return false }
            if case .yes = await desk.ask(.newIdentity(identity, saved)) { return true }
            return false
        }, report: { [weak self] error, identity, id in
            // Not waited for: the answer is no already, and the provider can let go of the server
            Task { await self?.explain(error, identity, id) }
        }, conflict: { [weak self] conflict, id in
            Task {
                guard let self, let saved = await self.saved(id) else { return }
                _ = await self.desk.ask(.hostKeyConflict(conflict, saved))
            }
        }, confirmClearText: { [weak self] endpoint, id in
            // Only for the server the dialog names, and only while the connection is still meant to be unencrypted
            guard let self, let saved = await self.saved(id), !saved.isEncrypted, saved.endpoint == endpoint else { return false }
            if case .yes = await desk.ask(.clearText(saved)) { return await self.saved(id)?.opensLike(saved) == true }
            return false
        })
    }

    /// The user takes back what allowed a connection to go without encryption. It ends at once.
    func forgetClearText(of id: ConnectionID) async throws {
        try await trust.forgetClearText(of: id)
        await disconnect(id)
    }

    /// What the settings of a connection list: its own server, and any other on the way whose key changed
    func trustedServers(of connection: SavedConnection) async throws -> [TrustedServer] {
        let own = try await trust.servers(of: connection)
        guard let others = changed[connection.id] else { return own }
        return own + (try await trust.all()).filter {
            $0.identity.kind == .sshHostKey && others.contains($0.identity.endpoint) && !own.contains($0)
        }
    }

    /// Why a server was refused. No answer here makes the server trusted: the way on is through the settings.
    private func explain(_ error: ConnectionError, _ identity: ServerIdentity?, _ id: ConnectionID) async {
        guard let saved = await saved(id) else { return }
        if error.reason == .identityChanged, let identity, case .changed(let known)? = try? await trust.check(identity, for: id) {
            if identity.kind == .sshHostKey { changed[id, default: []].insert(identity.endpoint) }
            if case .yes = await desk.ask(.changedIdentity(identity, trusted: known, saved)) { onEdit?(id) }
            return
        }
        _ = await desk.ask(.trustFailed(ConnectionText.reason(error), saved))
        // The user knows now that the list of trusted servers was lost, so servers may be met again
        if error.reason == .damagedFile { _ = await trust.takeProblem() }
    }

    // MARK: Addresses

    /// The text of the address field, when it names a server. A file URL and a plain path do not.
    nonisolated static func isServerAddress(_ text: String) -> Bool {
        guard let mark = text.range(of: "://") else { return false }
        let scheme = text[..<mark.lowerBound].drop { $0.isWhitespace }
        return !scheme.isEmpty && scheme.lowercased() != "file"
            && scheme.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }
    }

    /// Opens a typed address on the saved connection it means, `shown` first, or offers to save a new one.
    /// `clean` receives the address without its password, before anything else happens.
    func open(address text: String, shown: ConnectionID? = nil, clean: (String) -> Void) async -> PathEditorField.RemoteResolution {
        // Nothing is quoted in a message: what could not be read may hold a password
        guard let address = try? ConnectionAddress(parsing: text) else { return .failed(L10n.t("addressbar.error.address")) }
        if address.password != nil { clean(address.textWithoutPassword) }
        if let refusal = providers.refusal(of: address.connection.kind) { return .failed(refusal) }
        var matches = connections.filter(address.isMet)
        // One for this very share, before one for all shares of its server
        if case let exact = matches.filter({ $0.namesShare(of: address) }), !exact.isEmpty { matches = exact }
        let match = matches.first { $0.id == shown } ?? (matches.count == 1 ? matches[0] : nil)
        if match == nil, !matches.isEmpty { return .failed(L10n.t("addressbar.error.severalConnections")) }
        if address.password != nil {
            if let match, !match.options.secretKinds.contains(.password) { return .failed(L10n.t("addressbar.error.passwordUnused")) }
            guard case .yes = await desk.ask(.movePassword(match ?? address.connection)) else {
                return .failed(L10n.t("addressbar.error.password"))
            }
        }
        guard let match else {
            guard let onNew else { return .failed(L10n.t("remote.noConnection")) }
            onNew(address.connection, address.password)
            return .empty
        }
        do {
            if let password = address.password { try await library.keep(password, as: .password, for: match.id) }
            let entry = try await open(match.id, at: address.path(on: match))
            return entry.kind == .folder ? .folder(entry.location) : .item(entry.location)
        } catch is CancellationError {
            return .empty
        } catch {
            return .failed(RemoteErrorText.message(for: error, quoting: false))
        }
    }
}

/// Texts for what a provider reports, chosen by its code: the message in the error itself is English, for logs
enum RemoteErrorText {
    /// The codes that have a text of their own for a place on this Mac. The others name no server.
    private static let onThisMac: Set<FileSystemError.Code> = [
        .alreadyExists, .changed, .fileTooLarge, .interrupted, .invalidName, .notFound, .offline, .permissionDenied, .quotaExceeded,
        .serverFailure, .timedOut, .unsupported,
    ]

    /// `quoting` adds what the server said, on a line of its own
    static func message(for error: any Error, quoting: Bool = true) -> String {
        guard let error = error as? FileSystemError else { return ConnectionText.reason(error) }
        // Not from a server: the connection itself is missing
        if error.code == .notFound, let detail = error.detail, detail == L10n.t("remote.noConnection") { return detail }
        // One side of a transfer can be this Mac, and its full disk is not the server's
        let isHere = error.location?.localURL != nil && onThisMac.contains(error.code)
        var text = L10n.t("\(isHere ? "local" : "remote").error.\(error.code.rawValue)")
        if error.effect == .unknown { text += " " + L10n.t("remote.error.effectUnknown") }
        if quoting, let detail = error.detail, !detail.isEmpty { text += "\n" + L10n.f("remote.error.detail", UntrustedText.display(String(detail.prefix(300)))) }
        return text
    }
}
