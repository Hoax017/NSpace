import AppKit
import NSpaceContracts
import OperationHistory

/// What is about to be deleted for good on a server, for the question to the user
struct PermanentDeletion {
    let items: [FileLocation]
    /// Undo deletes what the operation had made
    let isUndo: Bool
}

/// The commands as the views give them, with places that can be on a server (V3c). When all of them are on this Mac, the command
/// goes to its twin that takes URLs, so nothing about local work passes through here.
extension FileOpsCoordinator {
    /// nil when one of them is not on this Mac
    private static func local(_ items: [FileLocation]) -> [URL]? {
        let urls = items.compactMap(\.localURL)
        return urls.count == items.count ? urls : nil
    }

    private var window: NSWindow? { grid?.view.window }

    func isCut(_ item: FileLocation) -> Bool { item.localURL.map { isCut($0) } ?? cutOnServer.contains(item) }

    // MARK: Copy, cut, paste

    func copy(_ items: [FileLocation]) {
        if let urls = Self.local(items) { return copy(urls) }
        guard ItemPasteboard.write(items, to: pasteboard) else { return NSSound.beep() }
        setCut([])
        Toast.show(L10n.f("toast.copied", items.count), in: window)
    }

    func cut(_ items: [FileLocation]) {
        if let urls = Self.local(items) { return cut(urls) }
        guard ItemPasteboard.write(items, to: pasteboard) else { return NSSound.beep() }
        setCut(items)
        Toast.show(L10n.f("toast.cutN", items.count), in: window)
    }

    func paste(into folder: FileLocation, revealIn list: FileRevealTarget? = nil) {
        let items = ItemPasteboard.read(pasteboard)
        if let directory = folder.localURL, Self.local(items) != nil { return paste(into: directory, revealIn: list) }
        guard !items.isEmpty else { return pasteContent(intoServer: folder, revealIn: list) }
        let move = items.allSatisfy { isCut($0) }
        transfer(items, into: folder, move: move) { [weak self] receipt in
            if move, receipt != nil { self?.setCut([]) }
        }
    }

    private func pasteContent(intoServer folder: FileLocation, revealIn list: FileRevealTarget?) {
        guard let payload = Self.contentPayload(from: pasteboard) else {
            NSSound.beep()
            return Toast.show(L10n.t("toast.pasteNothing"), in: window)
        }
        submit(OperationSpec(kind: .newFile, sources: [], destination: folder, newName: payload.name, contents: payload.data)) { [weak self] receipt in
            guard let item = receipt?.created.first else { return }
            list?.prepareReveal(item, rename: false)
            Toast.show(L10n.f("toast.pastedAsFile", item.displayName ?? ""), in: self?.window)
        }
    }

    // MARK: Copy and move

    func copyToOtherPane(_ items: [FileLocation]) { transferToOtherPane(items, move: false) }
    func moveToOtherPane(_ items: [FileLocation]) { transferToOtherPane(items, move: true) }

    private func transferToOtherPane(_ items: [FileLocation], move: Bool) {
        guard !items.isEmpty else { return }
        guard let folder = grid?.nextPane?.activeTab.browser.location else { return NSSound.beep() }
        transfer(items, into: folder, move: move)
    }

    func dropTransfer(_ items: [FileLocation], into folder: FileLocation, forceCopy: Bool) {
        transfer(items, into: folder, move: Self.effectiveMove(items, into: folder, optionCopy: forceCopy))
    }

    /// One connection counts as one volume: a move inside it is a rename there, and anything else sends the content.
    static func effectiveMove(_ items: [FileLocation], into folder: FileLocation, optionCopy: Bool) -> Bool {
        if let urls = local(items), let directory = folder.localURL { return effectiveMove(urls: urls, into: directory, optionCopy: optionCopy) }
        guard let connection = folder.remote?.connection, items.allSatisfy({ $0.remote?.connection == connection }) else { return false }
        switch Preferences.dragBehavior {
        case "copy": return false
        case "move": return true
        default: return !optionCopy
        }
    }

    /// `onComplete` gets the receipt, or nil when nothing was done
    func transfer(_ items: [FileLocation], into folder: FileLocation, move: Bool, newName: String? = nil,
                  onComplete: (@MainActor (OperationReceipt?) -> Void)? = nil) {
        guard !items.isEmpty else { onComplete?(nil); return }
        guard !items.contains(where: { Self.isSelfOrDescendant(folder, of: $0) }) else {
            NSSound.beep(); onComplete?(nil); return
        }
        guard folder.localURL.map(Self.isTrashDestination) != true else {
            Toast.show(L10n.t("toast.notIntoTrash"), in: window)
            onComplete?(nil)
            return
        }
        if move, items.allSatisfy({ $0.parent == folder }) { onComplete?(nil); return }
        submit(OperationSpec(kind: move ? .move : .copy, sources: items, destination: folder, newName: newName)) { [weak self] receipt in
            if let receipt, let text = Self.summary(receipt, done: move ? "toast.movedN" : "toast.copiedN") { Toast.show(text, in: self?.window) }
            onComplete?(receipt)
        }
    }

    /// What a finished operation tells in passing. The task list has the details. nil when nothing happened, as after Skip.
    static func summary(_ receipt: OperationReceipt, done: String) -> String? {
        if let first = receipt.failures.first { return L10n.f("toast.transferPartial", receipt.failures.count, first.message) }
        if receipt.wasCancelled { return L10n.t("toast.transferStopped") }
        guard !receipt.created.isEmpty else { return nil }
        return [L10n.f(done, receipt.created.count), receipt.note].compactMap { $0 }.joined(separator: " · ")
    }

    nonisolated static func isSelfOrDescendant(_ folder: FileLocation, of item: FileLocation) -> Bool {
        if let own = folder.localURL, let source = item.localURL { return isSelfOrDescendant(destination: own, ofSource: source) }
        var place = folder.remote
        // Spelled alike, not `mayOverlap`: "Docs" and "docs" can be two folders, and the pod asks the server about those
        while let current = place {
            if .remote(current) == item { return true }
            place = current.parent
        }
        return false
    }

    // MARK: In place

    func duplicate(_ items: [FileLocation]) {
        if let urls = Self.local(items) { return duplicate(urls) }
        submit(OperationSpec(kind: .duplicate, sources: items)) { [weak self] receipt in
            guard let receipt, !receipt.failures.isEmpty else { return }
            Toast.show(Self.summary(receipt, done: "toast.copiedN") ?? "", in: self?.window)
        }
    }

    func newFolder(in folder: FileLocation, revealIn list: FileRevealTarget?) {
        if let directory = folder.localURL { return newFolder(in: directory, revealIn: list) }
        create(.newFolder, "newItem.folder", in: folder, revealIn: list)
    }

    func newFile(in folder: FileLocation, revealIn list: FileRevealTarget?) {
        if let directory = folder.localURL { return newFile(in: directory, revealIn: list) }
        create(.newFile, "newItem.file", in: folder, revealIn: list)
    }

    private func create(_ kind: OperationSpec.Kind, _ nameKey: String, in folder: FileLocation, revealIn list: FileRevealTarget?) {
        submit(OperationSpec(kind: kind, sources: [], destination: folder, newName: L10n.t(nameKey))) { receipt in
            if let item = receipt?.created.first { list?.prepareReveal(item, rename: true) }
        }
    }

    func rename(_ item: FileLocation, to newName: String, completion: @escaping @MainActor (Bool) -> Void) {
        if let url = item.localURL { return rename(url, to: newName, completion: completion) }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        // The name shown can differ from the real one, and leaving it alone must not rename the item to it
        guard !name.isEmpty, name != item.displayName else { return completion(true) }
        Task { @MainActor in
            let spec = OperationSpec(kind: .rename, sources: [item], newName: name)
            let ticket = historyTicket(for: spec)
            let id = await kernel.submit(spec)
            let done = await waitTerminal(id)
            await recordHistory(ticket, id: id)
            if case .failed(let message, _)? = await kernel.projection(id)?.state { Toast.show(message, in: window) }
            // Also after a failure: the server may have done it, or a part
            reloadLists()
            completion(done)
        }
    }

    // MARK: Trash and delete

    /// To the trash of the server. One that has none deletes for good, so the user is asked first.
    func moveToTrash(_ items: [FileLocation]) {
        if let urls = Self.local(items) { return moveToTrash(urls) }
        guard !items.isEmpty, items.allSatisfy({ $0.remote?.isRoot == false }) else { return NSSound.beep() }
        Task { @MainActor in
            do {
                if try await hasTrash(at: items[0]) { return trashOnServer(items) }
            } catch {
                return Toast.show((error as? FileSystemError).map { RemoteOperationText.message($0) } ?? L10n.t("remote.error.serverFailure"), in: window)
            }
            guard let folder = items[0].parent, await confirmPermanentDeletion(PermanentDeletion(items: items, isUndo: false), window) else { return }
            submit(OperationSpec(kind: .delete, sources: items, destination: folder)) { [weak self] receipt in
                guard let receipt else { return }
                if receipt.failures.isEmpty, !receipt.wasCancelled { return Toast.show(L10n.f("toast.deletedN", items.count), in: self?.window) }
                if let text = Self.summary(receipt, done: "toast.deletedN") { Toast.show(text, in: self?.window) }
            }
        }
    }

    private func hasTrash(at item: FileLocation) async throws -> Bool {
        try await fileSystems.provider(for: item).capabilities(at: item).supports(.trash)
    }

    private func trashOnServer(_ items: [FileLocation]) {
        submit(OperationSpec(kind: .trash, sources: items)) { [weak self] receipt in
            guard let self, let receipt else { return }
            if !receipt.trashed.isEmpty { registerServerUndo(receipt.trashed) }
            if let first = receipt.failures.first {
                Toast.show(L10n.f("toast.trashedPartial", receipt.trashed.count, receipt.failures.count, first.message), in: window)
            } else if !receipt.trashed.isEmpty {
                Toast.show(L10n.f("toast.trashedN", receipt.trashed.count), in: window)
            }
        }
    }

    /// ⌘Z takes them out of the trash of the server again
    private func registerServerUndo(_ entries: [TrashedEntry]) {
        undoManager.registerUndo(withTarget: self) { coordinator in
            MainActor.assumeIsolated { coordinator.restoreOnServer(entries) }
        }
        undoManager.setActionName(L10n.t("undo.trash"))
    }

    private func restoreOnServer(_ entries: [TrashedEntry]) {
        // Registered now, while the undo manager is undoing. It trashes only what came back.
        let landed = LandedItems()
        undoManager.registerUndo(withTarget: self) { coordinator in
            MainActor.assumeIsolated { if !landed.items.isEmpty { coordinator.trashOnServer(landed.items) } }
        }
        undoManager.setActionName(L10n.t("undo.trash"))
        Task { @MainActor in
            let receipt = await runUnrecorded(Self.restoreSpec(entries))
            landed.items = receipt?.created ?? []
            guard let first = receipt?.failures.first else { return }
            Toast.show(L10n.f("toast.transferPartial", receipt?.failures.count ?? 1, first.message), in: window)
        }
    }

    private static func restoreSpec(_ entries: [TrashedEntry]) -> OperationSpec {
        OperationSpec(kind: .restore, sources: entries.map(\.trashed), destination: nil, trashed: entries)
    }

    /// Cancel is the first button, as when emptying the Trash: see `emptyTrash`. Without a window nobody can be asked.
    static func askPermanentDeletion(_ deletion: PermanentDeletion, in window: NSWindow?) async -> Bool {
        // Undo is asked for in the history, which is a sheet itself
        guard let host = window?.attachedSheet ?? window, host.attachedSheet == nil, let first = deletion.items.first else { return false }
        let alert = permanentDeletionAlert(deletion, first: first)
        return await alert.beginSheetModal(for: host) == .alertSecondButtonReturn
    }

    static func permanentDeletionAlert(_ deletion: PermanentDeletion, first: FileLocation) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = deletion.items.count == 1 ? L10n.f("alert.deleteOnServer.titleOne", first.displayName ?? "")
            : L10n.f("alert.deleteOnServer.title", deletion.items.count)
        alert.informativeText = L10n.f(deletion.isUndo ? "alert.deleteOnServer.undo" : "alert.deleteOnServer.body",
                                       ConnectionDirectory.connection(of: first)?.name ?? "—")
        alert.addButton(withTitle: L10n.t("common.cancel"))
        alert.addButton(withTitle: L10n.t("alert.deleteOnServer.confirm"))
        alert.buttons[1].hasDestructiveAction = true
        return alert
    }

    // MARK: Undo from the history

    /// Looks at every item first, and does nothing unless all of them are as the operation left them
    func undoOnServers(_ group: HistoryGroup) async -> HistoryUndoResult {
        let plan: ServerUndoPlan
        do { plan = try await ServerUndoPlanner.plan(group, files: fileSystems) } catch {
            return .unreachable((error as? FileSystemError).map { RemoteErrorText.message(for: $0, quoting: false) } ?? L10n.t("remote.error.serverFailure"))
        }
        guard plan.blockers.isEmpty else { return .refused(plan.blockers) }
        if !plan.deletions.isEmpty {
            guard await confirmPermanentDeletion(PermanentDeletion(items: plan.deletions, isUndo: true), window) else { return .stopped }
        }
        defer { reloadLists() }
        for move in plan.moves {
            guard let folder = move.original.parent, let name = move.original.localURL?.lastPathComponent ?? move.original.remote?.name?.value else { return .stopped }
            let spec = move.isRename ? OperationSpec(kind: .rename, sources: [move.current], newName: name)
                                     : OperationSpec(kind: .move, sources: [move.current], destination: folder, newName: name)
            let receipt = await runUnrecorded(spec)
            guard Self.isWhole(receipt), receipt?.created.isEmpty == false else { return .stopped }
        }
        if !plan.restores.isEmpty {
            guard Self.isWhole(await runUnrecorded(Self.restoreSpec(plan.restores))) else { return .stopped }
        }
        if !plan.discards.isEmpty {
            let receipt = await withCheckedContinuation { done in moveToTrash(plan.discards, recorded: false) { done.resume(returning: $0) } }
            guard Self.isWhole(receipt) else { return .stopped }
        }
        if !plan.trashes.isEmpty {
            guard Self.isWhole(await runUnrecorded(OperationSpec(kind: .trash, sources: plan.trashes))) else { return .stopped }
        }
        if !plan.deletions.isEmpty {
            let spec = OperationSpec(kind: .delete, sources: plan.deletions, destination: nil, onlyInVersion: plan.versions)
            guard Self.isWhole(await runUnrecorded(spec)) else { return .stopped }
        }
        await history?.markUndone(group.id)
        return .undone(leftInPlace: plan.leftInPlace)
    }

    private static func isWhole(_ receipt: OperationReceipt?) -> Bool {
        receipt.map { $0.failures.isEmpty && !$0.wasCancelled } ?? false
    }
}

@MainActor
private final class LandedItems {
    var items: [FileLocation] = []
}
