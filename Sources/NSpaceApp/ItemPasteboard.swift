import AppKit
import NSpaceContracts

/// Items on a pasteboard, for copy and paste and for drags. Files of this Mac are the usual file URLs. An item on a server is
/// written in a type of this app only: no other app can do anything with it, and it is never dressed up as a path.
@MainActor
enum ItemPasteboard {
    static let remoteType = NSPasteboard.PasteboardType("com.nspace.remote-item")
    static let types: [NSPasteboard.PasteboardType] = [.fileURL, remoteType]

    static func writer(for item: FileLocation) -> (any NSPasteboardWriting)? {
        if let url = item.localURL { return url as NSURL }
        guard let data = try? JSONEncoder().encode(item) else { return nil }
        let entry = NSPasteboardItem()
        entry.setData(data, forType: remoteType)
        return entry
    }

    /// All or none, so that a paste never quietly leaves items out
    static func write(_ items: [FileLocation], to pasteboard: NSPasteboard) -> Bool {
        let writers = items.compactMap(writer)
        guard writers.count == items.count else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects(writers)
    }

    static func hasItems(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || pasteboard.availableType(from: [remoteType]) != nil
    }

    /// Empty when one of them cannot be read. In that type only places on servers count.
    static func read(_ pasteboard: NSPasteboard) -> [FileLocation] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard pasteboard.availableType(from: [remoteType]) != nil else { return urls.map { FileLocation(onThisMac: $0) } }
        // Asked on every mouse move of a drag
        if let last, last.name == pasteboard.name, last.change == pasteboard.changeCount { return last.items }
        let entries = (pasteboard.pasteboardItems ?? []).filter { $0.types.contains(remoteType) }
        let remote = entries.compactMap { entry in
            entry.data(forType: remoteType).flatMap { try? JSONDecoder().decode(FileLocation.self, from: $0) }
        }.filter { $0.remote?.isRoot == false }
        let items = remote.count == entries.count ? remote + urls.map { FileLocation(onThisMac: $0) } : []
        last = (pasteboard.name, pasteboard.changeCount, items)
        return items
    }

    private static var last: (name: NSPasteboard.Name, change: Int, items: [FileLocation])?
}
