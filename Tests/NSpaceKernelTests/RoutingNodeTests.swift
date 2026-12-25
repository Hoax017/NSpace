import Foundation
import NSpaceContracts
import NSpaceKernel
import Testing

private actor Spy: OperationNode {
    private(set) var seen: [OperationSpec] = []

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        seen.append(spec)
        return OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: 0, duration: 0)
    }
}

@Suite struct RoutingNodeTests {
    private let file = FileLocation(onThisMac: URL(fileURLWithPath: "/etc/hosts"))
    private let remote = FileLocation.remote(RemoteLocation(connection: ConnectionID(), components: ["etc", "hosts"].map { .init(name: RemoteName($0)!) }))
    private let context = NodeContext(operationID: UUID(), report: { _ in }, resolveConflicts: { _ in [:] })

    @Test func workOnThisMacGoesToTheLocalNode() async throws {
        let local = Spy(), away = Spy()
        let spec = OperationSpec(kind: .copy, sources: [file], destination: file)
        _ = try await RoutingNode(local: local, remote: away).execute(spec, context: context)
        #expect(await local.seen.map(\.sources) == [[file]])
        #expect(await away.seen.isEmpty)
    }

    @Test func oneRemotePlaceKeepsEverythingFromTheLocalNode() async throws {
        let local = Spy(), away = Spy()
        for spec in [OperationSpec(kind: .delete, sources: [file, remote], destination: file),
                     OperationSpec(kind: .move, sources: [file], destination: remote)] {
            let error = await #expect(throws: RoutingError.self) { try await RoutingNode(local: local).execute(spec, context: context) }
            #expect(error?.errorClass == .external)
            #expect(error?.technicalDescription == "“hosts” is not on this Mac, and this cannot be done there.")
            _ = try await RoutingNode(local: local, remote: away).execute(spec, context: context)
        }
        #expect(await local.seen.isEmpty)
        #expect(await away.seen.count == 2)
    }

    /// Stopped part way: the state says so, and what landed is still known
    @Test func aReceiptOfAStoppedNodeIsKept() async throws {
        struct Stopped: OperationNode {
            func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
                OperationReceipt(id: context.operationID, filesDone: 1, bytesDone: 0, duration: 0, created: spec.sources, wasCancelled: true)
            }
        }
        let kernel = OperationKernel()
        await kernel.register(Stopped(), for: [.copy])
        let id = await kernel.submit(OperationSpec(kind: .copy, sources: [remote]))
        for await state in await kernel.projections() where state.id == id && state.state.isTerminal { break }
        #expect(await kernel.projection(id)?.state == .cancelled)
        #expect(await kernel.receipt(id)?.created == [remote])
    }

    @Test func theKernelReportsTheRefusal() async throws {
        let kernel = OperationKernel()
        await kernel.register(RoutingNode(local: Spy()), for: [.trash])
        let id = await kernel.submit(OperationSpec(kind: .trash, sources: [remote]))
        for await state in await kernel.projections() where state.id == id && state.state.isTerminal { break }
        guard case .failed(let message, .external) = await kernel.projection(id)?.state else { Issue.record("not refused"); return }
        #expect(message.contains("hosts"))
        #expect(await kernel.receipt(id) == nil)
    }
}
