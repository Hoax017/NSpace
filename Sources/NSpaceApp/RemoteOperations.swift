import Foundation
import LocalFiles
import NSpaceContracts
import RemoteOps
import RemoteTransfer
import Synchronization

/// The file systems an operation with a server works on. What it writes on this Mac is marked as downloaded.
struct TransferFileSystems: FileSystemResolving {
    let base: any FileSystemResolving
    private let thisMac = LocalFiles(markingDownloadsFrom: "NSpace")

    func provider(for location: FileLocation) async throws -> any FileSystemProvider {
        location.remote == nil ? thisMac : try await base.provider(for: location)
    }
}

/// Why an operation with a server was refused or stopped, in the user's language
struct RemoteOperationError: ClassifiedError, LocalizedError {
    let errorClass: ErrorClass
    let localizedDescription: String
    var errorDescription: String? { localizedDescription }

    init(_ errorClass: ErrorClass, _ text: String) {
        self.errorClass = errorClass
        localizedDescription = text
    }

    init(_ error: FileSystemError) { self.init(error.errorClass, RemoteOperationText.message(error)) }
}

/// Every operation in which at least one place is on a server (V3c). It never sees one that is wholly on this Mac.
struct RemoteOperationNode: OperationNode {
    private let transfer: RemoteTransferNode
    private let changes: RemoteOps

    /// `pause` returns once the operation may go on
    init(files: any FileSystemResolving, limits: RemoteTransferLimits = RemoteTransferLimits(),
         pause: @escaping @Sendable (UUID) async throws -> Void = { _ in }) {
        let files = TransferFileSystems(base: files)
        transfer = RemoteTransferNode(files: files, limits: limits, pause: pause)
        changes = RemoteOps(files: files)
    }

    func execute(_ spec: OperationSpec, context: NodeContext) async throws -> OperationReceipt {
        let started = ContinuousClock.now
        do {
            let result = try await run(spec, context)
            return result.receipt(context.operationID, duration: (ContinuousClock.now - started) / .seconds(1))
        } catch let error as FileSystemError {
            throw RemoteOperationError(error)
        } catch let error as RemoteTransferError {
            throw RemoteOperationError(error.errorClass, RemoteOperationText.message(error))
        }
    }

    private func run(_ spec: OperationSpec, _ context: NodeContext) async throws -> OperationResult {
        switch spec.kind {
        case .copy, .move:
            guard let destination = spec.destination else { throw FileSystemError(.invalidRequest) }
            let name = try spec.newName.map(Self.name)
            return try await send(RemoteTransferRequest(mode: spec.kind == .move ? .move : .copy, sources: spec.sources,
                                                        destination: destination, newName: name), context, asking: true)
        case .duplicate:
            // A copy into the folder it is in gets the next free name
            var whole = OperationResult()
            var parents: [FileLocation] = []
            for source in try Self.allRemote(spec.sources) {
                guard let parent = source.parent else { throw FileSystemError(.invalidRequest, at: source) }
                if !parents.contains(parent) { parents.append(parent) }
            }
            for parent in parents where !whole.wasCancelled {
                let request = RemoteTransferRequest(mode: .copy, sources: spec.sources.filter { $0.parent == parent }, destination: parent)
                do { whole.add(try await send(request, context, asking: true)) } catch {
                    guard !whole.isEmpty else { throw error }
                    // The first folders are done, and that must not be forgotten
                    whole.stop(error, at: parent)
                    break
                }
            }
            return whole
        case .rename:
            guard let source = try Self.allRemote(spec.sources).first, spec.sources.count == 1, let parent = source.parent, let name = spec.newName else {
                throw FileSystemError(.invalidRequest)
            }
            let request = RemoteTransferRequest(mode: .move, sources: [source], destination: parent, newName: try Self.name(name))
            return try await send(request, context, asking: false)
        case .newFolder, .newFile:
            guard let folder = spec.destination, folder.remote != nil, let name = spec.newName else { throw FileSystemError(.invalidRequest) }
            return try await change(spec.kind == .newFolder ? .createFolder(in: folder, name: name)
                                    : .createFile(in: folder, name: name, contents: spec.contents ?? Data()), context)
        case .trash:
            return try await change(.trash(Self.allRemote(spec.sources)), context)
        case .restore:
            _ = try Self.allRemote(spec.trashed.flatMap { [$0.original, $0.trashed] })
            return try await change(.restore(spec.trashed), context)
        case .delete:
            let items = try Self.allRemote(spec.sources)
            if let versions = spec.onlyInVersion { return try await change(.deleteUnchanged(items, versions: versions), context) }
            // The folder the user looked at when saying yes. Nothing outside it goes.
            guard let folder = spec.destination, items.allSatisfy({ $0.parent == folder }) else { throw FileSystemError(.invalidRequest) }
            return try await change(.delete(items), context)
        case .compress, .extract:
            throw FileSystemError(.unsupported)
        }
    }

    /// One item of this Mac among them would be deleted here
    private static func allRemote(_ items: [FileLocation]) throws -> [FileLocation] {
        guard !items.isEmpty, items.allSatisfy({ $0.remote != nil }) else { throw FileSystemError(.invalidRequest) }
        return items
    }

    private static func name(_ text: String) throws -> RemoteName {
        guard let name = RemoteName(text) else { throw FileSystemError(.invalidName) }
        return name
    }

    private func change(_ request: RemoteOpsRequest, _ context: NodeContext) async throws -> OperationResult {
        OperationResult(try await changes.run(request, report: context.report))
    }

    /// `asking`: a taken name goes to the conflict panel. Otherwise it is an error, as for a rename on this Mac.
    private func send(_ request: RemoteTransferRequest, _ context: NodeContext, asking: Bool) async throws -> OperationResult {
        let refusal = Mutex<FileSystemError?>(nil)
        do {
            let receipt = try await transfer.execute(request, context: RemoteTransferContext(
                operationID: context.operationID, report: context.report, decide: { questions in
                    guard asking else {
                        let code: FileSystemError.Code = if case .nameTaken? = questions.first?.reason { .alreadyExists } else { .invalidName }
                        refusal.withLock { $0 = FileSystemError(code, at: questions.first?.source.location) }
                        return nil
                    }
                    return await Self.decide(questions, context)
                }))
            return OperationResult(receipt, isMove: request.mode == .move)
        } catch is CancellationError {
            if let refusal = refusal.withLock({ $0 }) { throw refusal }
            throw CancellationError()
        }
    }

    /// The panel knows taken names only. A refused one is answered with a choice that cannot be, which reports the item.
    private static func decide(_ questions: [RemoteTransferQuestion], _ context: NodeContext) async -> [FileLocation: ConflictDecision]? {
        var answers: [FileLocation: ConflictDecision] = [:]
        var conflicts: [FileConflict] = []
        for question in questions {
            switch question.reason {
            case .nameRefused: answers[question.source.location] = .keepBoth
            case .nameTaken(let existing):
                conflicts.append(FileConflict(source: question.source, existing: existing, bothDirectories: question.canMerge))
            }
        }
        guard !conflicts.isEmpty else { return answers }
        guard let decided = await context.resolveConflicts(conflicts) else { return nil }
        return answers.merging(decided) { _, new in new }
    }
}

/// What both pods report, in the terms of the kernel
private struct OperationResult {
    var filesDone = 0
    var bytesDone: Int64 = 0
    var created: [FileLocation] = []
    var trashed: [TrashedEntry] = []
    var changes: [LandedChange] = []
    var failures: [OperationFailure] = []
    var wasCancelled = false
    var note: String?

    var isEmpty: Bool { changes.isEmpty && failures.isEmpty }

    init() {}

    init(_ receipt: RemoteOpsReceipt) {
        created = (receipt.created + receipt.restored).map(\.location)
        trashed = receipt.trashed
        changes = receipt.created.map(LandedChange.created)
        filesDone = created.count + trashed.count + receipt.deleted.count
        failures = receipt.failures.map {
            OperationFailure(location: $0.item, errorClass: $0.error.errorClass, message: RemoteOperationText.message($0.error, about: $0.item))
        }
        wasCancelled = receipt.wasCancelled
    }

    init(_ receipt: RemoteTransferReceipt, isMove: Bool) {
        filesDone = receipt.filesDone
        bytesDone = receipt.bytesDone
        wasCancelled = receipt.wasCancelled
        if receipt.datesNotKept { note = L10n.t("remote.transfer.datesNotKept") }
        failures = receipt.failures.map {
            OperationFailure(location: $0.item, errorClass: $0.errorClass, message: RemoteOperationText.message($0))
        }

        let new = Set(receipt.created.map(\.location)), replaced = Set(receipt.replaced.map(\.location))
        let movedFrom = Set(receipt.moved.map(\.from))
        if !isMove { changes = receipt.created.map(LandedChange.created) }
        for item in receipt.items {
            guard let target = item.target else {
                // Not tried, because the server was gone by then: that is a failure too
                if item.outcome == .notTransferred, let reason = receipt.stoppedBy, !receipt.failures.contains(where: { $0.item == item.source }) {
                    failures.append(OperationFailure(location: item.source, errorClass: reason.errorClass,
                                                     message: RemoteOperationText.message(FileSystemError(reason.code, at: reason.location), about: item.source)))
                }
                continue
            }
            created.append(target.location)
            let isNew = new.contains(target.location) || movedFrom.contains(item.source) && !replaced.contains(target.location)
            if isMove, isNew, item.outcome == .complete, item.original == .removed {
                changes.append(.moved(from: item.source, to: target))
            } else if isMove || !isNew {
                // A move that stopped half way has parts in both places. No undo can tell which of them is the only copy.
                changes.append(.joined(at: target.location))
            }
        }
        for leftover in receipt.leftovers {
            failures.append(OperationFailure(location: leftover, errorClass: .external,
                                             message: L10n.f("remote.transfer.leftover", RemoteOperationText.name(leftover))))
        }
    }

    mutating func add(_ other: OperationResult) {
        filesDone += other.filesDone
        bytesDone += other.bytesDone
        created += other.created
        trashed += other.trashed
        changes += other.changes
        failures += other.failures
        wasCancelled = wasCancelled || other.wasCancelled
        note = note ?? other.note
    }

    mutating func stop(_ error: any Error, at place: FileLocation) {
        if error is CancellationError { return wasCancelled = true }
        let known = error as? FileSystemError ?? FileSystemError(.serverFailure, at: place)
        failures.append(OperationFailure(location: place, errorClass: known.errorClass, message: RemoteOperationText.message(known, about: place)))
    }

    func receipt(_ id: UUID, duration: TimeInterval) -> OperationReceipt {
        OperationReceipt(id: id, filesDone: filesDone, bytesDone: bytesDone, duration: duration, created: created, trashed: trashed,
                         failures: failures, changes: changes, wasCancelled: wasCancelled, note: note)
    }
}

/// Texts for an operation with a server. The messages in the errors themselves are English, for logs.
enum RemoteOperationText {
    static func name(_ item: FileLocation) -> String { item.displayName ?? L10n.t("remote.transfer.connection") }

    /// `item` is what the user chose, which can be another place than the one that caused the error
    static func message(_ error: FileSystemError, about item: FileLocation? = nil) -> String {
        let text = RemoteErrorText.message(for: error, quoting: false)
        guard let item = item ?? error.location else { return text }
        return L10n.f("remote.transfer.item", name(item), text)
    }

    static func message(_ failure: RemoteTransferFailure) -> String {
        let name = name(failure.item)
        switch failure.reason {
        case .fileSystem(let error): return message(error, about: failure.item)
        case .unconfirmed: return L10n.f("remote.transfer.unconfirmed", name)
        case .incompleteCopy: return L10n.f("remote.transfer.incompleteCopy", name)
        case .originalKept(let error): return L10n.f("remote.transfer.originalKept", name, RemoteErrorText.message(for: error, quoting: false))
        case .linkNotCopied: return L10n.f("remote.transfer.linkNotCopied", name)
        case .noContent: return L10n.f("remote.transfer.noContent", name)
        case .unsafeNames(let count): return L10n.f("remote.transfer.unsafeNames", name, count)
        case .nameRefused: return L10n.f("remote.transfer.nameRefused", name)
        case .nestedTooDeep: return L10n.f("remote.transfer.nestedTooDeep", name)
        case .cannotReplace: return L10n.f("remote.transfer.cannotReplace", name)
        }
    }

    static func message(_ error: RemoteTransferError) -> String {
        switch error.reason {
        case .nothingToDo, .insideThisMac: L10n.t("remote.error.invalidRequest")
        case .destinationIsNoFolder: L10n.t("remote.transfer.destinationIsNoFolder")
        case .wholeConnection: L10n.t("remote.transfer.wholeConnection")
        case .intoItself(let name): L10n.f("remote.transfer.intoItself", name)
        case .tooManyItems: L10n.t("remote.transfer.tooManyItems")
        }
    }
}
