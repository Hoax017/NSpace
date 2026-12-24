import AppKit
import NSpaceContracts
import NSpaceKernel
import NSpaceTestSupport
import OperationHistory
import Testing
import TrashLedger
@testable import NSpaceApp

/// Through the nodes the app registers: a remote place is refused with a message, and the file that has the same path
/// on this Mac is never touched.
@MainActor @Suite struct RemoteOperationTests {
    private func kernel() async -> OperationKernel {
        let kernel = OperationKernel()
        await kernel.registerNodes(pauseGate: { _ in }, compression: { .normal })
        return kernel
    }

    private func fixture() throws -> (dir: URL, file: URL, folder: URL) {
        let dir = try FaultFixture.tempDir("nspace-remote-op")
        let file = dir.appendingPathComponent("a.zip"), folder = dir.appendingPathComponent("folder")
        try FaultFixture.write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (dir, file, folder)
    }

    private func finish(_ spec: OperationSpec, in kernel: OperationKernel) async -> RunState? {
        let id = await kernel.submit(spec)
        for await run in await kernel.projections() where run.id == id && run.state.isTerminal { break }
        return await kernel.projection(id)?.state
    }

    @Test(arguments: [.copy, .move, .trash, .duplicate, .newFolder, .newFile, .rename, .delete, .compress, .extract] as [OperationSpec.Kind])
    func everyKindRefusesARemotePlace(_ kind: OperationSpec.Kind) async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let kernel = await kernel()
        let here = FileLocation(onThisMac: f.file)
        for (sources, destination) in [([.remoteTwin(of: f.file)], FileLocation(onThisMac: f.dir)),
                                       ([here, .remoteTwin(of: f.folder)], FileLocation(onThisMac: f.dir)),
                                       ([here], .remoteTwin(of: f.folder))] as [([FileLocation], FileLocation)] {
            let spec = OperationSpec(kind: kind, sources: sources, destination: destination, newName: "new")
            guard case .failed(let message, .external) = await finish(spec, in: kernel) else { Issue.record("\(kind) not refused"); return }
            #expect(message.contains("is not on this Mac"))
        }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: f.dir.path).sorted() == ["a.zip", "folder"])
        #expect(try Data(contentsOf: f.file) == Data("payload".utf8))
    }

    @Test func workOnThisMacStillRuns() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let state = await finish(OperationSpec(kind: .copy, sources: [f.file], destination: f.folder), in: await kernel())
        #expect(state == .completed)
        #expect(FileManager.default.fileExists(atPath: f.folder.appendingPathComponent("a.zip").path))
    }

    @Test func aRefusedOperationIsInTheHistoryWithNothingToUndo() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let coordinator = FileOpsCoordinator(kernel: await kernel(), grid: PaneGridController(initialDirectory: f.dir))
        let store = HistoryStore(directory: f.dir.appendingPathComponent("support"))
        coordinator.history = store
        let spec = OperationSpec(kind: .move, sources: [FileLocation(onThisMac: f.file)], destination: .remoteTwin(of: f.folder))
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            coordinator.submit(spec) { receipt in
                #expect(receipt == nil)
                done.resume()
            }
        }
        let line = try #require(await store.groups().first)
        #expect(line.failure != nil && !line.canUndo)
        #expect(line.entries[0].names == ["a.zip"])
    }

    @Test func undoOfARemoteLineTouchesNothingHere() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let coordinator = FileOpsCoordinator(kernel: await kernel(), grid: PaneGridController(initialDirectory: f.dir))
        let entry = HistoryEntry(kind: "copy", names: ["a.zip"], itemCount: 2,
                                 steps: [.created(path: f.folder.path), .created(at: .remoteTwin(of: f.file))], outcome: .completed)
        let group = HistoryGroup(id: entry.groupID, entries: [entry], isUndone: false)
        #expect(await coordinator.undoHistory(group) == .refused([.notOnThisMac(f.file.path)]))
        #expect(try FileManager.default.subpathsOfDirectory(atPath: f.dir.path).sorted() == ["a.zip", "folder"])
    }

    @Test func theOtherPaneOnAServerReceivesNothing() async throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let kernel = await kernel()
        let grid = PaneGridController(initialDirectory: f.dir)
        grid.apply(layout: .dualH)
        let coordinator = FileOpsCoordinator(kernel: kernel, grid: grid)
        try #require(grid.visiblePanes.count == 2)
        let other = grid.visiblePanes[(grid.activePaneIndex + 1) % 2]
        other.activeTab.browser.navigate(to: .remoteTwin(of: f.folder))
        coordinator.moveToOtherPane([f.file])
        coordinator.copyToOtherPane([f.file])
        // The next operation is the first the kernel hears of
        let id = await kernel.submit(OperationSpec(kind: .newFolder, sources: [], destination: f.folder, newName: "last"))
        for await run in await kernel.projections() {
            #expect(run.id == id)
            if run.state.isTerminal { break }
        }
        #expect(FileManager.default.fileExists(atPath: f.file.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.folder.path) == ["last"])
    }

    // MARK: Conflict panel

    @Test func thePanelShowsWhatTheEntrySaysAndNotTheLocalFile() throws {
        let f = try fixture()
        defer { FaultFixture.remove(f.dir) }
        let twin = FileLocation.remoteTwin(of: f.file)
        #expect(ConflictSheet.details(FileEntry(location: twin, kind: .file)) == "— · —")
        #expect(ConflictSheet.details(FileEntry(location: twin, kind: .file, size: 0)) != "— · —", "zero is a size, unknown is not")
        #expect(ConflictSheet.details(FileEntry(location: twin, kind: .folder, size: 9)).hasSuffix("· —"))
        #expect(!ConflictSheet.details(FileConflict(source: f.file, existing: f.file, bothDirectories: false).sourceEntry).contains("—"))
    }

    @Test func aFolderDecisionStaysOnItsSide() {
        let folder = URL(fileURLWithPath: "/tmp/nspace-none"), connection = ConnectionID()
        let source = FileEntry(location: FileLocation(onThisMac: folder.appendingPathComponent("s1")), kind: .file)
        let second = FileEntry(location: FileLocation(onThisMac: folder.appendingPathComponent("s2")), kind: .file)
        let third = FileEntry(location: FileLocation(onThisMac: folder.appendingPathComponent("s3")), kind: .file)
        let target = folder.appendingPathComponent("t")
        let conflicts = [
            FileConflict(source: source, existing: FileEntry(location: .remoteTwin(of: target, on: connection), kind: .file), bothDirectories: false),
            FileConflict(source: second, existing: FileEntry(location: FileLocation(onThisMac: target), kind: .file), bothDirectories: false),
            FileConflict(source: third, existing: FileEntry(location: .remoteTwin(of: folder.appendingPathComponent("u"), on: connection), kind: .file),
                         bothDirectories: false),
        ]
        var machine = ConflictDecisionMachine(conflicts)
        machine.decideCurrentFolder(.replace)
        #expect(Set(machine.decisions.keys) == [source.location, third.location])
        #expect(machine.currentConflict == conflicts[1])
    }
}
