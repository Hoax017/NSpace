import LocalOps
import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing

/// Called directly, without the routing in front: a remote item must be refused, even when a file of this Mac has its path
@Suite struct RemoteRefusalTests {
    @Test(arguments: [.rename, .newFolder, .newFile, .trash] as [OperationSpec.Kind])
    func aRemotePlaceIsNeverTakenForAPath(_ kind: OperationSpec.Kind) async throws {
        let dir = try FaultFixture.tempDir("nspace-remote")
        defer { FaultFixture.remove(dir) }
        let file = dir.appendingPathComponent("a.zip"), folder = dir.appendingPathComponent("folder")
        try FaultFixture.write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let here = FileLocation(onThisMac: file), into = FileLocation(onThisMac: folder), all = FileLocation(onThisMac: dir)
        let context = NodeContext(operationID: UUID(), report: { _ in }, resolveConflicts: { _ in [:] })
        let before = try FileManager.default.subpathsOfDirectory(atPath: dir.path).sorted()

        for (sources, destination) in [([.remoteTwin(of: file)], into), ([here, .remoteTwin(of: folder)], all),
                                       ([here], .remoteTwin(of: folder))] as [([FileLocation], FileLocation)] {
            let spec = OperationSpec(kind: kind, sources: sources, destination: destination, newName: "new")
            let error = await #expect(throws: LocalOpsError.self) { try await LocalOpsNode().execute(spec, context: context) }
            #expect(error?.technicalDescription == "This only works with items on this Mac.")
        }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: dir.path).sorted() == before)
        #expect(try Data(contentsOf: file) == Data("payload".utf8))
    }
}
