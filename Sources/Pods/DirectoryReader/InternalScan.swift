import Foundation
import NSpaceContracts

// Private concern: every page of a folder from its provider, turned into rows

func scanFolder(_ request: ReadRequest, _ fileSystems: any FileSystemResolving) async throws
    -> (items: [FileItem], unsafeNames: Int) {
    let folder = request.location
    do {
        let provider = try await fileSystems.provider(for: folder)
        let listing = try await provider.listing(of: folder)
        if let url = folder.localURL, case .symlink? = try? await provider.stat(folder).kind { throw linkRefused(url) }
        return (visibleItems(of: listing, for: request), listing.unsafeNames)
    } catch let error as FileSystemError {
        // `detail` holds the system's own sentence, which names the folder and is in the user's language
        let message = error.detail ?? error.localizedDescription
        let cls: ErrorClass = switch error.code {
        case .permissionDenied, .notFound: .external
        default: folder.remote == nil ? .transient : error.errorClass
        }
        throw DirectoryReadError(cls, "\(message)", underlying: error)
    }
}

func visibleItems(of listing: FolderListing, for request: ReadRequest) -> [FileItem] {
    var items: [FileItem] = []
    items.reserveCapacity(listing.entries.count)
    for entry in listing.entries where request.includeHidden || !entry.isHidden { items.append(FileItem(entry)) }
    return items
}

/// The provider opens a link to a folder, as the contract asks. A pane on this Mac never did: it shows the system's
/// refusal, and V2 changes no behaviour. Remove this and the `stat` above to open such links.
private func linkRefused(_ url: URL) -> DirectoryReadError {
    let error = CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
    return DirectoryReadError(.transient, "\(error.localizedDescription)", underlying: error)
}
