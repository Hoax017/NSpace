import Foundation
import NSpaceContracts

/// Which listings a change concerns. Spelled with `overlapKey`, so it says yes when in doubt: that costs one more request.
enum Reach {
    /// Whether a change of `item` can show in the listing of `folder`. Without real folders, parents come and go with their items.
    static func touches(_ item: FileLocation, _ folder: FileLocation, realFolders: Bool) -> Bool {
        guard let item = item.remote, let folder = folder.remote else { return true }
        if folder.mayOverlap(folder: item) { return true }
        guard let parent = item.parent else { return true }
        return realFolders ? parent.overlapKey == folder.overlapKey : item.mayOverlap(folder: folder)
    }

    static func isInside(_ location: FileLocation, _ folder: FileLocation) -> Bool {
        guard let location = location.remote, let folder = folder.remote else { return true }
        return location.mayOverlap(folder: folder)
    }
}

/// Listings in memory, with a limit on the entries they hold together
struct ListingCache {
    private struct Slot {
        let listing: RemoteListing
        var lastUse: Int
        var cost: Int { max(1, listing.entries.count) }
    }

    private let limit: Int
    private var slots: [FileLocation: Slot] = [:]
    private var uses = 0
    private(set) var cost = 0

    init(limit: Int) { self.limit = limit }

    mutating func listing(of folder: FileLocation) -> RemoteListing? {
        uses += 1
        slots[folder]?.lastUse = uses
        return slots[folder]?.listing
    }

    mutating func store(_ listing: RemoteListing) {
        remove { $0 == listing.folder }
        uses += 1
        let slot = Slot(listing: listing, lastUse: uses)
        guard slot.cost <= limit else { return }
        while cost + slot.cost > limit, let oldest = slots.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            remove { $0 == oldest }
        }
        slots[listing.folder] = slot
        cost += slot.cost
    }

    mutating func remove(where isStale: (FileLocation) -> Bool) {
        for (folder, slot) in slots where isStale(folder) {
            slots[folder] = nil
            cost -= slot.cost
        }
    }
}

/// A listing being put together, page by page
struct PartialListing {
    let folder: FileLocation
    let startedAt: ContinuousClock.Instant
    var entries: [FileEntry] = []
    var unsafeNames = 0
    var pages = 0
    /// Something changed since it began, so it is shown but not kept
    var isSpoiled = false
}
