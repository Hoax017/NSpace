import Foundation
import NSpaceContracts

// StashStore pod's sole public contract surface (Axiom 3): sole Commit Owner of stash shelf contents

public struct StashItem: Sendable, Hashable, Codable, Identifiable {
    public let id: UUID
    /// URL bookmark Data: still resolves after the target is moved or renamed (spec data contract)
    /// Empty for an item on a server, which has none. An older version then shows the item greyed out.
    public var bookmarkData: Data
    /// An item on a server; nil on this Mac
    public private(set) var location: FileLocation?

    public init(id: UUID = UUID(), bookmarkData: Data) {
        self.id = id
        self.bookmarkData = bookmarkData
    }

    public init(id: UUID = UUID(), remote: RemoteLocation) {
        self.init(id: id, bookmarkData: Data())
        location = .remote(remote)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), bookmarkData: try c.decode(Data.self, forKey: .bookmarkData))
        // A location this version cannot read greys out one item, and does not cost the whole shelf
        location = (try? c.decodeIfPresent(FileLocation.self, forKey: .location)).flatMap { $0?.localURL == nil ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey { case id, bookmarkData, location }
}

public struct StashError: ClassifiedError, LocalizedError {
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
