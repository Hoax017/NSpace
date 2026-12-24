import Foundation
import NSpaceContracts
import Testing

@Suite struct FileItemTests {
    @Test func aRowKeepsWhatTheEntrySays() throws {
        let url = URL(fileURLWithPath: "/a/Thing.app", isDirectory: true), date = Date(timeIntervalSince1970: 5)
        let location = try #require(FileLocation(fileURL: url))
        let item = FileItem(FileEntry(location: location, kind: .folder, modified: date, isHidden: true, isPackage: true, contentTypeID: "x"))
        #expect(item == FileItem(url: url, name: "Thing.app", isDirectory: true, isPackage: true, isSymlink: false, isHidden: true,
                                 size: nil, modified: date, created: nil, contentTypeID: "x"))
        #expect(item.location == location && item.location.localURL == url)
        let link = FileItem(FileEntry(location: location, kind: .symlink(target: nil), size: 3))
        #expect(link.isSymlink && !link.isDirectory && link.size == 3)
    }

    @Test func aRemoteRowHasASafeNameAndItsOwnLocation() throws {
        let location = FileLocation.remote(RemoteLocation(connection: ConnectionID()).appending(try #require(RemoteName("a\u{202E}b"))))
        let item = FileItem(FileEntry(location: location, kind: .file))
        #expect(item.name == "a\u{FFFD}b" && item.location == location)
    }

    /// Any file URL the app holds has a location: a host or a NUL never ends the app
    @Test func everyFileURLOfThisMacHasALocation() throws {
        #expect(FileLocation(onThisMac: URL(fileURLWithPath: "/a/b/")) == FileLocation(fileURL: URL(fileURLWithPath: "/a/b")))
        #expect(FileLocation(onThisMac: try #require(URL(string: "file://server/a"))).localURL?.path == "/a")
        #expect(FileLocation(onThisMac: try #require(URL(string: "file:///a%00b"))).localURL?.path == "/a%00b")
    }
}
