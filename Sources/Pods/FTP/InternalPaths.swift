import Foundation
import NSpaceContracts

// Private concern: from a location to the bytes of a path in a command, and from bytes in a listing to a name

/// Names are bytes on the server. One that is not UTF-8 keeps them in the id, and its name is only for the eye.
enum ServerName {
    private static let prefix = "bytes:"

    /// nil for a name that cannot be one component of a path, or that no command could hold
    static func component(_ bytes: Data) -> RemoteLocation.Component? {
        guard isSafe(bytes) else { return nil }
        if let text = String(validating: bytes, as: UTF8.self) { return RemoteName(text).map { .init(name: $0) } }
        return RemoteName(String(decoding: bytes, as: UTF8.self)).map { .init(name: $0, id: ItemID(rawValue: prefix + bytes.base64EncodedString())) }
    }

    /// Locations are also read back from saved sessions, so an id is checked like a name from the server.
    /// nil unless it is exactly what `component` makes.
    static func bytes(_ component: RemoteLocation.Component) -> Data? {
        guard let id = component.id else { return Data(component.name.value.utf8) }
        guard id.rawValue.hasPrefix(prefix), let bytes = Data(base64Encoded: String(id.rawValue.dropFirst(prefix.count))),
              self.component(bytes) == component else { return nil }
        return bytes
    }

    static func isSafe(_ bytes: Data) -> Bool {
        !bytes.isEmpty && bytes != Data(".".utf8) && bytes != Data("..".utf8) && !bytes.contains(UInt8(ascii: "/")) && Command.canHold(bytes)
    }
}

/// An item as the user sees it and as the server knows it
struct Place: Sendable {
    static let slash = Data("/".utf8)

    let remote: RemoteLocation
    /// Always begins with "/", so it can never pass for an option
    let path: Data

    var location: FileLocation { .remote(remote) }
    var isRoot: Bool { remote.isRoot }
    /// The last component, as the server writes it
    var name: Data { isRoot ? Data() : Data(path.suffix(from: path.lastIndex(of: UInt8(ascii: "/"))! + 1)) }

    static func root(_ connection: ConnectionID) -> Place { Place(remote: RemoteLocation(connection: connection), path: slash) }

    func child(_ component: RemoteLocation.Component, _ bytes: Data) -> Place {
        Place(remote: remote.appending(component.name, id: component.id), path: isRoot ? path + bytes : path + Self.slash + bytes)
    }

    /// The root has itself
    var parent: Place {
        guard let above = remote.parent, let slash = path.lastIndex(of: UInt8(ascii: "/")) else { return self }
        return Place(remote: above, path: above.isRoot ? Self.slash : Data(path[..<slash]))
    }

    /// A hidden name beside this one that nobody else has
    func beside(_ prefix: String) -> Place {
        let name = prefix + UUID().uuidString
        return parent.child(.init(name: RemoteName(sanitizing: name)), Data(name.utf8))
    }
}

extension FTP {
    func place(_ location: FileLocation) throws -> Place {
        guard let remote = location.remote, remote.connection == connection else { throw FileSystemError(.invalidRequest, at: location) }
        let place = try remote.components.reduce(Place.root(connection)) {
            guard let bytes = ServerName.bytes($1) else { throw FileSystemError(.invalidRequest, at: location) }
            // Only a name the user typed can still be one that would end the command
            guard ServerName.isSafe(bytes) else { throw FileSystemError(.invalidName, at: location) }
            return $0.child($1, bytes)
        }
        // Servers cut longer lines, and the rest would be another command
        guard place.path.count <= 3000 else { throw FileSystemError(.invalidName, at: location) }
        return place
    }

    /// For an item about to be made
    func newPlace(_ location: FileLocation) throws -> Place {
        let place = try place(location)
        guard !place.isRoot else { throw FileSystemError(.alreadyExists, at: location) }
        return place
    }
}
