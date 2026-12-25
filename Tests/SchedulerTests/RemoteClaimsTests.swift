import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Scheduler
import Testing

@Suite struct RemoteClaimsTests {
    private let connection = ConnectionID()

    private func remote(_ path: String) -> FileLocation { .remoteTwin(of: URL(fileURLWithPath: path), on: connection) }
    private func local(_ path: String) -> FileLocation { FileLocation(onThisMac: URL(fileURLWithPath: path)) }
    private func claims(_ kind: OperationSpec.Kind, _ sources: [FileLocation], to destination: FileLocation? = nil,
                        named name: String? = nil) -> PathClaims {
        PathClaims(spec: OperationSpec(kind: kind, sources: sources, destination: destination, newName: name))
    }

    @Test func aFolderOnAServerExcludesWhatIsInside() {
        let folder = claims(.trash, [remote("/a/b")])
        #expect(folder.conflicts(with: claims(.copy, [remote("/a/b/c/d")], to: local("/x"))))
        #expect(folder.conflicts(with: claims(.copy, [remote("/A/B")], to: local("/x"))), "the letter case may not count there")
        #expect(!folder.conflicts(with: claims(.copy, [remote("/a/bb")], to: local("/x"))))
    }

    @Test func puttingBackHoldsBothPlaces() {
        let back = PathClaims(spec: OperationSpec(kind: .restore, sources: [remote("/bin/1")], destination: nil,
                                                  trashed: [TrashedEntry(original: remote("/a/b"), trashed: remote("/bin/1"))]))
        #expect(back.conflicts(with: claims(.newFile, [], to: remote("/a/b"), named: "x")))
        #expect(back.conflicts(with: claims(.trash, [remote("/bin")])))
    }

    @Test func theSamePathElsewhereDoesNotWait() {
        let here = claims(.trash, [local("/a/b")]), there = claims(.trash, [remote("/a/b")])
        let elsewhere = claims(.trash, [.remoteTwin(of: URL(fileURLWithPath: "/a/b"))])
        #expect(!here.conflicts(with: there) && !there.conflicts(with: elsewhere))
        #expect(!claims(.trash, [local("/")]).conflicts(with: there), "the root of this Mac holds no server")
        #expect(claims(.trash, [remote("/")]).conflicts(with: there))
    }

    @Test func renameAndNewFolderClaimTheNewName() {
        let rename = claims(.rename, [remote("/a/old")], named: "new")
        #expect(rename.conflicts(with: claims(.newFolder, [], to: remote("/a"), named: "new")))
        #expect(!rename.conflicts(with: claims(.newFolder, [], to: remote("/a"), named: "other")))
        // Not one name: the whole folder waits
        #expect(claims(.newFolder, [], to: remote("/a"), named: "x/y").conflicts(with: rename))
    }

    @Test func aRemoteDestinationIsLockedWhole() {
        let copy = claims(.copy, [local("/x/f")], to: remote("/a"))
        #expect(copy.conflicts(with: claims(.trash, [remote("/a/z")])))
        #expect(copy.conflicts(with: claims(.trash, [local("/x")])))
        #expect(claims(.duplicate, [remote("/a/f")]).conflicts(with: claims(.trash, [remote("/a/z")])))
    }

    @Test func locationsOfThisMacClaimWhatTheirURLsDid() {
        let urls = ["/tmp/nspace-none/a", "/tmp/nspace-none/b"].map { URL(fileURLWithPath: $0) }, root = URL(fileURLWithPath: "/")
        let parent = URL(fileURLWithPath: "/tmp/nspace-none")
        #expect(PathClaims(spec: OperationSpec(kind: .move, sources: urls, destination: root)) == PathClaims(writes: urls + [root]))
        #expect(PathClaims(spec: OperationSpec(kind: .duplicate, sources: urls)) == PathClaims(reads: urls, writes: [parent]))
        #expect(PathClaims(spec: OperationSpec(kind: .duplicate, sources: [root])) == PathClaims(reads: [root], writes: [root]))
        #expect(PathClaims(spec: OperationSpec(kind: .rename, sources: [urls[0]], newName: "b")) == PathClaims(writes: urls))
    }
}
