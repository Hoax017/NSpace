import Foundation
import NSpaceContracts

// Private concern: names at the target

/// What two names have in common when the target may take them for one. Bytes, because `String` equates spellings.
struct NameKey: Hashable {
    private let bytes: [UInt8]

    init(_ name: RemoteName, rules: NameRules) {
        // An unknown case rule counts as "may be the same", which costs a question or a number and never a file
        bytes = Array((rules.isCaseSensitive == true
            ? name.value : name.value.precomposedStringWithCanonicalMapping.lowercased()).utf8)
    }
}

/// The names of one target folder: those that are there, and those this transfer will use
struct NameTable {
    let rules: NameRules
    private var taken: Set<NameKey>

    init(rules: NameRules, existing: [FileEntry] = []) {
        self.rules = rules
        taken = Set(existing.compactMap { $0.location.itemName.map { NameKey($0, rules: rules) } })
    }

    func isTaken(_ name: RemoteName) -> Bool { taken.contains(NameKey(name, rules: rules)) }
    mutating func claim(_ name: RemoteName) { taken.insert(NameKey(name, rules: rules)) }

    /// `name`, or "name 2", "name 3"… when it is taken, and claims it
    mutating func claimFree(_ name: RemoteName, isFolder: Bool) -> RemoteName {
        var candidate = name, number = 2
        while isTaken(candidate) {
            candidate = numbered(name, number, isFolder: isFolder)
            number += 1
        }
        claim(candidate)
        return candidate
    }

    private func numbered(_ name: RemoteName, _ number: Int, isFolder: Bool) -> RemoteName {
        // "v1.2" is a folder's whole name, while a file keeps its extension
        let ext = isFolder ? "" : (name.value as NSString).pathExtension
        let suffix = " \(number)" + (ext.isEmpty ? "" : ".\(ext)")
        var stem = ext.isEmpty ? name.value : String(name.value.dropLast(ext.count + 1))
        while let limit = rules.maxNameBytes, !stem.isEmpty, stem.utf8.count + suffix.utf8.count > limit { stem.removeLast() }
        return RemoteName(stem + suffix) ?? name
    }
}

extension FileLocation {
    /// nil at a root. A file URL spells "é" as two characters and most servers as one, while this Mac takes both for one name.
    var itemName: RemoteName? {
        switch self {
        case .local(let local):
            local.path == "/" ? nil : RemoteName(local.url.lastPathComponent.precomposedStringWithCanonicalMapping)
        case .remote(let remote): remote.name
        }
    }

    /// `name` comes from `nameForTarget`, so on this Mac it holds no control character and fits
    func child(_ name: RemoteName) -> FileLocation {
        switch self {
        case .local(let local):
            FileLocation(fileURL: local.url.appendingPathComponent(name.value, isDirectory: false)) ?? self
        case .remote(let remote): .remote(remote.appending(name))
        }
    }

    func nameForTarget(_ name: RemoteName) -> RemoteName {
        if case .local = self { RemoteName(sanitizing: name.local.precomposedStringWithCanonicalMapping) } else { name }
    }

    func isSameFileSystem(as other: FileLocation) -> Bool {
        remote != nil && remote?.connection == other.remote?.connection
    }

    /// Whether this is `folder` or may lie inside it
    func mayOverlap(folder: FileLocation) -> Bool {
        guard let own = remote, let above = folder.remote else { return false }
        return own.mayOverlap(folder: above)
    }
}

/// Whether a link still points inside the copied folder. `depth` counts the folders between that folder and the link.
/// ".." is accepted only at the start: after a name it could go up from wherever another link leads.
func linkStaysInside(_ target: String, depth: Int) -> Bool {
    guard !target.isEmpty, !target.utf8.contains(0), target.utf8.first != UInt8(ascii: "/") else { return false }
    var ups = 0, hasDescended = false
    for part in target.utf8.split(separator: UInt8(ascii: "/")) where !part.elementsEqual(".".utf8) {
        guard part.elementsEqual("..".utf8) else { hasDescended = true; continue }
        guard !hasDescended else { return false }
        ups += 1
    }
    return ups <= depth
}

/// Sizes come from a server, and two huge ones must not overflow
func adding(_ total: Int64, _ size: Int64?) -> Int64 {
    let (sum, overflow) = total.addingReportingOverflow(max(0, size ?? 0))
    return overflow ? .max : sum
}
