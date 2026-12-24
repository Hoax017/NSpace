import Foundation
import NSpaceContracts

func failureMessage(name: String, reason: RemoteTransferFailure.Reason) -> String {
    switch reason {
    case .fileSystem(let error): error.localizedDescription
    case .unconfirmed: String(localized: "The server did not confirm the copy of \(name). Check it before you try again.")
    case .incompleteCopy: String(localized: "The copy of \(name) is not complete.")
    case .originalKept(let error): String(localized: "\(name) was copied, but the original was kept: \(error.localizedDescription)")
    case .linkNotCopied: String(localized: "\(name) is a link that cannot be kept at the destination.")
    case .noContent: String(localized: "\(name) has no content that can be copied.")
    case .unsafeNames(let count): String(localized: "\(name) holds \(count) items with unsafe names, which were not copied.")
    case .nameRefused: String(localized: "The destination does not accept the name of \(name).")
    case .nestedTooDeep: String(localized: "\(name) is nested too deeply to be copied.")
    case .cannotReplace: String(localized: "\(name) cannot take the place of the item that is there.")
    }
}
