import Foundation
import NSpaceContracts

// VolumeInfo pod's sole public contract surface (Axiom 3): mounted volume enumeration / change signals / eject

public struct VolumeItem: Sendable, Hashable {
    public let name: String
    public let url: URL
    public let totalCapacity: Int64
    public let availableCapacity: Int64
    public let isEjectable: Bool
    public let isRemovable: Bool
    /// The internal root volume ("/") shows no eject button
    public let isRoot: Bool
    /// On a server. What is known of it comes from the kernel's table: its capacity is the last one macOS heard of.
    public let isNetwork: Bool
    public let isReadOnly: Bool

    public init(name: String, url: URL, totalCapacity: Int64, availableCapacity: Int64,
                isEjectable: Bool, isRemovable: Bool, isRoot: Bool,
                isNetwork: Bool = false, isReadOnly: Bool = false) {
        self.name = name; self.url = url
        self.totalCapacity = totalCapacity; self.availableCapacity = availableCapacity
        self.isEjectable = isEjectable; self.isRemovable = isRemovable; self.isRoot = isRoot
        self.isNetwork = isNetwork; self.isReadOnly = isReadOnly
    }
}

public struct VolumeError: ClassifiedError, LocalizedError {
    public let errorClass: ErrorClass
    public let localizedDescription: String
    /// The same message in English, whatever the app's language: for logs
    public let technicalDescription: String
    public var errorDescription: String? { localizedDescription }

    init(_ cls: ErrorClass, _ message: LocalizedStringResource) {
        self.errorClass = cls
        var english = message
        english.locale = Locale(identifier: "en")
        self.localizedDescription = String(localized: message)
        self.technicalDescription = String(localized: english)
    }
}
