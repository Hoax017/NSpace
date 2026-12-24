import Foundation
import NSpaceContracts

// Private concern: the saved form of a step. A step on this Mac is written as paths, as it always was, so old files load
// and older versions read new ones. A remote step leaves every path empty and puts the locations next to them: an older
// version then finds nothing at "" and touches nothing.

private enum SavedStep: Codable {
    case created(path: String, at: FileLocation?, version: ContentVersion?)
    case moved(from: String, to: String, fromLocation: FileLocation?, toLocation: FileLocation?, version: ContentVersion?)
    case renamed(from: String, to: String, fromLocation: FileLocation?, toLocation: FileLocation?, version: ContentVersion?)
    case trashed(original: String, trashed: String, entry: TrashedEntry?)
    case joined(path: String, at: FileLocation?)
}

extension HistoryStep: Codable {
    public func encode(to encoder: any Encoder) throws {
        let paths = locations.compactMap { $0.localURL?.path }
        let isLocal = paths.count == locations.count
        func path(_ index: Int) -> String { isLocal ? paths[index] : "" }
        func place(_ location: FileLocation) -> FileLocation? { isLocal ? nil : location }

        let saved: SavedStep = switch self {
        case .created(let item, let version): .created(path: path(0), at: place(item), version: version)
        case .moved(let from, let to, let version):
            .moved(from: path(0), to: path(1), fromLocation: place(from), toLocation: place(to), version: version)
        case .renamed(let from, let to, let version):
            .renamed(from: path(0), to: path(1), fromLocation: place(from), toLocation: place(to), version: version)
        case .trashed(let entry): .trashed(original: path(0), trashed: path(1), entry: isLocal ? nil : entry)
        case .joined(let item): .joined(path: path(0), at: place(item))
        }
        try saved.encode(to: encoder)
    }

    public init(from decoder: any Decoder) throws {
        switch try SavedStep(from: decoder) {
        case .created(let path, let item, let version):
            self = Self.place(item, path).map { .created(at: $0, version: version) } ?? .unknown
        case .moved(let from, let to, let fromLocation, let toLocation, let version):
            self = Self.places(fromLocation, from, toLocation, to).map { .moved(from: $0, to: $1, version: version) } ?? .unknown
        case .renamed(let from, let to, let fromLocation, let toLocation, let version):
            self = Self.places(fromLocation, from, toLocation, to).map { .renamed(from: $0, to: $1, version: version) } ?? .unknown
        case .trashed(let original, let trashed, let entry):
            self = entry.map { .trashed($0) } ?? Self.places(nil, original, nil, trashed)
                .map { .trashed(TrashedEntry(original: $0, trashed: $1)) } ?? .unknown
        case .joined(let path, let item):
            self = Self.place(item, path).map { .joined(at: $0) } ?? .unknown
        }
    }

    /// What is left of a remote step after an older version saved the file again: undo leaves it alone, and the rest of
    /// the history still loads
    private static let unknown = HistoryStep.joined(path: "/")

    /// An empty or relative path would become one under the working folder
    private static func place(_ location: FileLocation?, _ path: String) -> FileLocation? {
        location ?? (path.hasPrefix("/") ? FileLocation(onThisMac: URL(fileURLWithPath: path)) : nil)
    }

    private static func places(_ a: FileLocation?, _ pathA: String, _ b: FileLocation?, _ pathB: String) -> (FileLocation, FileLocation)? {
        guard let first = place(a, pathA), let second = place(b, pathB) else { return nil }
        return (first, second)
    }
}
