import Foundation
import NSpaceContracts

// BookmarkStore pod's sole public contract surface (Axiom 3): sole Commit Owner of custom bookmarks

public struct BookmarkItem: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    public var name: String
    /// URL bookmark Data: still resolves after the target is moved or renamed (spec data contract)
    /// Empty for a place on a server, which has none. An older version then shows the bookmark greyed out.
    public var bookmarkData: Data
    /// A place on a server; nil on this Mac
    public private(set) var location: FileLocation?

    public init(id: UUID = UUID(), name: String, bookmarkData: Data) {
        self.id = id
        self.name = name
        self.bookmarkData = bookmarkData
    }

    public init(id: UUID = UUID(), name: String, remote: RemoteLocation) {
        self.init(id: id, name: name, bookmarkData: Data())
        location = .remote(remote)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                  bookmarkData: try c.decode(Data.self, forKey: .bookmarkData))
        // A location this version cannot read greys out one bookmark, and does not cost all of them
        location = (try? c.decodeIfPresent(FileLocation.self, forKey: .location)).flatMap { $0?.localURL == nil ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey { case id, name, bookmarkData, location }
}

public struct BookmarkError: ClassifiedError, LocalizedError {
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    /// What `localizedDescription` gives on `any Error`, which is how the app receives it
    public var errorDescription: String? { localizedDescription }

    init(_ cls: ErrorClass, _ message: LocalizedStringResource) {
        self.errorClass = cls
        var english = message
        english.locale = Locale(identifier: "en")
        self.localizedDescription = String(localized: message)
        self.technicalDescription = String(localized: english)
    }
}
