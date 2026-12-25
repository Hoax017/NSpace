import Foundation
import NSpaceContracts

// Private concern: everything that is known, asked and refused before anything is sent

/// A provider with its capabilities at one place
struct Place: Sendable {
    let location: FileLocation
    let provider: any FileSystemProvider
    let capabilities: ProviderCapabilities

    func supports(_ feature: ProviderCapabilities.Features) -> Bool { capabilities.supports(feature) }
}

enum Placement: Sendable {
    /// Nothing has the name. `orNumbered`: take the next free name when someone took it since.
    case new(orNumbered: Bool)
    case replace(FileEntry)
    case merge(FileEntry)
}

/// One item to make at the target
struct Step: Sendable {
    let entry: FileEntry
    /// Index of the folder that holds it. nil for the chosen item itself.
    let parent: Int?
    /// Folders between the chosen folder and this item. -1 for the chosen item itself.
    let depth: Int
    var name: RemoteName
    /// The name before a number was added to it
    var plainName: RemoteName
    var placement: Placement
    var refused: NameRules.Problem?
    var isDropped = false

    init(entry: FileEntry, parent: Int?, depth: Int, name: RemoteName, placement: Placement) {
        self.entry = entry
        self.parent = parent
        self.depth = depth
        self.name = name
        self.placement = placement
        plainName = name
    }

    /// Takes `name`, or the first free one with a number
    mutating func claim(_ name: RemoteName, in names: inout NameTable) {
        plainName = name
        self.name = names.claimFree(name, isFolder: entry.kind == .folder)
    }
}

/// One source of the request
struct PlannedItem: Sendable {
    enum Way: Sendable {
        case transfer
        /// The server moves it whole, contents unseen
        case serverMove
        case none(RemoteTransferReceipt.Outcome)
    }

    let source: FileLocation
    var origin: Place?
    var way = Way.none(.notTransferred)
    /// Parents come before what they hold
    var steps: [Step] = []
    /// Names in each target folder, by step
    var tables: [Int: NameTable] = [:]
    var failures: [(item: FileLocation, parent: Int?, reason: RemoteTransferFailure.Reason)] = []
    /// Something will be missing at the target, so a move keeps the original
    var isIncomplete = false

    /// About the chosen item itself
    mutating func fail(_ reason: RemoteTransferFailure.Reason) {
        failures.append((steps.first?.entry.location ?? source, nil, reason))
        isIncomplete = true
    }

    mutating func fail(_ step: Int, _ reason: RemoteTransferFailure.Reason) {
        failures.append((steps[step].entry.location, steps[step].parent, reason))
        isIncomplete = true
    }

    mutating func drop(_ step: Int, _ reason: RemoteTransferFailure.Reason) {
        steps[step].isDropped = true
        fail(step, reason)
    }
}

struct TransferPlan: Sendable {
    let target: Place
    var items: [PlannedItem]
}

/// Problems of one item. Any other error while planning means the server cannot be relied on, and nothing is started.
private func concernsOneItem(_ error: FileSystemError) -> Bool {
    switch error.code {
    case .notFound, .permissionDenied, .ambiguousName, .wrongKind, .invalidName: true
    default: false
    }
}

struct Planner: Sendable {
    let files: any FileSystemResolving
    let limits: RemoteTransferLimits
    let request: RemoteTransferRequest
    let decide: @Sendable ([RemoteTransferQuestion]) async -> [FileLocation: ConflictDecision]?
    private var counted = 0

    init(files: any FileSystemResolving, limits: RemoteTransferLimits, request: RemoteTransferRequest,
         decide: @escaping @Sendable ([RemoteTransferQuestion]) async -> [FileLocation: ConflictDecision]?) {
        self.files = files
        self.limits = limits
        self.request = request
        self.decide = decide
    }

    mutating func plan() async throws -> TransferPlan {
        let sources = try chosenSources()
        let (target, existing) = try await openTarget()
        var plan = TransferPlan(target: target, items: [])
        for source in sources { plan.items.append(try await look(at: source, target: target)) }
        try await placeChosen(&plan, existing: existing)
        for index in plan.items.indices {
            guard case .transfer = plan.items[index].way else { continue }
            try await expand(&plan.items[index], target: target)
        }
        try await askAboutRefusedNames(&plan)
        return plan
    }

    // MARK: Sources and target

    /// Without repeats, and without what a chosen folder already takes along
    private func chosenSources() throws -> [FileLocation] {
        var seen = Set<FileLocation>()
        let unique = request.sources.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else { throw RemoteTransferError(.logic, .nothingToDo, "There is nothing to transfer.") }
        guard request.destination.remote != nil || unique.allSatisfy({ $0.remote != nil }) else {
            throw RemoteTransferError(.logic, .insideThisMac, "A transfer inside this Mac does not belong here.")
        }
        // A large selection comes from one folder, where nothing can hold anything else
        guard Set(unique.map(\.parent)).count > 1 else { return unique }
        return unique.filter { item in
            var above = item.parent
            while let folder = above {
                if seen.contains(folder) { return false }
                above = folder.parent
            }
            return true
        }
    }

    private mutating func openTarget() async throws -> (Place, [FileEntry]) {
        let provider = try await files.provider(for: request.destination)
        let capabilities = try await provider.capabilities(at: request.destination)
        var location = request.destination
        var existing: [FileEntry] = []
        do {
            let folder = try await provider.stat(location)
            switch folder.kind {
            case .folder, .symlink: break   // `list` opens a link to a folder, and refuses any other
            default: throw RemoteTransferError(.external, .destinationIsNoFolder, "The destination is not a folder.")
            }
            location = folder.location
            existing = try await listing(location, of: provider).entries
        } catch let error as FileSystemError where error.code == .notFound && !capabilities.supports(.realFolders) {
            // The folder comes into being with its first item
        }
        return (Place(location: location, provider: provider, capabilities: capabilities), existing)
    }

    private func look(at source: FileLocation, target: Place) async throws -> PlannedItem {
        var item = PlannedItem(source: source)
        do {
            let provider = try await files.provider(for: source)
            let capabilities = try await provider.capabilities(at: source)
            let entry = try await provider.stat(source)
            guard let own = entry.location.itemName else {
                throw RemoteTransferError(.logic, .wholeConnection, "Choose items inside the connection, not the connection itself.")
            }
            if entry.kind == .folder, target.location.mayOverlap(folder: entry.location) {
                throw RemoteTransferError(.external, .intoItself(name: own.display), "Cannot put \(own.display) inside itself.")
            }
            let name = request.sources.count == 1 ? request.newName ?? own : own
            item.origin = Place(location: entry.location, provider: provider, capabilities: capabilities)
            item.steps = [Step(entry: entry, parent: nil, depth: -1, name: target.location.nameForTarget(name),
                               placement: .new(orNumbered: false))]
            item.way = .transfer
        } catch let error as FileSystemError where concernsOneItem(error) {
            item.fail(.fileSystem(error))
        }
        return item
    }

    /// A whole folder, page by page. Unlike `listAll` it counts what the provider had to leave out.
    private mutating func listing(_ folder: FileLocation, of provider: any FileSystemProvider) async throws
        -> (entries: [FileEntry], unsafeNames: Int) {
        var entries: [FileEntry] = [], unsafeNames = 0
        var seen = Set<FileLocation>(), cursors = Set<ListCursor>()
        var cursor: ListCursor?
        repeat {
            try Task.checkCancellation()
            let page = try await provider.list(folder, after: cursor)
            // A page counts too, or empty pages could go on for ever
            counted += page.entries.count + 1
            guard counted <= limits.maxItems else {
                throw RemoteTransferError(.external, .tooManyItems, "There are too many items to transfer at once.")
            }
            entries += page.entries.filter { seen.insert($0.location).inserted }
            unsafeNames += max(0, page.unsafeNames)
            cursor = page.next
            if let cursor, !cursors.insert(cursor).inserted { throw FileSystemError(.serverFailure, at: folder) }
        } while cursor != nil
        return (entries, unsafeNames)
    }

    // MARK: The chosen items

    private func placeChosen(_ plan: inout TransferPlan, existing: [FileEntry]) async throws {
        let target = plan.target, rules = target.capabilities.names
        var names = NameTable(rules: rules, existing: existing)
        var questions: [RemoteTransferQuestion] = []
        var asked: [(item: Int, matches: [FileEntry])] = []

        for index in plan.items.indices {
            guard case .transfer = plan.items[index].way else { continue }
            let step = plan.items[index].steps[0], entry = step.entry
            if let problem = rules.problem(with: step.name) {
                questions.append(RemoteTransferQuestion(source: entry, reason: .nameRefused(problem)))
                asked.append((index, []))
                continue
            }
            let key = NameKey(step.name, rules: rules)
            let matches = existing.filter { $0.location.itemName.map { NameKey($0, rules: rules) } == key }
            if matches.contains(where: { $0.location == entry.location }) {
                if request.mode == .copy {
                    // A copy next to the original is a duplicate
                    plan.items[index].steps[0].claim(step.name, in: &names)
                    plan.items[index].steps[0].placement = .new(orNumbered: true)
                } else if entry.location.itemName == step.name {
                    plan.items[index].way = .none(.skipped)
                } else if !target.supports(.serverMove) {
                    // Only the letter case changes, and a copy would land on the original
                    plan.items[index].way = .none(.notTransferred)
                    plan.items[index].fail(.fileSystem(FileSystemError(.unsupported, at: entry.location)))
                }
            } else if let first = matches.first(where: { $0.location.itemName == step.name }) ?? matches.first {
                questions.append(RemoteTransferQuestion(source: entry, reason: .nameTaken(existing: first)))
                asked.append((index, matches))
            } else {
                // Two chosen items of one name, from different folders
                let isTaken = names.isTaken(step.name)
                plan.items[index].steps[0].claim(step.name, in: &names)
                plan.items[index].steps[0].placement = .new(orNumbered: isTaken)
            }
        }

        if !questions.isEmpty {
            guard let answers = await decide(questions) else { throw CancellationError() }
            var replaced = Set<FileLocation>()
            for (question, (index, matches)) in zip(questions, asked) {
                apply(answers[question.source.location] ?? .skip, to: question, matches: matches, names: &names,
                      replaced: &replaced, item: &plan.items[index], plan: plan)
            }
        }

        for index in plan.items.indices { chooseWay(&plan.items[index], target: target) }
    }

    private func apply(_ decision: ConflictDecision, to question: RemoteTransferQuestion, matches: [FileEntry],
                       names: inout NameTable, replaced: inout Set<FileLocation>, item: inout PlannedItem, plan: TransferPlan) {
        let entry = question.source, target = plan.target
        func refuse(_ reason: RemoteTransferFailure.Reason) {
            item.way = .none(.notTransferred)
            item.fail(reason)
        }
        func number(_ name: RemoteName) {
            item.steps[0].claim(name, in: &names)
            item.steps[0].placement = .new(orNumbered: true)
        }

        switch decision {
        case .skip:
            item.way = .none(.skipped)
        case .rename(let text):
            guard let name = RemoteName(text).map(target.location.nameForTarget), names.rules.problem(with: name) == nil else {
                return refuse(.nameRefused)
            }
            number(name)
        case .keepBoth, .replace, .mergeFolders:
            guard case .nameTaken(let existing) = question.reason else { return refuse(.nameRefused) }
            if case .keepBoth = decision { return number(item.steps[0].name) }
            let isReplace = if case .replace = decision { true } else { false }
            guard isReplace ? question.canReplace : question.canMerge else { return refuse(.cannotReplace) }
            // The user was shown one of them
            guard matches.count == 1 else {
                return refuse(.fileSystem(FileSystemError(.ambiguousName, at: existing.location)))
            }
            if isReplace {
                guard !mayBeSame(entry, existing, target: target), replaced.insert(existing.location).inserted else {
                    return number(item.steps[0].name)
                }
                item.steps[0].placement = .replace(existing)
            } else {
                // The items inside would land on the very folder that is being read
                guard !plan.items.contains(where: { $0.source.mayOverlap(folder: existing.location) }) else {
                    return refuse(.cannotReplace)
                }
                item.steps[0].placement = .merge(existing)
            }
        }
    }

    /// Whether replacing `existing` could overwrite the source itself, reached through a link or through a second
    /// connection to the same account. The move would then delete the only copy, so such a file gets another name.
    private func mayBeSame(_ source: FileEntry, _ existing: FileEntry, target: Place) -> Bool {
        guard request.mode == .move || source.location.isSameFileSystem(as: existing.location)
                || !target.supports(.atomicReplace) else { return false }
        if let size = source.size, let other = existing.size, size != other { return false }
        if source.version != nil, source.version == existing.version { return true }
        // Two protocols on one disk give different versions, but the same date
        guard let date = source.modified, let other = existing.modified else { return true }
        return abs(date.timeIntervalSince(other)) < 2
    }

    private func chooseWay(_ item: inout PlannedItem, target: Place) {
        guard case .transfer = item.way, let origin = item.origin, request.mode == .move,
              origin.location.isSameFileSystem(as: target.location),
              origin.supports(.serverMove), target.supports(.serverMove) else { return }
        if case .merge = item.steps[0].placement { return }
        item.way = .serverMove
    }

    // MARK: Inside folders

    /// Finds everything below the item, and gives each a name and a place
    mutating func expand(_ item: inout PlannedItem, target: Place) async throws {
        guard let origin = item.origin else { return }
        check(&item, step: 0, target: target)
        var index = 0
        while index < item.steps.count {
            defer { index += 1 }
            let step = item.steps[index]
            guard step.entry.kind == .folder, !step.isDropped else { continue }
            guard step.depth + 1 < limits.maxDepth else {
                item.drop(index, .nestedTooDeep)
                continue
            }
            do {
                let (children, unsafeNames) = try await listing(step.entry.location, of: origin.provider)
                var siblings: [FileEntry] = []
                if case .merge(let existing) = step.placement {
                    siblings = try await listing(existing.location, of: target.provider).entries
                }
                if unsafeNames > 0 { item.fail(index, .unsafeNames(unsafeNames)) }
                place(children, in: index, of: &item, siblings: siblings, target: target)
            } catch let error as FileSystemError where concernsOneItem(error) {
                item.drop(index, .fileSystem(error))
            }
        }
    }

    private func place(_ children: [FileEntry], in parent: Int, of item: inout PlannedItem, siblings: [FileEntry], target: Place) {
        let rules = target.capabilities.names
        var names = NameTable(rules: rules, existing: siblings)
        let present = Dictionary(grouping: siblings) { $0.location.itemName.map { NameKey($0, rules: rules) } }
        var used = Set<NameKey>()
        for child in children {
            guard let own = child.location.itemName else { continue }
            var step = Step(entry: child, parent: parent, depth: item.steps[parent].depth + 1,
                            name: target.location.nameForTarget(own), placement: .new(orNumbered: true))
            step.refused = rules.problem(with: step.name)
            if step.refused == nil {
                let key = NameKey(step.name, rules: rules)
                let matches = present[key] ?? []
                if used.insert(key).inserted, matches.count == 1,
                   let placement = merging(child, onto: matches[0], name: step.name, target: target) {
                    step.placement = placement
                } else {
                    step.claim(step.name, in: &names)
                }
            }
            item.steps.append(step)
            check(&item, step: item.steps.count - 1, target: target)
        }
        item.tables[parent] = names
    }

    /// Merge replaces files of the same name, as it does on this Mac. nil: both are kept.
    private func merging(_ child: FileEntry, onto existing: FileEntry, name: RemoteName, target: Place) -> Placement? {
        // "Report" and "report" may be two files here, and nobody was asked about replacing the other one
        guard existing.location.itemName == name || target.capabilities.names.isCaseSensitive == false else { return nil }
        switch (child.kind, existing.kind) {
        case (.folder, .folder): return .merge(existing)
        case (.file, .file): return mayBeSame(child, existing, target: target) ? nil : .replace(existing)
        default: return nil
        }
    }

    /// Drops what cannot be made at the target
    private func check(_ item: inout PlannedItem, step index: Int, target: Place) {
        let step = item.steps[index]
        switch step.entry.kind {
        case .folder: break
        case .file:
            if let limit = target.capabilities.maxFileSize, let size = step.entry.size, size > limit {
                item.drop(index, .fileSystem(FileSystemError(.fileTooLarge, at: step.entry.location)))
            }
        case .symlink(let text):
            guard let text, target.supports(.symlinks), linkStaysInside(text, depth: step.depth) else {
                return item.drop(index, .linkNotCopied)
            }
        case .other: item.drop(index, .noContent)
        }
    }

    private func askAboutRefusedNames(_ plan: inout TransferPlan) async throws {
        let refused = plan.items.indices.flatMap { item in
            plan.items[item].steps.indices.compactMap { step in
                let found = plan.items[item].steps[step]
                return found.isDropped ? nil : found.refused.map { (item: item, step: step, entry: found.entry, problem: $0) }
            }
        }
        guard !refused.isEmpty else { return }
        let questions = refused.map { RemoteTransferQuestion(source: $0.entry, reason: .nameRefused($0.problem)) }
        guard let answers = await decide(questions) else { throw CancellationError() }
        for found in refused {
            settleRefused(&plan.items[found.item], step: found.step, answer: answers[found.entry.location] ?? .skip, target: plan.target)
        }
        for index in plan.items.indices { dropOrphans(&plan.items[index]) }
    }

    private func settleRefused(_ item: inout PlannedItem, step: Int, answer: ConflictDecision, target: Place) {
        switch answer {
        case .skip:
            item.steps[step].isDropped = true
            item.isIncomplete = true
        case .rename(let text):
            guard let name = RemoteName(text).map(target.location.nameForTarget), let parent = item.steps[step].parent,
                  target.capabilities.names.problem(with: name) == nil else { fallthrough }
            item.steps[step].claim(name, in: &item.tables[parent]!)
            item.steps[step].refused = nil
        default:
            item.drop(step, .nameRefused)
        }
    }

    /// For an item found too late to ask: refused names are reported instead
    func refuseNames(_ item: inout PlannedItem, target: Place) {
        for step in item.steps.indices where item.steps[step].refused != nil && !item.steps[step].isDropped {
            item.drop(step, .nameRefused)
        }
        dropOrphans(&item)
    }

    private func dropOrphans(_ item: inout PlannedItem) {
        for index in item.steps.indices {
            if let parent = item.steps[index].parent, item.steps[parent].isDropped { item.steps[index].isDropped = true }
        }
    }
}
