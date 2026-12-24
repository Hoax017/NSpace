import Foundation
import NSpaceContracts

// Private concern: carrying out a plan, and an honest account of it

/// What became of the steps of one item
private struct Progress {
    /// What each step made or merged into. nil: nothing there.
    var targets: [FileEntry?]
    /// The original as it was when copied. Only these may be deleted.
    var copied: [FileEntry?]
    var isGone: [Bool]

    init(steps: Int) {
        targets = Array(repeating: nil, count: steps)
        copied = Array(repeating: nil, count: steps)
        isGone = Array(repeating: false, count: steps)
    }
}

private struct StepID: Sendable, Hashable {
    let item: Int
    let step: Int
}

actor TransferRun {
    private let node: RemoteTransferNode
    private let planner: Planner
    private var plan: TransferPlan
    private let context: RemoteTransferContext
    private var receipt: RemoteTransferReceipt
    private var progress: [Progress]
    /// Bytes of the files being sent
    private var inFlight: [StepID: Int64] = [:]
    private var lastReported: Int64 = 0
    private var failuresInARow = 0

    init(node: RemoteTransferNode, planner: Planner, plan: TransferPlan, context: RemoteTransferContext) {
        self.node = node
        self.planner = planner
        self.plan = plan
        self.context = context
        receipt = RemoteTransferReceipt(id: context.operationID)
        progress = plan.items.map { Progress(steps: $0.steps.count) }
    }

    private var target: Place { plan.target }
    private var isMove: Bool { planner.request.mode == .move }

    /// Whether to begin anything more
    private var goesOn: Bool {
        if Task.isCancelled { receipt.wasCancelled = true }
        return !receipt.wasCancelled && receipt.stoppedBy == nil
    }

    func run() async -> RemoteTransferReceipt {
        reportTotals()
        var next = 0
        while next < plan.items.count {
            let group = groupStarting(at: next)
            next = group.upperBound
            await transfer(group)
        }
        for index in plan.items.indices { summarize(index) }
        return receipt
    }

    // MARK: Order of work

    private func isSmallFile(_ item: PlannedItem) -> Bool {
        guard case .transfer = item.way, item.steps.count == 1 else { return false }
        return isSmall(item.steps[0].entry)
    }

    private func isSmall(_ entry: FileEntry) -> Bool {
        entry.kind == .file && (entry.size.map { $0 <= node.limits.chunkSize } ?? false)
    }

    /// Small files chosen side by side go together. Any other item is finished before the next, so that stopping a move
    /// leaves whole items on one side or the other.
    private func groupStarting(at first: Int) -> Range<Int> {
        var end = first + 1
        guard isSmallFile(plan.items[first]) else { return first..<end }
        let connection = plan.items[first].source.remote?.connection
        while end < plan.items.count, end - first < 64, isSmallFile(plan.items[end]),
              plan.items[end].source.remote?.connection == connection { end += 1 }
        return first..<end
    }

    private func transfer(_ group: Range<Int>) async {
        for index in group {
            if case .serverMove = plan.items[index].way { await moveWhole(index) }
        }
        let items = group.filter { if case .transfer = plan.items[$0].way { true } else { false } }
        func steps(_ matches: (FileEntry) -> Bool) -> [StepID] {
            items.flatMap { item in
                plan.items[item].steps.indices.filter {
                    !plan.items[item].steps[$0].isDropped && matches(plan.items[item].steps[$0].entry)
                }.map { StepID(item: item, step: $0) }
            }
        }

        for id in steps({ $0.kind == .folder }) { await makeFolder(id) }
        await together(steps(isSmall)) { await self.sendFile($0) }
        for id in steps({ $0.kind == .file && !self.isSmall($0) }) { await sendFile(id) }
        // Links come last: nothing is ever written through a link that this transfer made
        for id in steps({ if case .symlink = $0.kind { true } else { false } }) { await makeLink(id) }
        if isMove { for index in items { await removeOriginals(index) } }
    }

    /// Runs small jobs side by side, within what both servers find useful
    private func together(_ ids: [StepID], _ job: @escaping @Sendable (StepID) async -> Void) async {
        guard let first = ids.first, let origin = plan.items[first.item].origin else { return }
        let requests = min(origin.capabilities.maxConcurrentRequests, target.capabilities.maxConcurrentRequests)
        // On one server a file that is read and written at once takes two
        let isOneServer = origin.location.isSameFileSystem(as: target.location)
        let width = max(1, min(8, isOneServer ? requests / 2 : requests))
        await withTaskGroup(of: Void.self) { group in
            var rest = ids[...]
            for id in rest.prefix(width) { group.addTask { await job(id) } }
            rest = rest.dropFirst(width)
            while await group.next() != nil {
                if let id = rest.popFirst() { group.addTask { await job(id) } }
            }
        }
    }

    // MARK: Steps

    private func folder(for id: StepID) -> FileLocation? {
        guard let parent = plan.items[id.item].steps[id.step].parent else { return target.location }
        return progress[id.item].targets[parent]?.location
    }

    /// Makes a new item, under the next free name when the planned one was taken since
    private func placing(_ id: StepID, isNew: Bool = true, _ make: (FileLocation, WriteDisposition) async throws(ChangeFailure) -> FileEntry)
        async throws(ChangeFailure) -> FileEntry? {
        let step = plan.items[id.item].steps[id.step]
        guard goesOn, let folder = folder(for: id) else { return nil }
        do { try await node.pause(context.operationID) } catch { throw ChangeFailure(error) }
        guard goesOn else { return nil }
        switch step.placement {
        case .merge(let existing):
            return existing
        case .replace(let existing):
            if existing.version == nil {
                // Without a version the provider cannot tell that this is no longer the file the user saw
                let now: FileEntry
                do { now = try await target.provider.stat(existing.location) } catch { throw ChangeFailure(error) }
                guard now == existing else { throw ChangeFailure(FileSystemError(.changed, at: existing.location)) }
            }
            let made = try await make(existing.location, .replace(expecting: existing.version))
            receipt.replaced.append(made)
            return made
        case .new(let orNumbered):
            var names = NameTable(rules: target.capabilities.names), name = step.name
            for _ in 0..<100 {
                do {
                    let made = try await make(folder.child(name), .createNew)
                    if isNew { receipt.created.append(made) }
                    return made
                } catch {
                    guard orNumbered, error.error?.code == .alreadyExists, !error.isUnconfirmed else { throw error }
                    names.claim(step.plainName)
                    names.claim(name)
                    name = names.claimFree(step.plainName, isFolder: step.entry.kind == .folder)
                }
            }
            throw ChangeFailure(FileSystemError(.alreadyExists, at: folder.child(step.name)))
        }
    }

    private var targetSide: ServerSide { ServerSide(provider: target.provider, chunk: node.limits.chunkSize) }

    private func makeFolder(_ id: StepID) async {
        let entry = plan.items[id.item].steps[id.step].entry
        do {
            let side = targetSide
            guard let made = try await placing(id, { (location, _) throws(ChangeFailure) in
                try await side.createFolder(location)
            }) else { return }
            progress[id.item].targets[id.step] = made
            progress[id.item].copied[id.step] = entry
            failuresInARow = 0
        } catch { note(error, id) }
    }

    private func makeLink(_ id: StepID) async {
        let entry = plan.items[id.item].steps[id.step].entry
        guard case .symlink(let text?) = entry.kind else { return }
        do {
            let side = targetSide
            guard let made = try await placing(id, { (location, _) throws(ChangeFailure) in
                try await side.createLink(location, target: text)
            }) else { return }
            finish(id, made: made, copied: entry, bytes: 0)
        } catch { note(error, id) }
    }

    private func sendFile(_ id: StepID) async {
        guard let origin = plan.items[id.item].origin else { return }
        let entry = plan.items[id.item].steps[id.step].entry
        let isOneServer = origin.location.isSameFileSystem(as: target.location)
        do {
            if isOneServer, isMove, origin.supports(.serverMove), target.supports(.serverMove),
               try await moveFile(id, entry) { return }
            if isOneServer, origin.supports(.serverCopy), target.supports(.serverCopy),
               try await copyFile(id, entry) { return }
            try await streamFile(id, entry, from: origin)
        } catch {
            inFlight[id] = nil
            note(error, id)
        }
    }

    /// false: this server cannot move that file, for example to another share
    private func moveFile(_ id: StepID, _ entry: FileEntry) async throws(ChangeFailure) -> Bool {
        let side = targetSide
        do throws(ChangeFailure) {
            guard let made = try await placing(id, isNew: false, { (location, disposition) throws(ChangeFailure) in
                try await side.move(entry, to: location, disposition: disposition)
            }) else { return true }
            receipt.moved.append(.init(from: entry.location, to: made))
            progress[id.item].isGone[id.step] = true
            finish(id, made: made, copied: entry, bytes: entry.size ?? 0)
            return true
        } catch {
            guard error.error?.code == .unsupported else { throw error }
            return false
        }
    }

    /// false: this server cannot copy that file, for example because of its size
    private func copyFile(_ id: StepID, _ entry: FileEntry) async throws(ChangeFailure) -> Bool {
        let side = targetSide
        var original = entry
        if isMove {
            // Taken before the copy: a change made during it is then noticed by the delete
            do { original = try await target.provider.stat(entry.location) } catch { throw ChangeFailure(error) }
        }
        let copied = original
        do throws(ChangeFailure) {
            guard let made = try await placing(id, { (location, disposition) throws(ChangeFailure) in
                try await side.copy(copied, to: location, disposition: disposition)
            }) else { return true }
            if isMove, let size = copied.size, let there = made.size, size != there {
                throw ChangeFailure(FileSystemError(.changed, at: entry.location))
            }
            finish(id, made: made, copied: copied, bytes: made.size ?? copied.size ?? 0)
            return true
        } catch {
            guard error.error?.code == .unsupported else { throw error }
            return false
        }
    }

    private func streamFile(_ id: StepID, _ entry: FileEntry, from origin: Place) async throws(ChangeFailure) {
        let provider = target.provider, chunk = node.limits.chunkSize, pause = node.pause, operation = context.operationID
        let name = entry.location.displayName
        var read: FileEntry?
        guard let made = try await placing(id, { (location, disposition) throws(ChangeFailure) in
            let stream = FileStream(source: origin.provider, file: entry.location, target: provider, destination: location,
                                    disposition: disposition, chunk: chunk, pause: { try await pause(operation) },
                                    progress: { await self.sent($0, of: id, name: name) })
            let result = try await stream.send()
            read = result.read
            return result.written
        }), let read else { return }
        if !target.supports(.modificationDate), read.modified != nil { receipt.datesNotKept = true }
        finish(id, made: made, copied: read, bytes: made.size ?? read.size ?? 0)
    }

    // MARK: Moves

    private func moveWhole(_ index: Int) async {
        let id = StepID(item: index, step: 0)
        let entry = plan.items[index].steps[0].entry
        let side = targetSide
        do throws(ChangeFailure) {
            guard let made = try await placing(id, isNew: false, { (location, disposition) throws(ChangeFailure) in
                try await side.move(entry, to: location, disposition: disposition)
            }) else { return }
            receipt.moved.append(.init(from: entry.location, to: made))
            progress[index].isGone[0] = true
            finish(id, made: made, copied: entry, bytes: entry.size ?? 0)
        } catch {
            guard error.error?.code == .unsupported else { return note(error, id) }
            // Between two shares of one server. It has to be copied after all.
            do {
                var item = plan.items[index]
                var planner = planner
                try await planner.expand(&item, target: target)
                planner.refuseNames(&item, target: target)
                item.way = .transfer
                plan.items[index] = item
                progress[index] = Progress(steps: item.steps.count)
                reportTotals()
            } catch { note(ChangeFailure(error), id) }
        }
    }

    /// Last part of a move. Nothing goes unless everything in the item was copied.
    private func removeOriginals(_ index: Int) async {
        let item = plan.items[index]
        guard goesOn, !item.isIncomplete, let origin = item.origin,
              progress[index].targets.allSatisfy({ $0 != nil }) else { return }
        let side = ServerSide(provider: origin.provider, chunk: node.limits.chunkSize)
        let originals = item.steps.indices.filter { item.steps[$0].entry.kind != .folder && !progress[index].isGone[$0] }
        await together(originals.map { StepID(item: index, step: $0) }) { await self.removeOriginal($0, side) }
        for step in item.steps.indices.reversed() where item.steps[step].entry.kind == .folder {
            let holdsSomething = item.steps.indices.contains { item.steps[$0].parent == step && !progress[index].isGone[$0] }
            guard goesOn, !holdsSomething else { continue }
            await remove(StepID(item: index, step: step)) { () throws(ChangeFailure) in
                try await side.deleteEmptied(item.steps[step].entry.location)
            }
        }
    }

    private func removeOriginal(_ id: StepID, _ side: ServerSide) async {
        guard goesOn, let copied = progress[id.item].copied[id.step] else { return }
        await remove(id) { () throws(ChangeFailure) in try await side.deleteOriginal(copied) }
        if progress[id.item].isGone[id.step], let made = progress[id.item].targets[id.step] {
            receipt.moved.append(.init(from: copied.location, to: made))
        }
    }

    private func remove(_ id: StepID, _ delete: () async throws(ChangeFailure) -> Void) async {
        do {
            try await delete()
            progress[id.item].isGone[id.step] = true
            failuresInARow = 0
        } catch {
            guard let reason = error.error else { return receipt.wasCancelled = true }
            fail(id, .originalKept(reason))
            stopIfHopeless(reason)
        }
    }

    // MARK: Account

    private func finish(_ id: StepID, made: FileEntry, copied: FileEntry, bytes: Int64) {
        progress[id.item].targets[id.step] = made
        progress[id.item].copied[id.step] = copied
        inFlight[id] = nil
        failuresInARow = 0
        receipt.filesDone += 1
        receipt.bytesDone = adding(receipt.bytesDone, bytes)
        report(copied.location.displayName)
    }

    private func note(_ failure: ChangeFailure, _ id: StepID) {
        if let leftover = failure.leftover { receipt.leftovers.append(leftover) }
        plan.items[id.item].isIncomplete = true
        if failure.isUnconfirmed {
            fail(id, .unconfirmed)
        } else if failure.isIncomplete {
            fail(id, .incompleteCopy)
        } else if let error = failure.error {
            fail(id, .fileSystem(error))
        }
        guard let error = failure.error else { return receipt.wasCancelled = true }
        stopIfHopeless(error)
    }

    private func fail(_ id: StepID, _ reason: RemoteTransferFailure.Reason) {
        plan.items[id.item].failures.append(
            (plan.items[id.item].steps[id.step].entry.location, plan.items[id.item].steps[id.step].parent, reason))
    }

    /// Trying ten thousand files against a server that is gone only makes the user wait
    private func stopIfHopeless(_ error: FileSystemError) {
        switch error.code {
        case .offline, .authenticationRequired, .authenticationFailed, .untrustedServer, .quotaExceeded:
            receipt.stoppedBy = receipt.stoppedBy ?? error
        case .timedOut, .interrupted, .throttled, .serverFailure:
            failuresInARow += 1
            if failuresInARow >= 3 { receipt.stoppedBy = receipt.stoppedBy ?? error }
        default: break
        }
    }

    private func reportTotals() {
        var files = 0, bytes: Int64 = 0
        for item in plan.items {
            if case .none = item.way { continue }
            for step in item.steps where !step.isDropped {
                if case .transfer = item.way, step.entry.kind == .folder { continue }
                files += 1
                bytes = adding(bytes, step.entry.size)
            }
        }
        context.report(.scanTotals(files: files, bytes: bytes))
    }

    private func sent(_ bytes: Int64, of id: StepID, name: String?) {
        inFlight[id] = bytes
        let total = inFlight.values.reduce(receipt.bytesDone, adding)
        if total - lastReported >= 512 * 1024 { report(name) }
    }

    private func report(_ name: String?) {
        lastReported = inFlight.values.reduce(receipt.bytesDone, adding)
        context.report(.progress(filesDone: receipt.filesDone, bytesDone: lastReported, currentPath: name))
    }

    private func summarize(_ index: Int) {
        let item = plan.items[index], done = progress[index]
        for failure in item.failures {
            let folder = failure.parent.map { done.targets[$0]?.location } ?? target.location
            receipt.failures.append(RemoteTransferFailure(item: failure.item, folder: folder, reason: failure.reason))
        }
        var result = RemoteTransferReceipt.Item(source: item.source, target: done.targets.first ?? nil,
                                                outcome: .notTransferred, original: .kept)
        if case .none(let outcome) = item.way {
            result.outcome = outcome
        } else if result.target != nil {
            let isWhole = !item.isIncomplete && item.steps.indices.allSatisfy { done.targets[$0] != nil }
            result.outcome = isWhole ? .complete : .incomplete
        }
        let gone = done.isGone.count { $0 }
        result.original = gone == 0 ? .kept : gone == done.isGone.count ? .removed : .partlyRemoved
        receipt.items.append(result)
    }
}
