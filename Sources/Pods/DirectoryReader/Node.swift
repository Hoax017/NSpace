import Foundation
import NSpaceContracts

/// Construction factory + entry point (Axiom 2: no global state, dependencies are constructor-injected)
public actor DirectoryReader: DirectoryReading {
    private let fileSystems: any FileSystemResolving
    private var generation: UInt64 = 0

    public init(fileSystems: any FileSystemResolving) { self.fileSystems = fileSystems }

    /// Loads can overlap: the generation follows the order of the calls, not that of the answers
    public func load(_ request: ReadRequest) async throws -> DirectorySnapshot {
        generation += 1
        let gen = generation
        let (items, unsafeNames) = try await scanFolder(request, fileSystems)
        return try snapshot(items, unsafeNames, request, gen)
    }

    public func arrange(_ listing: FolderListing, for request: ReadRequest) async throws -> DirectorySnapshot {
        generation += 1
        return try snapshot(visibleItems(of: listing, for: request), listing.unsafeNames, request, generation)
    }

    private func snapshot(_ found: [FileItem], _ unsafeNames: Int, _ request: ReadRequest, _ gen: UInt64) throws -> DirectorySnapshot {
        var items = found
        try Task.checkCancellation()
        sortItems(&items, by: request.sort)
        try Task.checkCancellation()
        return DirectorySnapshot(location: request.location, generation: gen, items: items, unsafeNames: unsafeNames)
    }
}
