import Foundation
import NSpaceContracts

// From a location to the bytes of a path on the server and back

package enum ServerPath {
    package static let root = Data("/".utf8)

    package static func child(_ folder: Data, _ name: Data) -> Data { folder == root ? folder + name : folder + root + name }

    package static func parent(_ path: Data) -> Data {
        guard let slash = path.lastIndex(of: UInt8(ascii: "/")), slash > path.startIndex else { return root }
        return Data(path[..<slash])
    }
}

/// A name a server may send that is not UTF-8 keeps its bytes in the id, and its name is only for the eye
package enum ServerName {
    private static let prefix = "bytes:"

    /// nil for a name that cannot be one component of a path
    package static func component(_ bytes: Data) -> RemoteLocation.Component? {
        guard isSafe(bytes) else { return nil }
        if let text = String(validating: bytes, as: UTF8.self) { return RemoteName(text).map { .init(name: $0) } }
        return RemoteName(String(decoding: bytes, as: UTF8.self)).map { .init(name: $0, id: ItemID(rawValue: prefix + bytes.base64EncodedString())) }
    }

    /// Locations are also read back from saved sessions, so an id is checked like a name from the server.
    /// nil unless it is exactly what `component` makes.
    package static func bytes(_ component: RemoteLocation.Component) -> Data? {
        guard let id = component.id else { return Data(component.name.value.utf8) }
        guard id.rawValue.hasPrefix(prefix), let bytes = Data(base64Encoded: String(id.rawValue.dropFirst(prefix.count))),
              self.component(bytes) == component else { return nil }
        return bytes
    }

    package static func isSafe(_ bytes: Data) -> Bool {
        !bytes.isEmpty && bytes != Data(".".utf8) && bytes != Data("..".utf8) && !bytes.contains(0) && !bytes.contains(UInt8(ascii: "/"))
    }
}

extension RemoteLocation {
    /// The bytes of its path on the server. nil when a part of it names nothing a server could have sent.
    package var serverPath: Data? {
        var path = ServerPath.root
        for component in components {
            guard let name = ServerName.bytes(component) else { return nil }
            path = ServerPath.child(path, name)
        }
        return path
    }
}
