import Foundation
import NSpaceContracts

extension FileLocation {
    /// The same names on a server. Code that took this for a local path would act on `url` itself, so a test puts a real
    /// file at `url`, passes the twin, and checks that the file is untouched.
    public static func remoteTwin(of url: URL, on connection: ConnectionID = ConnectionID()) -> FileLocation {
        .remote(RemoteLocation(connection: connection, components: url.path.split(separator: "/").map {
            .init(name: RemoteName(String($0))!)
        }))
    }
}
