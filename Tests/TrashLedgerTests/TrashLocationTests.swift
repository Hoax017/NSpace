import Foundation
import NSpaceContracts
import NSpaceTestSupport
import Testing
import TrashLedger

/// Records of another provider's trash, next to those of this Mac
@Suite struct TrashLocationTests {
    private func fixture() throws -> (dir: URL, file: URL, entry: TrashedEntry) {
        let dir = try FaultFixture.tempDir("nspace-trash-location")
        let file = dir.appendingPathComponent("a.txt")
        try FaultFixture.write(to: file)
        let connection = ConnectionID()
        return (dir, file, TrashedEntry(original: .remoteTwin(of: dir.appendingPathComponent("o.txt"), on: connection),
                                        trashed: .remoteTwin(of: file, on: connection)))
    }

    @Test func aRemoteRecordIsNeverGivenForALocalPath() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let ledger = TrashLedger(directory: f.dir)
        await ledger.record([f.entry])
        // The file of the same path here has no record, so Put Back stays off for it
        #expect(await ledger.origin(of: f.file) == nil)
        #expect(await ledger.origins(of: [f.file]).isEmpty)
        #expect(await ledger.origin(of: f.entry.trashed) == f.entry.original)
        await ledger.forget([f.file])
        #expect(await ledger.count() == 1)
    }

    @Test func aRemoteRecordSurvivesARestartAndIsForgotten() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        await TrashLedger(directory: f.dir).record([f.entry])
        // No local file has that path any more: that says nothing about the server
        try FileManager.default.removeItem(at: f.file)
        let ledger = TrashLedger(directory: f.dir)
        #expect(await ledger.origin(of: f.entry.trashed) == f.entry.original)
        await ledger.forget([f.entry.trashed])
        #expect(await TrashLedger(directory: f.dir).count() == 0)
    }

    @Test func aPairThatMixesPlacesIsNotRestoredHere() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let ledger = TrashLedger(directory: f.dir)
        await ledger.record([TrashedEntry(original: f.entry.original, trashed: FileLocation(onThisMac: f.file))])
        #expect(await ledger.origin(of: f.file) == nil)
        #expect(await ledger.count() == 1)
    }

    @Test func aReceiptOfThisMacIsRecordedAsBefore() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let original = f.dir.appendingPathComponent("o.txt")
        await TrashLedger(directory: f.dir).record([TrashedEntry(original: FileLocation(onThisMac: original), trashed: FileLocation(onThisMac: f.file))])
        #expect(await TrashLedger(directory: f.dir).origin(of: f.file)?.path == original.path)
        let text = try String(contentsOf: f.dir.appendingPathComponent("trash-ledger.json"), encoding: .utf8)
        #expect(!text.contains("remote"))
    }

    @Test func anOlderFileLoads() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let json = #"[{"trashedPath":"\#(f.file.path)","originalPath":"/tmp/nspace-none/o.txt","recordedAt":700000000}]"#
        try FaultFixture.write(Data(json.utf8), to: f.dir.appendingPathComponent("trash-ledger.json"))
        let ledger = TrashLedger(directory: f.dir)
        #expect(await ledger.origin(of: f.file)?.path == "/tmp/nspace-none/o.txt")
        #expect(await ledger.takeProblem() == nil)
    }

    @Test func anOlderVersionReadsARemoteRecordAsNoPath() async throws {
        struct OldEntry: Codable { let trashedPath, originalPath: String; let recordedAt: Date; let volumeUUID: String? }
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let file = f.dir.appendingPathComponent("trash-ledger.json")
        await TrashLedger(directory: f.dir).record([f.entry])
        let old = try JSONDecoder().decode([OldEntry].self, from: Data(contentsOf: file))
        #expect(old.map(\.trashedPath) == [""] && old.map(\.originalPath) == [""])
        // Saved again by that version, it says nothing any more, and "" must not become the working folder
        try JSONEncoder().encode(old).write(to: file)
        let ledger = TrashLedger(directory: f.dir)
        #expect(await ledger.count() == 0)
        #expect(await ledger.takeProblem() == nil)
    }

    @Test func aFailedRemoteItemDoesNotKeepALocalRecord() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let ledger = TrashLedger(directory: f.dir)
        await ledger.record([(original: f.dir.appendingPathComponent("o.txt"), trashed: f.file)])
        await ledger.forgetErased([f.file], receipt: OperationReceipt(
            id: UUID(), filesDone: 1, bytesDone: 0, duration: 0,
            failures: [OperationFailure(location: f.entry.trashed, errorClass: .external, message: "no")]))
        #expect(await ledger.count() == 0)
    }

    @Test func aRestoreThatLandedElsewhereIsNotTakenAsDone() throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let item = TrashedItem(original: f.file, trashed: f.dir.appendingPathComponent("gone"))
        let receipt = OperationReceipt(id: UUID(), filesDone: 1, bytesDone: 0, duration: 0,
                                       created: [f.entry.trashed, FileLocation(onThisMac: f.file)])
        #expect(TrashRestorePolicy.step(after: receipt, of: item, landedWasOccupied: false) == .notRestored)
    }
}
