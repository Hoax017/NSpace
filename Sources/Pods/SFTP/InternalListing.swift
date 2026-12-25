import Foundation
import NSpaceContracts
import NSpaceSSH

// Private concern: listings. Several requests for names are on their way at once, and a page is handed out as soon as it is
// full. Between two pages the folder stays open on the server, for a limited time.

/// One caller at a time
final class Listing: @unchecked Sendable {
    private static let most = 1_000_000

    let folder: FileLocation
    let session: Session
    private let handle: Data
    private var pending: [Answer] = []
    private var window = 2
    private var seen: Set<Data> = []
    /// Every name the server sent, the useless ones too: those alone could go on for ever
    private var received = 0
    private(set) var isAtEnd = false

    init(_ folder: FileLocation, _ session: Session, handle: Data) {
        self.folder = folder
        self.session = session
        self.handle = handle
    }

    /// The next names, at least `count` unless the folder ends. The number of names left out comes with them.
    func next(_ count: Int) async throws -> (names: [ListedName], unsafe: Int) {
        var names: [ListedName] = [], unsafe = 0
        while !isAtEnd, names.count < count {
            while pending.count < window { pending.append(session.send(.readdir) { $0.add(handle) }) }
            let reply = try await pending[0].reply(at: folder)
            pending.removeFirst()
            switch reply {
            case .names(let batch):
                // Neither the end nor a name: asking again could go on for ever
                guard !batch.isEmpty else { throw FileSystemError(.serverFailure, at: folder) }
                for item in batch where item.name != Data(".".utf8) && item.name != Data("..".utf8) {
                    // Twice the same name would be two items at one place
                    if ServerName.isSafe(item.name), seen.insert(item.name).inserted { names.append(item) } else { unsafe += 1 }
                }
                received += batch.count
                guard received <= Self.most else {
                    throw FileSystemError(.serverFailure, at: folder, detail: String(localized: "This folder holds too many items to be listed."))
                }
                window = min(8, window + 1)
            case .status(let status) where status.code == ServerStatus.endOfFile:
                isAtEnd = true
            case .status(let status):
                throw status.error(at: folder)
            default:
                throw FileSystemError(.serverFailure, at: folder)
            }
        }
        return (names, unsafe)
    }

    func close() { _ = session.close(handle) }
}

/// The listings between two pages. A cursor works once: a caller that lost the page starts again.
final class OpenListings: Sendable {
    private static let most = 16, longestPause: Duration = .seconds(60)
    private struct Kept {
        let listing: Listing
        let since: ContinuousClock.Instant
    }

    private let kept = Locked<[String: Kept]>([:])

    func keep(_ listing: Listing) -> ListCursor {
        let token = UUID().uuidString
        let dropped = kept.withLock { kept -> Kept? in
            defer { kept[token] = Kept(listing: listing, since: .now) }
            guard kept.count >= Self.most, let oldest = kept.min(by: { $0.value.since < $1.value.since }) else { return nil }
            return kept.removeValue(forKey: oldest.key)
        }
        dropped?.listing.close()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.longestPause.seconds) { [weak self] in
            self?.kept.withLock { $0.removeValue(forKey: token) }?.listing.close()
        }
        return ListCursor(token: token)
    }

    func take(_ cursor: ListCursor, for folder: FileLocation) throws -> Listing {
        let found = kept.withLock { kept -> Kept? in
            guard kept[cursor.token]?.listing.folder == folder else { return nil }
            return kept.removeValue(forKey: cursor.token)
        }
        guard let found, found.listing.session.isAlive else { throw FileSystemError(.cursorExpired, at: folder) }
        return found.listing
    }
}

extension SFTPFileSystem {
    func listPage(_ folder: FileLocation, _ path: Data, after cursor: ListCursor?) async throws -> ListPage {
        let listing = if let cursor { try listings.take(cursor, for: folder) } else { try await openFolder(folder, path) }
        do {
            let (names, unsafe) = try await listing.next(settings.pageSize)
            let entries = try await entries(names, in: folder, path, listing.session)
            if listing.isAtEnd { listing.close() }
            return ListPage(entries: entries, next: listing.isAtEnd ? nil : listings.keep(listing), unsafeNames: unsafe)
        } catch {
            listing.close()
            throw error
        }
    }

    func openFolder(_ folder: FileLocation, _ path: Data) async throws -> Listing {
        let session = try await session(at: folder)
        do {
            return Listing(folder, session, handle: try await session.open(.opendir, at: folder) { $0.add(path) })
        } catch let error as FileSystemError where [.notFound, .serverFailure].contains(error.code) && session.isAlive {
            // OpenSSH says "no such file" for a file too. Here a link counts as what it points to.
            let target = try await session.send(.stat) { $0.add(path) }.attributes(at: folder)
            throw target.type == FileType.folder ? error : FileSystemError(.wrongKind, at: folder)
        }
    }

    /// Reads the targets of links, and what a listing leaves out, all at once
    private func entries(_ names: [ListedName], in folder: FileLocation, _ path: Data, _ session: Session) async throws -> [FileEntry] {
        guard let remote = folder.remote else { throw FileSystemError(.invalidRequest, at: folder) }
        struct Item {
            let location: FileLocation
            var attributes: Attributes
            var details: Answer?
            var target: Answer?
        }
        var items: [Item] = []
        items.reserveCapacity(names.count)
        for name in names {
            guard let component = ServerName.component(name.name) else { continue }
            let location = FileLocation.remote(remote.appending(component.name, id: component.id))
            var item = Item(location: location, attributes: name.attributes)
            let own = ServerPath.child(path, name.name)
            if item.attributes.type == nil {
                switch name.typeLetter {
                case UInt8(ascii: "d"): item.attributes.set(type: FileType.folder)
                case UInt8(ascii: "-"): item.attributes.set(type: FileType.file)
                case UInt8(ascii: "l"): item.attributes.set(type: FileType.link)
                default: item.details = session.send(.lstat) { $0.add(own) }
                }
            }
            if item.attributes.type == FileType.link { item.target = session.readLink(own) }
            items.append(item)
        }
        var entries: [FileEntry] = []
        entries.reserveCapacity(items.count)
        for item in items {
            var attributes = item.attributes
            // Gone since, or not allowed: it shows with what is known
            if let details = item.details, case .attributes(let found) = try await details.reply(at: item.location) { attributes = found }
            entries.append(attributes.entry(item.location, target: try await item.target?.linkTarget(at: item.location)))
        }
        return entries
    }

    /// Whether the folder holds this very spelling
    func holds(_ name: Data, in folder: FileLocation, _ path: Data) async throws -> Bool {
        let listing = try await openFolder(folder, path)
        defer { listing.close() }
        while !listing.isAtEnd {
            if try await listing.next(settings.pageSize).names.contains(where: { $0.name == name }) { return true }
        }
        return false
    }
}

extension Attributes {
    fileprivate mutating func set(type: UInt32) { permissions = (permissions ?? 0) & ~FileType.mask | type }
}
