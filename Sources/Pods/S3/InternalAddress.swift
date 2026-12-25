import Foundation
import NSpaceContracts
import NSpaceWeb

// Private concern: from a location to the address of a request. Requests are only ever built here, from the connection's own
// endpoint. What a server sends can change the region, which is a plain word, and nothing else about where a request goes.

struct Endpoint: Sendable {
    let connection: ConnectionID
    let isSecure: Bool
    /// As the connection has it, or Amazon's own when it has none. The user knows the server by it.
    let host: String
    let port: Int
    /// The bucket that is the root of the connection. nil: the root shows all buckets.
    let bucket: String?
    /// What the connection says, or the name of the server. A server may correct it.
    let region: String
    /// The name of the server then depends on the region
    let isAmazon: Bool
    private let prefersPath: Bool

    init(_ profile: ConnectionProfile) throws {
        connection = profile.id
        isSecure = profile.options["tls"] != "false"
        let standardPort = isSecure ? 443 : 80
        port = profile.port ?? standardPort
        guard (1...65_535).contains(port) else { throw FileSystemError(.invalidRequest) }
        let typed = profile.host.lowercased()
        let amazon = typed.wholeMatch(of: /s3(?:[.-]([a-z0-9-]+))?\.amazonaws\.com(?:\.cn)?/)
        isAmazon = typed.isEmpty || amazon != nil
        let region = profile.options["region"] ?? amazon?.1.map(String.init) ?? "us-east-1"
        guard Self.isRegion(region) else { throw FileSystemError(.invalidRequest) }
        self.region = region
        if isAmazon {
            host = typed.isEmpty ? Self.amazon(region) : typed
        } else {
            // A host that could end the authority, or hold a second one, would send the signature to somebody else
            guard typed.unicodeScalars.allSatisfy({ !"/\\@?#[] \"<>".unicodeScalars.contains($0) && $0.value > 32 && $0.value != 127 }) else {
                throw FileSystemError(.invalidRequest)
            }
            let written = typed.contains(":") ? "[\(typed.replacingOccurrences(of: "%", with: "%25"))]" : typed
            guard let url = URL(string: "https://\(written)"), let host = url.host(percentEncoded: true), !host.isEmpty, url.port == nil,
                  url.user() == nil, url.path().isEmpty else { throw FileSystemError(.invalidRequest) }
            self.host = host.lowercased()
        }
        bucket = profile.options["bucket"].flatMap { $0.isEmpty ? nil : $0 }
        guard bucket.map({ RemoteName($0) != nil }) != false else { throw FileSystemError(.invalidRequest) }
        // An address of numbers, or one word such as "nas", has no names below it
        prefersPath = profile.options["pathStyle"] == "true" || host.contains(":") || !host.contains(".") || host.allSatisfy { $0.isNumber || $0 == "." }
    }

    static func isRegion(_ text: String) -> Bool { text.utf8.count <= 64 && text.wholeMatch(of: /[a-z0-9]+(-[a-z0-9]+)*/) != nil }

    private static func amazon(_ region: String) -> String { "s3.\(region).amazonaws.com" + (region.hasPrefix("cn-") ? ".cn" : "") }

    /// Where a request goes: "https://bucket.example.com:9000", and the path up to and with the key, encoded
    func address(bucket: String?, key: String, region: String) -> (origin: String, host: String, path: String) {
        var server = isAmazon ? Self.amazon(region) : host
        if server.contains(":") { server = "[\(server)]" }
        var path = "/" + Signer.encoded(key, asPath: true)
        if let bucket {
            if usesPath(bucket) {
                path = "/" + Signer.encoded(bucket) + (key.isEmpty ? "/" : path)
            } else {
                server = "\(bucket).\(server)"
            }
        }
        if port != (isSecure ? 443 : 80) { server += ":\(port)" }
        return ("\(isSecure ? "https" : "http")://\(server)", server, path)
    }

    /// A bucket becomes a part of the host name only if it is one plain label. That keeps the request on our own server whatever
    /// the bucket is called, and a name with a dot has no certificate.
    private func usesPath(_ bucket: String) -> Bool {
        prefersPath || bucket.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{1,61})[a-z0-9]/) == nil
    }

    /// For the checks before each request. The user is asked about the server of the connection, not about each bucket of it.
    var server: WebServer { WebServer(connection: connection, name: host, port: port, isSecure: isSecure) { [self] in isOwn(host: $0) } }

    /// Whether this host belongs to the connection, for requests, certificates and consent
    func isOwn(host name: String) -> Bool {
        if isAmazon { return name.wholeMatch(of: /(?:[a-z0-9-]+\.)?s3\.[a-z0-9-]+\.amazonaws\.com(?:\.cn)?/) != nil }
        let own = WebServer.plain(host), name = WebServer.plain(name)
        return name == own || name.hasSuffix(".\(own)")
    }
}

/// What a location means on the server
struct Place: Sendable {
    let location: RemoteLocation
    /// nil at the root of a connection that shows all buckets
    let bucket: String?
    let names: [RemoteName]
    /// The location was handed out for a folder
    let isKnownFolder: Bool

    /// The key of a file with this location
    var key: String { names.map(\.value).joined(separator: "/") }
    /// What the keys of everything in the folder begin with
    var prefix: String { names.isEmpty ? "" : key + "/" }
    /// A bucket, or the list of buckets: NSpace does not make or remove these
    var isTop: Bool { names.isEmpty }
    var file: FileLocation { .remote(Self.canonical(location, isFolder: false)) }
    var folder: FileLocation { .remote(Self.canonical(location, isFolder: true)) }

    /// S3 can hold a file "a" and a folder "a" side by side. The id tells them apart, so that deleting one never takes the other.
    static let folderID = ItemID(rawValue: "/")
    static let longestKey = 1024

    static func canonical(_ location: RemoteLocation, isFolder: Bool) -> RemoteLocation {
        let last = location.components.count - 1
        return RemoteLocation(connection: location.connection, components: location.components.enumerated().map {
            .init(name: $1.name, id: $0 < last || isFolder ? folderID : nil)
        })
    }

    var isHidden: Bool { location.name?.value.utf8.first == UInt8(ascii: ".") }
    func child(_ name: RemoteName, isFolder: Bool) -> FileLocation {
        .remote(Self.canonical(location.appending(name), isFolder: isFolder))
    }
}
