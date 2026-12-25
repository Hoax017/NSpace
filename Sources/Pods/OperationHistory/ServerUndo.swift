import Foundation
import NSpaceContracts

// Undo of what reached or left a server. Every item is looked at first, through the file systems the caller gives, and
// anything that is not as the operation left it refuses the whole line: undo never removes what changed since.

extension [LandedChange] {
    /// More than this would make the history file large. The whole operation is then remembered without an undo.
    static var limit: Int { 5000 }

    /// A file without a version cannot be recognized later, so its step cannot be undone
    func steps(isRename: Bool) -> [HistoryStep] {
        map { change in
            switch change {
            case .created(let entry):
                guard count <= Self.limit, entry.canBeRecognized else { return .joined(at: entry.location) }
                return .created(at: entry.location, version: entry.contentVersion)
            case .moved(let from, let entry):
                guard count <= Self.limit, entry.canBeRecognized else { return .joined(at: entry.location) }
                return isRename ? .renamed(from: from, to: entry.location, version: entry.contentVersion)
                                : .moved(from: from, to: entry.location, version: entry.contentVersion)
            case .joined(let item): return .joined(at: item)
            }
        }
    }
}

private extension FileEntry {
    /// The version of a folder says nothing about what is in it, so it is not used
    var contentVersion: ContentVersion? { kind == .folder ? nil : version }
    var canBeRecognized: Bool { kind == .folder || version != nil }

    /// Whether this is still what a step recorded. Without a version that was a folder.
    func isAsLeft(_ recorded: ContentVersion?) -> Bool {
        recorded.map { kind != .folder && version == $0 } ?? (kind == .folder)
    }
}

private extension FileLocation {
    var shown: String { localURL?.path ?? remote?.displayPath ?? "/" }
}

/// How to take back a line that touched a server. Nothing in it is a guess.
public struct ServerUndoPlan: Sendable, Equatable {
    public struct Move: Sendable, Equatable {
        public let current: FileLocation
        public let original: FileLocation
        public let isRename: Bool
    }

    /// To the Trash of this Mac
    public internal(set) var discards: [URL] = []
    /// To the trash of their server
    public internal(set) var trashes: [FileLocation] = []
    /// For good, because their server has no trash: ask first. What a folder holds comes before the folder.
    public internal(set) var deletions: [FileLocation] = []
    /// Of `deletions`. An item without one is a folder, to be deleted only when empty.
    public internal(set) var versions: [FileLocation: ContentVersion] = [:]
    public internal(set) var moves: [Move] = []
    public internal(set) var restores: [TrashedEntry] = []
    public internal(set) var blockers: [HistoryUndoBlocker] = []
    public internal(set) var leftInPlace = 0
    public internal(set) var alreadyGone = 0
}

public enum ServerUndoPlanner {
    /// Whether a line belongs here. Any other is undone with paths of this Mac, by `HistoryUndoPlanner`.
    public static func handles(_ group: HistoryGroup) -> Bool {
        group.steps.contains { step in
            switch step {
            case .created(_, let version), .moved(_, _, let version), .renamed(_, _, let version): version != nil || step.touchesServer
            case .trashed: step.touchesServer
            case .joined: false
            }
        }
    }

    /// Throws when a place cannot be reached. The line then stays as it is.
    public static func plan(_ group: HistoryGroup, files: any FileSystemResolving) async throws -> ServerUndoPlan {
        var plan = ServerUndoPlan()
        var created: [(item: FileLocation, version: ContentVersion?)] = []
        for step in group.steps.reversed() {
            switch step {
            case .joined: plan.leftInPlace += 1
            case .created(let item, let version): created.append((item, version))
            case .moved(let from, let to, let version):
                try await check(from, to, version, isRename: false, files, &plan)
            case .renamed(let from, let to, let version):
                try await check(from, to, version, isRename: true, files, &plan)
            case .trashed(let entry):
                // The trash of a server cannot be listed. `restore` refuses when the place was taken, and says so.
                if try await look(at: entry.original, files) != nil { plan.blockers.append(.occupied(entry.original.shown)) }
                plan.restores.append(entry)
            }
        }
        try await check(created.reversed(), files, &plan)
        return plan
    }

    private static func look(at item: FileLocation, _ files: any FileSystemResolving) async throws -> FileEntry? {
        do { return try await files.provider(for: item).stat(item) } catch let error as FileSystemError where error.code == .notFound {
            // A connection that was removed says "not found" too, and must not count as "the item is gone"
            _ = try await files.provider(for: item)
            return nil
        }
    }

    private static func check(_ from: FileLocation, _ to: FileLocation, _ version: ContentVersion?, isRename: Bool,
                              _ files: any FileSystemResolving, _ plan: inout ServerUndoPlan) async throws {
        guard let now = try await look(at: to, files) else { return plan.blockers.append(.missing(to.shown)) }
        guard now.isAsLeft(version) else { return plan.blockers.append(.changed(to.shown)) }
        // After a change of letter case only, the old name can still find the item, under its new name
        if let other = try await look(at: from, files), other.location != now.location { return plan.blockers.append(.occupied(from.shown)) }
        plan.moves.append(.init(current: to, original: from, isRename: isRename))
    }

    /// Parents first. Folders are listed, which also tells what their files are now, so that few single questions are needed.
    private static func check(_ created: [(item: FileLocation, version: ContentVersion?)], _ files: any FileSystemResolving,
                              _ plan: inout ServerUndoPlan) async throws {
        let known = Set(created.map { ItemKey($0.item) })
        var listed: [ItemKey: FileEntry] = [:]
        var folders: Set<ItemKey> = []
        var present: [(item: FileLocation, version: ContentVersion?)] = []
        for (item, version) in created {
            try Task.checkCancellation()
            let isInside = item.parent.map { folders.contains(ItemKey($0)) } ?? false
            guard let now = isInside ? listed[ItemKey(item)] : try await look(at: item, files) else {
                plan.alreadyGone += 1
                continue
            }
            guard now.isAsLeft(version) else {
                plan.blockers.append(.changed(item.shown))
                continue
            }
            present.append((item, version))
            guard now.kind == .folder else { continue }
            folders.insert(ItemKey(item))
            let contents = try await files.provider(for: item).listing(of: item)
            for entry in contents.entries {
                listed[ItemKey(entry.location)] = entry
                // The Finder leaves one in any folder it shows
                let isLitter = entry.location.localURL?.lastPathComponent == ".DS_Store"
                if !known.contains(ItemKey(entry.location)), !isLitter { plan.blockers.append(.changed(entry.location.shown)) }
            }
            if contents.unsafeNames > 0 { plan.blockers.append(.changed(item.shown)) }
        }
        var hasTrash: [ConnectionID: Bool] = [:]
        for (item, version) in present.reversed() {
            let isTop = item.parent.map { !folders.contains(ItemKey($0)) } ?? true
            guard let connection = item.remote?.connection else {
                if isTop, let url = item.localURL { plan.discards.append(url) }
                continue
            }
            if hasTrash[connection] == nil {
                hasTrash[connection] = try await files.provider(for: item).capabilities(at: item).supports(.trash)
            }
            if hasTrash[connection] == true {
                if isTop { plan.trashes.append(item) }
            } else {
                plan.deletions.append(item)
                plan.versions[item] = version
            }
        }
    }
}

private extension HistoryStep {
    var touchesServer: Bool { locations.contains { $0.remote != nil } }
}

/// This Mac can spell "é" in two ways for one file, and a listing may use the other one
private enum ItemKey: Hashable {
    case local(String)
    case remote(FileLocation)

    init(_ item: FileLocation) {
        self = item.localURL.map { .local($0.standardizedFileURL.path.precomposedStringWithCanonicalMapping) } ?? .remote(item)
    }
}
