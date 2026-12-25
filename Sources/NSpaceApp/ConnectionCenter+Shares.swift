import AppKit
import Connections
import NetworkShares
import NSpaceContracts
import SessionStore
import UniformTypeIdentifiers

/// A share a connection led to in this run
struct KnownShare: Equatable {
    let connection: ConnectionID
    let share: String
    /// Its server answered, so a pane may go there without a look first
    var hasAnswered: Bool
}

// SMB. macOS mounts a share, and its folder is then a `.local` location like any other. A `.remote` location on such a
// connection stands for a place that cannot be shown now: a saved tab, or a pane whose share went away. Nothing is ever listed
// or changed through it. It turns into the folder once the share is there and answers.
extension ConnectionCenter {
    /// `share` for a connection to all shares of a server
    private static func target(_ saved: SavedConnection, share: String? = nil) -> ShareTarget? {
        guard case .smb(let smb) = saved.options else { return nil }
        let account: ShareTarget.Account = smb.guest ? .guest : saved.user.isEmpty ? .ask : .user(saved.user, domain: smb.domain)
        return ShareTarget(host: saved.host, port: saved.port, share: smb.share.isEmpty ? share ?? "" : smb.share, account: account)
    }

    /// The share and the folder in it that a place on the connection names. A connection to all shares has them as its first level.
    private static func parts(of place: RemoteLocation, on saved: SavedConnection) -> (target: ShareTarget, names: [String])? {
        var names = place.components.map(\.name.value)
        guard case .smb(let smb) = saved.options else { return nil }
        let share = smb.share.isEmpty && !names.isEmpty ? names.removeFirst() : nil
        return target(saved, share: share).map { ($0, names) }
    }

    // MARK: Connecting

    /// Mounts the share unless it is, and tells what the path leads to
    func reach(_ saved: SavedConnection, _ path: String?, _ shares: NetworkShares) async throws -> FileEntry {
        guard let place = RemoteLocation(connection: saved.id).following(path ?? saved.initialPath),
              let (target, names) = Self.parts(of: place, on: saved) else { throw ShareError(.folderMissing) }
        let credentials = credentials()
        defer { credentials.forget() }
        let opened = try await shares.open(target) { rejected in
            try await credentials.secret(.password, for: saved.id, rejected: rejected)
        }
        let share = shares.mounted().first { $0.mountPoint == opened.mountPoint }?.share ?? target.share
        knownShares[opened.mountPoint] = KnownShare(connection: saved.id, share: share, hasAnswered: false)
        return try await look(names, on: opened.mountPoint, shares)
    }

    private func look(_ names: [String], on mountPoint: String, _ shares: NetworkShares) async throws -> FileEntry {
        let item: ShareItem
        do { item = try await shares.look(names, on: mountPoint) } catch {
            if (error as? ShareError)?.reason == .notAnswering { knownShares[mountPoint]?.hasAnswered = false }
            throw error
        }
        knownShares[mountPoint]?.hasAnswered = true
        return switch item {
        case .folder(let path): FileEntry(location: FileLocation(onThisMac: URL(fileURLWithPath: path, isDirectory: true)), kind: .folder)
        case .file(let path): FileEntry(location: FileLocation(onThisMac: URL(fileURLWithPath: path)), kind: .file)
        }
    }

    // MARK: What is mounted. All of it reads macOS's table and asks no server.

    private func mounted(_ target: ShareTarget) -> MountedShare? {
        providers.shares?.mounted().first { $0.fit(target) == .yes }
    }

    /// Where the share of a connection is mounted. One to all shares has only those it was used for.
    func mountPoints(of id: ConnectionID) -> [String] {
        guard let saved = connections.first(where: { $0.id == id }), let target = Self.target(saved), let shares = providers.shares else { return [] }
        return shares.mounted().filter { mount in
            target.share.isEmpty ? mount.serverFit(target) == .yes && knownShares[mount.mountPoint]?.connection == id : mount.fit(target) == .yes
        }.map(\.mountPoint)
    }

    /// The place on a saved connection that a folder of this Mac is, whether or not the share is still mounted.
    /// nil for a share that no connection leads to.
    func sharePlace(of url: URL) -> RemoteLocation? {
        guard let shares = providers.shares, connections.contains(where: { $0.kind == .smb }) else { return nil }
        let path = url.standardizedFileURL.path
        func holds(_ point: String) -> Bool { path == point || path.hasPrefix(point + "/") }
        let table = shares.mounted()
        if let mount = table.first(where: { holds($0.mountPoint) }) {
            let answered = knownShares[mount.mountPoint]?.hasAnswered ?? false
            func leads(_ connection: SavedConnection, _ share: String?) -> Bool {
                Self.target(connection, share: share).map { mount.fit($0) == .yes } ?? false
            }
            let known = knownShares[mount.mountPoint].flatMap { known in connections.first { $0.id == known.connection && leads($0, mount.share) } }
            guard let saved = known ?? connections.first(where: { leads($0, nil) }) ?? connections.first(where: { leads($0, mount.share) }) else { return nil }
            knownShares[mount.mountPoint] = KnownShare(connection: saved.id, share: mount.share, hasAnswered: answered)
        }
        guard let point = knownShares.keys.filter(holds).max(by: { $0.utf8.count < $1.utf8.count }), let known = knownShares[point],
              let saved = connections.first(where: { $0.id == known.connection }), case .smb(let smb) = saved.options else { return nil }
        let names = (smb.share.isEmpty ? [known.share] : []) + path.dropFirst(point.count).split(separator: "/").map(String.init)
        return names.reduce(RemoteLocation(connection: saved.id) as RemoteLocation?) { place, name in RemoteName(name).flatMap { place?.appending($0) } }
    }

    /// The place, when its share is no longer mounted there
    func lostShare(of url: URL) -> RemoteLocation? {
        guard !knownShares.isEmpty, let place = sharePlace(of: url), Mount.network(at: url.path, in: providers.shares?.table() ?? []) == nil else { return nil }
        return place
    }

    func isShare(_ location: FileLocation) -> Bool {
        location.remote.map { place in connections.first { $0.id == place.connection }?.kind == .smb } ?? false
    }

    /// The folder of a place whose share is mounted and has answered in this run. Without a look, so it can be stale.
    func answeredFolder(of location: FileLocation) -> FileLocation? {
        guard let place = location.remote, let saved = connections.first(where: { $0.id == place.connection }),
              let (target, names) = Self.parts(of: place, on: saved), let mount = mounted(target),
              knownShares[mount.mountPoint]?.hasAnswered == true else { return nil }
        return FileLocation(onThisMac: URL(fileURLWithPath: ([mount.mountPoint] + names).joined(separator: "/"), isDirectory: true))
    }

    /// The folder of a place, once its server has answered. nil when the share is not mounted: nothing mounts it here.
    func findMounted(_ location: FileLocation) async throws -> FileLocation? {
        guard let shares = providers.shares, let place = location.remote, let saved = connections.first(where: { $0.id == place.connection }),
              let (target, names) = Self.parts(of: place, on: saved), let mount = mounted(target) else { return nil }
        if knownShares[mount.mountPoint] == nil {
            knownShares[mount.mountPoint] = KnownShare(connection: saved.id, share: mount.share, hasAnswered: false)
        }
        return try await look(names, on: mount.mountPoint, shares).location
    }

    /// Why a place on a share has no list. The pane goes to the folder by itself when there is one.
    func whyNoShare(at location: FileLocation) async -> any Error {
        do { _ = try await findMounted(location) } catch { return error }
        return ShareError(.notConnected)
    }

    // MARK: Disconnecting

    /// Asks before it forces, and tells what went wrong. False when the share is still there.
    @discardableResult
    func disconnectShare(at mountPoint: String) async -> Bool {
        guard let shares = providers.shares else { return false }
        let name = (mountPoint as NSString).lastPathComponent
        defer { noteChange() }
        for force in [false, true] {
            do {
                try await shares.disconnect(mountPoint, force: force)
                return true
            } catch is CancellationError {
                return false
            } catch {
                let question: ConnectionQuestion? = switch (error as? ShareError)?.reason {
                case .busy(let app) where !force: .forceShare(name: name, app: app, isSilent: false)
                case .notAnswering where !force: .forceShare(name: name, app: nil, isSilent: true)
                default: nil
                }
                guard let question else {
                    _ = await desk.ask(.shareStays(error.localizedDescription, name: name))
                    return false
                }
                guard case .yes = await desk.ask(question) else { return false }
            }
        }
        return false
    }

    // MARK: Launch

    /// Saved tabs on a share that no connection leads to are paths, which only the disk can check. Before the windows are made,
    /// each such share is asked, away from the main thread and with a time limit. A tab on one that does not answer opens the home
    /// folder, like any tab whose folder is gone.
    func settle(_ snapshot: SessionSnapshot) async -> SessionSnapshot {
        guard let shares = providers.shares else { return snapshot }
        let table = shares.table()
        func mountPoint(_ tab: SessionTab) -> String? { tab.path.isEmpty ? nil : Mount.network(at: tab.path, in: table)?.path }
        let points = Set(snapshot.windows.flatMap(\.workspaces).flatMap(\.panes).compactMap { mountPoint($0.tab) })
        guard !points.isEmpty else { return snapshot }
        let silent = await withTaskGroup(of: String?.self) { group in
            for point in points {
                group.addTask { (try? await shares.look([], on: point)) == nil ? point : nil }
            }
            var silent: Set<String> = []
            for await point in group { if let point { silent.insert(point) } }
            return silent
        }
        var settled = snapshot
        for w in settled.windows.indices {
            for s in settled.windows[w].workspaces.indices {
                for p in settled.windows[w].workspaces[s].panes.indices {
                    let tab = settled.windows[w].workspaces[s].panes[p].tab
                    if let point = mountPoint(tab), silent.contains(point) { settled.windows[w].workspaces[s].panes[p].tab.path = "" }
                }
            }
        }
        return settled
    }
}

/// Icons for the sidebar, the shelf and menus, which must not wait for a server
@MainActor
enum PlaceIcon {
    /// The item's own icon, or a plain one for something on a share
    static func icon(of url: URL) -> NSImage {
        Mount.network(at: url.path) == nil ? NSWorkspace.shared.icon(forFile: url.path)
            : NSWorkspace.shared.icon(for: UTType(filenameExtension: url.pathExtension) ?? .folder)
    }
}
