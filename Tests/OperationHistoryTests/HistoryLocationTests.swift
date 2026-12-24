import Foundation
import NSpaceContracts
import NSpaceTestSupport
import OperationHistory
import Testing

/// The steps as versions before V2d read and wrote them
private enum OldStep: Codable, Equatable {
    case created(path: String)
    case moved(from: String, to: String)
    case renamed(from: String, to: String)
    case trashed(original: String, trashed: String)
    case joined(path: String)
}

@Suite struct HistoryLocationTests {
    private let connection = ConnectionID()

    private func remote(_ path: String) -> FileLocation { .remoteTwin(of: URL(fileURLWithPath: path), on: connection) }
    private func local(_ path: String) -> FileLocation { FileLocation(onThisMac: URL(fileURLWithPath: path)) }

    private var remoteSteps: [HistoryStep] {
        [.created(at: remote("/etc/hosts"), version: ContentVersion(token: "1", strength: .strong)),
         .moved(from: local("/etc/hosts"), to: remote("/etc/hosts")), .moved(from: remote("/etc/hosts"), to: local("/etc/hosts")),
         .renamed(from: remote("/etc/a"), to: remote("/etc/hosts"), version: ContentVersion(token: "2", strength: .weak)),
         .trashed(TrashedEntry(original: remote("/etc/hosts"), trashed: remote("/trash/hosts"))), .joined(at: remote("/etc/hosts"))]
    }

    private func group(_ steps: [HistoryStep]) -> HistoryGroup {
        let entry = HistoryEntry(kind: "copy", names: ["a"], itemCount: 1, steps: steps, outcome: .completed)
        return HistoryGroup(id: entry.groupID, entries: [entry], isUndone: false)
    }

    private func recode<A: Encodable, B: Decodable>(_ value: A, as type: B.Type) throws -> B {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(value))
    }

    // MARK: Files

    @Test func aFileFromAnOlderVersionLoads() async throws {
        let dir = try FaultFixture.tempDir("nspace-history")
        defer { FaultFixture.remove(dir) }
        let id = "6F9619FF-8B86-4D01-B42D-00CF4FC964FF"
        let json = """
        {"entries":[{"id":"\(id)","groupID":"\(id)","date":700000000,"kind":"move","names":["a"],"itemCount":5,
        "outcome":{"completed":{}},"steps":[{"created":{"path":"/x/a"}},{"moved":{"from":"/x/b","to":"/y/b"}},
        {"renamed":{"from":"/x/c","to":"/x/d"}},{"trashed":{"original":"/x/e","trashed":"/t/e"}},{"joined":{"path":"/x/f"}}]}],
        "undoneGroups":["\(id)"]}
        """
        try FaultFixture.write(Data(json.utf8), to: dir.appendingPathComponent("operation-history.json"))
        let store = HistoryStore(directory: dir)
        let group = try #require(await store.groups().first)
        #expect(await store.takeProblem() == nil)
        #expect(group.isUndone)
        #expect(group.steps == [.created(path: "/x/a"), .moved(from: "/x/b", to: "/y/b"), .renamed(from: "/x/c", to: "/x/d"),
                                .trashed(original: "/x/e", trashed: "/t/e"), .joined(path: "/x/f")])
    }

    @Test func stepsOnThisMacAreWrittenAsTheyWere() throws {
        let steps: [HistoryStep] = [.created(path: "/x/a"), .moved(from: "/x/b", to: "/y/b"), .renamed(from: "/x/c", to: "/x/d"),
                                    .trashed(original: "/x/e", trashed: "/t/e"), .joined(path: "/x/f")]
        let old: [OldStep] = [.created(path: "/x/a"), .moved(from: "/x/b", to: "/y/b"), .renamed(from: "/x/c", to: "/x/d"),
                              .trashed(original: "/x/e", trashed: "/t/e"), .joined(path: "/x/f")]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(steps) == encoder.encode(old))
        #expect(try recode(steps, as: [HistoryStep].self) == steps)
    }

    @Test func remoteStepsSurviveAndNeverWriteAPath() throws {
        #expect(try recode(remoteSteps, as: [HistoryStep].self) == remoteSteps)
        // An older version finds "" everywhere, even for the side that is on this Mac
        #expect(try recode(remoteSteps, as: [OldStep].self)
            == [.created(path: ""), .moved(from: "", to: ""), .moved(from: "", to: ""), .renamed(from: "", to: ""),
                .trashed(original: "", trashed: ""), .joined(path: "")])
    }

    @Test func whatAnOlderVersionLeavesOfARemoteStepIsLeftAlone() throws {
        let rewritten = try recode(recode(remoteSteps, as: [OldStep].self), as: [HistoryStep].self)
        let plan = HistoryUndoPlanner.plan(group(rewritten))
        #expect(plan.actions.isEmpty && plan.blockers.isEmpty && plan.leftInPlace == remoteSteps.count)
        #expect(!group(rewritten).canUndo)
    }

    // MARK: Building

    @Test func aRemoteTargetIsNotClaimedAsNew() throws {
        let dir = try FaultFixture.tempDir("nspace-history")
        defer { FaultFixture.remove(dir) }
        let file = dir.appendingPathComponent("a.txt")
        try FaultFixture.write(to: file)
        let twin = FileLocation.remoteTwin(of: file, on: connection)
        let landed = OperationReceipt(id: UUID(), filesDone: 1, bytesDone: 0, duration: 0, created: [twin])
        for kind in [OperationSpec.Kind.copy, .move] {
            let spec = OperationSpec(kind: kind, sources: [local("/tmp/nspace-none/a.txt")], destination: .remoteTwin(of: dir, on: connection))
            // The local file of the same path is not the target
            #expect(HistoryBuilder.occupiedTargets(of: spec).isEmpty)
            #expect(HistoryBuilder.steps(of: spec, receipt: landed, occupiedBefore: [], startedAt: Date()) == [.joined(at: twin)])
        }
        let extract = OperationSpec(kind: .extract, sources: [local("/tmp/nspace-none/a.zip")])
        #expect(HistoryBuilder.steps(of: extract, receipt: landed, occupiedBefore: [], startedAt: .distantPast) == [.joined(at: twin)])
    }

    @Test func remoteRenameAndTrashKeepTheirPlaces() {
        let a = remote("/x/a"), b = remote("/x/b")
        let renamed = OperationReceipt(id: UUID(), filesDone: 1, bytesDone: 0, duration: 0, created: [b])
        #expect(HistoryBuilder.steps(of: OperationSpec(kind: .rename, sources: [a], newName: "b"), receipt: renamed, occupiedBefore: [],
                                     startedAt: Date()) == [.renamed(from: a, to: b)])
        let entry = TrashedEntry(original: a, trashed: b)
        let trashed = OperationReceipt(id: UUID(), filesDone: 1, bytesDone: 0, duration: 0, created: [], trashed: [entry])
        #expect(HistoryBuilder.steps(of: OperationSpec(kind: .trash, sources: [a]), receipt: trashed, occupiedBefore: [],
                                     startedAt: Date()) == [.trashed(entry)])
    }

    @Test func aRenameOfTheLetterCaseAloneIsStillRecorded() {
        let spec = OperationSpec(kind: .rename, sources: [URL(fileURLWithPath: "/tmp/nspace-none/name")], newName: "Name")
        let receipt = OperationReceipt(id: UUID(), filesDone: 1, bytesDone: 0, duration: 0,
                                       createdURLs: [URL(fileURLWithPath: "/tmp/nspace-none/Name")])
        #expect(HistoryBuilder.steps(of: spec, receipt: receipt, occupiedBefore: [], startedAt: Date()).count == 1)
    }

    // MARK: Undo

    @Test func undoOfARemoteStepIsRefusedEvenWhenThePathExistsHere() throws {
        let dir = try FaultFixture.tempDir("nspace-history")
        defer { FaultFixture.remove(dir) }
        let here = dir.appendingPathComponent("here"), free = dir.appendingPathComponent("free")
        try FaultFixture.write(to: here)
        let twin = FileLocation.remoteTwin(of: here, on: connection), away = FileLocation.remoteTwin(of: free, on: connection)
        let steps: [HistoryStep] = [.created(at: twin), .moved(from: away, to: twin), .moved(from: local(free.path), to: twin),
                                    .moved(from: away, to: local(here.path)), .renamed(from: away, to: twin),
                                    .trashed(TrashedEntry(original: away, trashed: twin)),
                                    .trashed(TrashedEntry(original: away, trashed: local(here.path)))]
        for step in steps {
            let plan = HistoryUndoPlanner.plan(group([step]))
            #expect(plan.actions.isEmpty)
            guard case .notOnThisMac = try #require(plan.blockers.first) else { Issue.record("\(step)"); continue }
        }
        #expect(HistoryUndoPlanner.plan(group([.joined(at: twin)])).leftInPlace == 1)
    }

    @Test func oneRemoteStepRefusesTheWholeLine() throws {
        let dir = try FaultFixture.tempDir("nspace-history")
        defer { FaultFixture.remove(dir) }
        let file = dir.appendingPathComponent("a")
        try FaultFixture.write(to: file)
        let plan = HistoryUndoPlanner.plan(group([.created(path: file.path), .created(at: remote("/x"))]))
        #expect(plan.blockers == [.notOnThisMac("/x")])
    }
}
