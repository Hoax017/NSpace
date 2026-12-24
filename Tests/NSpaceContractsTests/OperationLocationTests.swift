import Foundation
import NSpaceContracts
import Testing

@Suite struct OperationLocationTests {
    private let file = URL(fileURLWithPath: "/tmp/nspace-none/a.txt")
    private let folder = URL(fileURLWithPath: "/tmp/nspace-none/folder")
    private let remote = FileLocation.remote(RemoteLocation(connection: ConnectionID(), components: [.init(name: RemoteName("a.txt")!)]))

    private func local(_ url: URL) -> FileLocation { FileLocation(onThisMac: url) }

    @Test func anOperationOnThisMacKeepsEveryURLAsGiven() throws {
        let spec = OperationSpec(kind: .copy, sources: [file, folder], destination: folder, newName: "n", contents: Data([1]))
        let operation = try #require(spec.onThisMac)
        #expect(operation.sources == [file, folder] && operation.destination == folder)
        #expect(operation.newName == "n" && operation.contents == Data([1]) && operation.kind == .copy)
        #expect(spec.firstRemote == nil)
    }

    @Test func oneRemotePlaceIsEnoughToRefuseTheWholeOperation() {
        let mixed = OperationSpec(kind: .copy, sources: [local(file), remote], destination: local(folder))
        #expect(mixed.onThisMac == nil && mixed.firstRemote == remote)
        let target = OperationSpec(kind: .move, sources: [local(file)], destination: remote)
        #expect(target.onThisMac == nil && target.firstRemote == remote)
    }

    @Test func onlyAPairWhollyOnThisMacIsRestoredHere() {
        #expect(TrashedItem(TrashedEntry(original: local(file), trashed: local(folder))) == TrashedItem(original: file, trashed: folder))
        #expect(TrashedItem(TrashedEntry(original: remote, trashed: local(folder))) == nil)
        #expect(TrashedItem(TrashedEntry(original: local(file), trashed: remote)) == nil)
    }

    @Test func aReceiptGivesNoURLForARemoteItem() {
        let receipt = OperationReceipt(
            id: UUID(), filesDone: 2, bytesDone: 0, duration: 0, created: [remote, local(file)],
            trashed: [TrashedEntry(original: remote, trashed: remote)],
            failures: [OperationFailure(location: remote, errorClass: .external, message: "no")])
        #expect(receipt.created.count == 2 && receipt.createdURLs == [file])
        #expect(receipt.trashedItems.isEmpty)
        #expect(receipt.failures[0].url == nil)
    }

    @Test func aConflictOnThisMacCarriesSizeAndDate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nspace-conflict-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = dir.appendingPathComponent("a")
        try Data("12345".utf8).write(to: item)
        let conflict = FileConflict(source: item, existing: dir, bothDirectories: false)
        #expect(conflict.sourceEntry.size == 5 && conflict.sourceEntry.modified != nil && conflict.sourceEntry.kind == .file)
        #expect(conflict.existingEntry.kind == .folder && conflict.existingEntry.size == nil)
        #expect(conflict.source == local(item) && conflict.existing == local(dir))

        // Size and date are those of now, not those the URL remembers
        _ = try item.resourceValues(forKeys: [.fileSizeKey])
        try Data("123".utf8).write(to: item)
        #expect(FileConflict(source: item, existing: dir, bothDirectories: false).sourceEntry.size == 3)
        let gone = FileConflict(source: dir.appendingPathComponent("gone"), existing: dir, bothDirectories: false)
        #expect(gone.sourceEntry.size == nil && gone.sourceEntry.modified == nil)
    }

    @Test func aRemoteFolderIsNotOfferedForReplace() {
        let away = FileEntry(location: remote, kind: .folder), here = FileEntry(location: local(folder), kind: .folder)
        #expect(!FileConflict(source: here, existing: away, bothDirectories: true).canReplace)
        #expect(FileConflict(source: away, existing: here, bothDirectories: true).canReplace)
        #expect(FileConflict(source: FileEntry(location: local(file), kind: .file), existing: FileEntry(location: remote, kind: .file),
                             bothDirectories: false).canReplace)
    }
}
