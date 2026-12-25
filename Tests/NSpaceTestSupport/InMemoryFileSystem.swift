import Foundation
import NSpaceContracts

/// A file system in memory that follows the provider contract, for testing whatever sits on top of a provider.
/// It behaves like the kind of server its `Profile` describes, and can fail, stall or lose an answer on demand.
public actor InMemoryFileSystem: FileSystemProvider {
    /// Capabilities and quirks of one kind of server
    public struct Profile: Sendable {
        public var capabilities: ProviderCapabilities
        /// Items are addressed by id, and names can repeat
        public var usesItemIDs: Bool
        public var versionStrength: ContentVersion.Strength
        public var pageSize: Int
        public var capacity: Int64?

        public init(capabilities: ProviderCapabilities, usesItemIDs: Bool = false,
                    versionStrength: ContentVersion.Strength = .strong, pageSize: Int = 1000, capacity: Int64? = nil) {
            self.capabilities = capabilities
            self.usesItemIDs = usesItemIDs
            self.versionStrength = versionStrength
            self.pageSize = max(1, pageSize)
            self.capacity = capacity
        }

        /// Has every feature
        public static let full = Profile(capabilities: ProviderCapabilities(
            features: [.serverMove, .serverCopy, .atomicReplace, .conditionalWrite, .rangedRead, .trash,
                       .recursiveDelete, .realFolders, .symlinks, .modificationDate, .settableDates],
            changes: .push, names: NameRules(isCaseSensitive: true, maxNameBytes: 255), maxConcurrentRequests: 8))

        public static let sftp = Profile(capabilities: ProviderCapabilities(
            features: [.serverMove, .atomicReplace, .rangedRead, .realFolders, .symlinks, .modificationDate, .settableDates],
            changes: .poll(minimumInterval: .seconds(10)), names: NameRules(maxNameBytes: 255), maxConcurrentRequests: 4),
            versionStrength: .weak)

        /// The least capable: no conditions, and replacing takes two steps
        public static let ftp = Profile(capabilities: ProviderCapabilities(
            features: [.serverMove, .rangedRead, .realFolders], changes: .manual, maxConcurrentRequests: 2),
            versionStrength: .weak)

        public static let webDAV = Profile(capabilities: ProviderCapabilities(
            features: [.serverMove, .serverCopy, .atomicReplace, .conditionalWrite, .rangedRead, .recursiveDelete, .realFolders],
            changes: .poll(minimumInterval: .seconds(30)), maxConcurrentRequests: 4))

        public static let smb = Profile(capabilities: ProviderCapabilities(
            features: [.serverMove, .serverCopy, .atomicReplace, .conditionalWrite, .rangedRead, .realFolders, .modificationDate, .settableDates],
            changes: .push,
            names: NameRules(isCaseSensitive: false, forbiddenCharacters: ["\\", ":", "*", "?", "\"", "<", ">", "|"],
                             reservedNames: ["con", "prn", "aux", "nul"], allowsTrailingDotOrSpace: false, maxNameBytes: 255),
            maxConcurrentRequests: 8), versionStrength: .weak)

        /// No folders of its own, and no rename
        public static let s3 = Profile(capabilities: ProviderCapabilities(
            features: [.serverCopy, .atomicReplace, .conditionalWrite, .rangedRead, .recursiveDelete],
            changes: .poll(minimumInterval: .seconds(60)), names: NameRules(isCaseSensitive: true, maxNameBytes: 1024),
            maxConcurrentRequests: 8))

        /// Ids instead of paths, and several items of one name in a folder
        public static let googleDrive = Profile(capabilities: ProviderCapabilities(
            features: [.serverMove, .serverCopy, .atomicReplace, .rangedRead, .trash, .recursiveDelete, .realFolders, .modificationDate, .settableDates],
            changes: .poll(minimumInterval: .seconds(30)), names: NameRules(isCaseSensitive: true, allowsDuplicates: true),
            maxConcurrentRequests: 4), usesItemIDs: true)
    }

    public enum Operation: Hashable, Sendable, CaseIterable {
        case capabilities, list, stat, openRead, read, openWrite, write, commit, abort
        case createFolder, createSymlink, move, copy, delete, trash, restore, watch, space, setDate
        /// The second step of a commit that replaces a file without `.atomicReplace`: the old file is gone by then
        case finishReplace
    }

    public struct Fault: Sendable {
        public enum Moment: Sendable {
            /// Nothing happens on the server
            case before
            /// The change is made, then the answer is lost. Reported with `effect == .unknown`.
            case after
        }

        public var operation: Operation
        public var code: FileSystemError.Code
        public var moment: Moment
        /// Calls to let through first
        public var skipping: Int
        public var times: Int
        public var retryAfter: Duration?

        /// `.after` applies to calls that change something; anywhere else it acts as `.before`
        public init(_ operation: Operation, _ code: FileSystemError.Code, moment: Moment = .before,
                    skipping: Int = 0, times: Int = 1, retryAfter: Duration? = nil) {
            self.operation = operation
            self.code = code
            self.moment = moment
            self.skipping = skipping
            self.times = times
            self.retryAfter = retryAfter
        }
    }

    struct Node {
        enum Content {
            case folder(isMarker: Bool)
            case file(Data)
            case symlink(String)
            case other
        }

        var name: RemoteName
        var parent: Int
        var content: Content
        var modified: Date
        var created: Date
        var revision: Int

        var isFolder: Bool { if case .folder = content { true } else { false } }
        var data: Data? { if case .file(let data) = content { data } else { nil } }
    }

    public nonisolated let connection: ConnectionID
    public nonisolated let profile: Profile
    public nonisolated var root: FileLocation { .remote(RemoteLocation(connection: connection)) }

    private static let rootNode = 0
    /// Where trashed items hang, out of reach of `list`
    private static let trashNode = -1

    private var nodes: [Int: Node] = [:]
    private var nextNode = 1
    private var clock = 0
    private var faults: [Fault] = []
    private var latency: [Operation: Duration] = [:]
    private var isOnline = true
    private var home: RemoteLocation?
    private var heldOperations: Set<Operation> = []
    private var blocked: [UUID: (operation: Operation, wake: CheckedContinuation<Void, Never>)] = [:]
    private var arrivals: [(operation: Operation, wake: CheckedContinuation<Void, Never>)] = []
    private var watchers: [UUID: (folder: Int, stream: AsyncThrowingStream<FolderChange, any Error>.Continuation)] = [:]
    private var openUploads: Set<UUID> = []
    /// Uploads whose content is the only copy left, under a temporary name
    private var stranded: [UUID: FileLocation] = [:]
    private var unsafeNames: [Int: Int] = [:]

    /// Every call that reached the server, in order
    public private(set) var log: [Operation] = []

    public init(_ profile: Profile = .full, connection: ConnectionID = ConnectionID()) {
        self.profile = profile
        self.connection = connection
        let start = Date(timeIntervalSinceReferenceDate: 0)
        for node in [Self.rootNode, Self.trashNode] {
            nodes[node] = Node(name: RemoteName(sanitizing: "root"), parent: node, content: .folder(isMarker: true),
                               modified: start, created: start, revision: 0)
        }
    }

    // MARK: Test controls

    public func inject(_ fault: Fault) { faults.append(fault) }

    /// Every call to the operation takes this long, or ends early when cancelled
    public func setLatency(_ duration: Duration, for operations: [Operation] = Operation.allCases) {
        for operation in operations { latency[operation] = duration }
    }

    /// Calls to the operation stop until `release`, so a test can act in the middle of one without sleeping
    public func hold(_ operation: Operation) { heldOperations.insert(operation) }

    public func release(_ operation: Operation) {
        heldOperations.remove(operation)
        for (key, call) in blocked where call.operation == operation {
            blocked[key] = nil
            call.wake.resume()
        }
    }

    /// Returns once a call to the operation is stopped by `hold`
    public func waitUntilHeld(_ operation: Operation) async {
        guard !blocked.values.contains(where: { $0.operation == operation }) else { return }
        await withCheckedContinuation { arrivals.append((operation, $0)) }
    }

    /// Ends every `waitUntilHeld` for an operation that did not come
    public func satisfyWaiters(for operation: Operation) {
        for arrival in arrivals where arrival.operation == operation { arrival.wake.resume() }
        arrivals.removeAll { $0.operation == operation }
    }

    /// Offline, every call fails with `.offline`. Coming back tells the watchers they may have missed something.
    public func setOnline(_ online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        if online { for watcher in watchers.values { watcher.stream.yield(.mayHaveMissed) } }
    }

    /// Where the server puts a user who signs in, as SFTP does. Without it the root stands in, as on WebDAV.
    public func setHome(_ path: String) { home = location(path).remote }

    /// Uploads neither committed nor aborted: what a real server would keep as leftovers
    public var unfinishedUploads: Int { openUploads.count }

    /// Location of a path under the root, without ids. Traps on an unsafe name, which only a wrong test can pass.
    public nonisolated func location(_ path: String) -> FileLocation {
        .remote(path.split(separator: "/").reduce(RemoteLocation(connection: connection)) {
            $0.appending(RemoteName(String($1))!)
        })
    }

    /// Changes made by someone else: no fault, no latency, not in the log. Missing parents are made.
    @discardableResult
    public func seed(_ path: String, _ text: String = "content") throws -> FileLocation {
        try seed(path, .file(Data(text.utf8)))
    }

    @discardableResult
    public func seedFolder(_ path: String) throws -> FileLocation { try seed(path, .folder(isMarker: true)) }

    @discardableResult
    public func seedLink(_ path: String, target: String) throws -> FileLocation { try seed(path, .symlink(target)) }

    /// An item without bytes, like a Google document
    @discardableResult
    public func seedOther(_ path: String) throws -> FileLocation { try seed(path, .other) }

    /// Another item, even when the name is taken. Only for a profile that allows it.
    @discardableResult
    public func seedDuplicate(_ path: String, _ text: String) throws -> FileLocation {
        guard profile.capabilities.names.allowsDuplicates else { throw FileSystemError(.invalidRequest) }
        let (parent, name) = try place(location(path), makingParents: true)
        return location(of: add(name, to: parent, .file(Data(text.utf8))))
    }

    /// A server that sends a name such as "../evil". With ids the item is listed under a safe name, otherwise it is left out.
    public func seedRawName(_ name: String, in folder: String = "/") throws {
        let parent = try find(location(folder))
        if let safe = RemoteName(name) {
            _ = add(safe, to: parent, .file(Data()))
        } else if profile.usesItemIDs {
            _ = add(RemoteName(sanitizing: name), to: parent, .file(Data()))
        } else {
            unsafeNames[parent, default: 0] += 1
        }
    }

    /// Removes an item with everything in it, as another client would
    public func removeExternally(_ path: String) throws { remove(try find(location(path))) }

    /// Content of a file, or nil when there is no such file
    public func contents(_ path: String) -> Data? { (try? find(location(path))).flatMap { nodes[$0]?.data } }

    public func text(_ path: String) -> String? { contents(path).map { String(decoding: $0, as: UTF8.self) } }

    /// Paths of everything except the trash, sorted. Folders end with "/".
    public func tree() -> [String] {
        nodes.filter { $0.key > 0 && !isTrashed($0.key) }.map { id, node in
            chain(of: id).map { nodes[$0]!.name.value }.joined(separator: "/") + (node.isFolder ? "/" : "")
        }.sorted()
    }

    @discardableResult
    private func seed(_ path: String, _ content: Node.Content) throws -> FileLocation {
        let (parent, name) = try place(location(path), makingParents: true)
        if let existing = children(of: parent, named: name).first {
            if case .folder = content, nodes[existing]!.isFolder { return location(of: existing) }
            touch(existing) { $0.content = content }
            return location(of: existing)
        }
        return location(of: add(name, to: parent, content))
    }

    // MARK: Faults and latency

    /// Runs one request: waits, fails where told to, and makes sure a cancelled call does not go on.
    private func perform<T: Sendable>(_ operation: Operation, at location: FileLocation?, changes: Bool = false,
                                      _ body: () throws -> T) async throws -> T {
        try Task.checkCancellation()
        log.append(operation)
        if let duration = latency[operation] { try await Task.sleep(for: duration) }
        await waitWhileHeld(operation)
        try Task.checkCancellation()
        guard isOnline else { throw FileSystemError(.offline, at: location) }
        let fault = nextFault(for: operation)
        if let fault, fault.moment == .before || !changes {
            throw FileSystemError(fault.code, at: location, retryAfter: fault.retryAfter)
        }
        let result = try body()
        if let fault { throw FileSystemError(fault.code, at: location, effect: .unknown, retryAfter: fault.retryAfter) }
        return result
    }

    private func nextFault(for operation: Operation) -> Fault? {
        guard let index = faults.firstIndex(where: { $0.operation == operation && $0.times > 0 }) else { return nil }
        if faults[index].skipping > 0 {
            faults[index].skipping -= 1
            return nil
        }
        faults[index].times -= 1
        return faults[index]
    }

    private func waitWhileHeld(_ operation: Operation) async {
        guard heldOperations.contains(operation) else { return }
        let key = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { wake in
                guard !Task.isCancelled else { return wake.resume() }
                blocked[key] = (operation, wake)
                for arrival in arrivals where arrival.operation == operation { arrival.wake.resume() }
                arrivals.removeAll { $0.operation == operation }
            }
        } onCancel: {
            Task { await self.unblock(key) }
        }
    }

    private func unblock(_ key: UUID) { blocked.removeValue(forKey: key)?.wake.resume() }

    // MARK: Finding items

    private func supports(_ feature: ProviderCapabilities.Features) -> Bool { profile.capabilities.supports(feature) }

    private func require(_ feature: ProviderCapabilities.Features, at location: FileLocation) throws {
        guard supports(feature) else { throw FileSystemError(.unsupported, at: location) }
    }

    private func own(_ location: FileLocation) throws -> RemoteLocation {
        guard let remote = location.remote, remote.connection == connection else {
            throw FileSystemError(.invalidRequest, at: location, detail: "Not a location of this provider")
        }
        return remote
    }

    private func children(of parent: Int) -> [Int] {
        nodes.filter { $0.value.parent == parent && $0.key != parent }.keys.sorted()
    }

    private func children(of parent: Int, named name: RemoteName) -> [Int] {
        children(of: parent).filter { child in
            let other = nodes[child]!.name
            return profile.capabilities.names.isCaseSensitive == false
                ? other.value.compare(name.value, options: .caseInsensitive) == .orderedSame : other == name
        }
    }

    private func child(_ component: RemoteLocation.Component, of parent: Int, at location: FileLocation) throws -> Int {
        if profile.usesItemIDs, let id = component.id {
            guard let node = Int(id.rawValue), nodes[node]?.parent == parent else { throw FileSystemError(.notFound, at: location) }
            return node
        }
        let found = children(of: parent, named: component.name)
        guard found.count < 2 else { throw FileSystemError(.ambiguousName, at: location) }
        guard let node = found.first else { throw FileSystemError(.notFound, at: location) }
        return node
    }

    private func find(_ location: FileLocation) throws -> Int {
        let remote = try own(location)
        var node = Self.rootNode
        for component in remote.components {
            guard nodes[node]!.isFolder else { throw FileSystemError(.notFound, at: location) }
            node = try child(component, of: node, at: location)
        }
        return node
    }

    /// The folder and name a new item would get
    private func place(_ location: FileLocation, makingParents: Bool = false) throws -> (parent: Int, name: RemoteName) {
        let remote = try own(location)
        guard let last = remote.components.last else { throw FileSystemError(.alreadyExists, at: location) }
        var node = Self.rootNode
        for component in remote.components.dropLast() {
            do {
                node = try child(component, of: node, at: location)
            } catch let error as FileSystemError where error.code == .notFound && makingParents {
                node = add(component.name, to: node, .folder(isMarker: false))
            }
            guard nodes[node]!.isFolder else { throw FileSystemError(.wrongKind, at: location) }
        }
        return (node, last.name)
    }

    /// Where a request would put an item: checks the name and what is there now, and changes nothing.
    /// `ignoring` is the item being renamed, which does not stand in its own way.
    private func target(_ location: FileLocation, _ disposition: WriteDisposition,
                        ignoring moved: Int? = nil) throws -> (existing: Int?, name: RemoteName) {
        let remote = try own(location)
        guard let last = remote.components.last else { throw FileSystemError(.alreadyExists, at: location) }
        guard profile.capabilities.names.problem(with: last.name) == nil else {
            throw FileSystemError(.invalidName, at: location)
        }
        let parent: Int
        do {
            parent = try find(location.parent!)
        } catch let error as FileSystemError where error.code == .notFound && !supports(.realFolders) {
            return (nil, last.name)   // Parents appear with the item
        }
        guard nodes[parent]!.isFolder else { throw FileSystemError(.wrongKind, at: location) }

        let taken: [Int]
        if profile.usesItemIDs, last.id != nil {
            taken = [try child(last, of: parent, at: location)]
        } else {
            taken = children(of: parent, named: last.name).filter { $0 != moved }
        }
        guard !taken.isEmpty else { return (nil, last.name) }
        guard case .replace(let expected) = disposition else { throw FileSystemError(.alreadyExists, at: location) }
        guard taken.count == 1 else { throw FileSystemError(.ambiguousName, at: location) }
        guard !nodes[taken[0]]!.isFolder else { throw FileSystemError(.wrongKind, at: location) }
        if let expected, expected != version(of: taken[0]) { throw FileSystemError(.changed, at: location) }
        return (taken[0], last.name)
    }

    private func chain(of node: Int) -> [Int] {
        var result: [Int] = []
        var current = node
        while current > 0 {
            result.insert(current, at: 0)
            current = nodes[current]!.parent
        }
        return result
    }

    private func isTrashed(_ node: Int) -> Bool {
        var current = node
        while current > 0 { current = nodes[current]!.parent }
        return current == Self.trashNode
    }

    private func location(of node: Int) -> FileLocation {
        .remote(chain(of: node).reduce(RemoteLocation(connection: connection)) {
            $0.appending(nodes[$1]!.name, id: profile.usesItemIDs ? ItemID(rawValue: String($1)) : nil)
        })
    }

    /// A weak version is what such servers offer, size and date: an edit that keeps both goes unnoticed
    private func version(of id: Int) -> ContentVersion {
        let node = nodes[id]!
        let token = profile.versionStrength == .strong
            ? "r\(node.revision)" : "\(node.data?.count ?? 0)-\(Int(node.modified.timeIntervalSinceReferenceDate))"
        return ContentVersion(token: token, strength: profile.versionStrength)
    }

    private func entry(_ id: Int) -> FileEntry {
        let node = nodes[id]!
        let kind: FileEntry.Kind = switch node.content {
        case .folder: .folder
        case .file: .file
        case .symlink(let target): .symlink(target: target)
        case .other: .other
        }
        return FileEntry(location: location(of: id), kind: kind, size: node.data.map { Int64($0.count) },
                         modified: node.modified, created: node.created,
                         isHidden: node.name.value.utf8.first == UInt8(ascii: "."), version: version(of: id))
    }

    // MARK: Changing items

    /// Time is a counter, so results do not depend on when a test runs
    private func now() -> Date {
        clock += 1
        return Date(timeIntervalSinceReferenceDate: Double(clock))
    }

    private func notify(_ folder: Int) {
        for watcher in watchers.values where watcher.folder == folder && isOnline { watcher.stream.yield(.contents) }
    }

    private func add(_ name: RemoteName, to parent: Int, _ content: Node.Content, modified: Date? = nil) -> Int {
        let id = nextNode
        nextNode += 1
        let date = now()
        nodes[id] = Node(name: name, parent: parent, content: content, modified: modified ?? date, created: date, revision: clock)
        notify(parent)
        return id
    }

    private func touch(_ id: Int, _ change: (inout Node) -> Void) {
        nodes[id]!.modified = now()
        nodes[id]!.revision = clock
        change(&nodes[id]!)
        notify(nodes[id]!.parent)
    }

    private func remove(_ id: Int) {
        let parent = nodes[id]!.parent
        for child in children(of: id) { remove(child) }
        guard nodes.removeValue(forKey: id) != nil else { return }
        notify(parent)
        dropEmptied(parent)
    }

    /// Without real folders, a folder nobody made is gone with its last item
    private func dropEmptied(_ folder: Int) {
        guard !supports(.realFolders), folder > 0, let node = nodes[folder],
              case .folder(isMarker: false) = node.content, children(of: folder).isEmpty else { return }
        remove(folder)
    }

    private func used() -> Int64 { nodes.values.reduce(0) { $0 + Int64($1.data?.count ?? 0) } }

    private func checkSize(_ size: Int64, replacing existing: Int?, at location: FileLocation) throws {
        if let limit = profile.capabilities.maxFileSize, size > limit { throw FileSystemError(.fileTooLarge, at: location) }
        let freed = existing.flatMap { nodes[$0]?.data?.count } ?? 0
        if let capacity = profile.capacity, used() - Int64(freed) + size > capacity {
            throw FileSystemError(.quotaExceeded, at: location)
        }
    }

    /// Writes the bytes under their final name, over `existing` or as a new item
    private func put(_ data: Data, modified: Date?, at location: FileLocation, over existing: Int?) throws -> FileEntry {
        let date = supports(.modificationDate) ? modified : nil
        if let existing {
            touch(existing) { node in
                node.content = .file(data)
                if let date { node.modified = date }
            }
            return entry(existing)
        }
        let (parent, name) = try place(location, makingParents: !supports(.realFolders))
        return entry(add(name, to: parent, .file(data), modified: date))
    }

    // MARK: Provider

    public func capabilities(at location: FileLocation) async throws -> ProviderCapabilities {
        try await perform(.capabilities, at: location) {
            _ = try own(location)
            return profile.capabilities
        }
    }

    public func list(_ folder: FileLocation, after cursor: ListCursor?) async throws -> ListPage {
        try await perform(.list, at: folder) {
            let node = try find(folder)
            // Every link here is dangling: targets are kept as text and never resolved
            if case .symlink = nodes[node]!.content { throw FileSystemError(.notFound, at: folder) }
            guard nodes[node]!.isFolder else { throw FileSystemError(.wrongKind, at: folder) }
            // The cursor names the folder and the last id sent, so items added or removed in between shift nothing
            var last = 0
            if let cursor {
                let parts = cursor.token.split(separator: ":").compactMap { Int($0) }
                guard parts.count == 2, parts[0] == node else { throw FileSystemError(.cursorExpired, at: folder) }
                last = parts[1]
            }
            let rest = children(of: node).filter { $0 > last }
            let page = rest.prefix(profile.pageSize)
            return ListPage(entries: page.map(entry),
                            next: rest.count > page.count ? ListCursor(token: "\(node):\(page.last!)") : nil,
                            unsafeNames: cursor == nil ? unsafeNames[node] ?? 0 : 0)
        }
    }

    public func locate(_ path: String, from root: FileLocation) async throws -> FileLocation {
        try await perform(.stat, at: root) {
            let start = home ?? RemoteLocation(connection: connection)
            guard root == self.root else { throw FileSystemError(.invalidRequest, at: root) }
            let isInHome = path == "~" || path.hasPrefix("~/")
            guard !isInHome || home != nil else { throw FileSystemError(.unsupported, at: root) }
            guard let place = start.following(isInHome ? String(path.dropFirst(2)) : path) else { throw FileSystemError(.invalidName, at: root) }
            return .remote(place)
        }
    }

    public func stat(_ location: FileLocation) async throws -> FileEntry {
        try await perform(.stat, at: location) { entry(try find(location)) }
    }

    public func read(_ file: FileLocation, range: ByteRange, expecting version: ContentVersion?) async throws -> any FileReader {
        let (id, current) = try await perform(.openRead, at: file) {
            let id = try find(file)
            guard nodes[id]!.data != nil else { throw FileSystemError(.wrongKind, at: file) }
            guard range.offset == 0 || supports(.rangedRead) else { throw FileSystemError(.unsupported, at: file) }
            guard version == nil || version == self.version(of: id) else { throw FileSystemError(.changed, at: file) }
            return (id, entry(id))
        }
        return Reader(system: self, node: id, entry: current, range: range)
    }

    /// Reads a slice, as long as the file is still the version the reader began with
    fileprivate func slice(of id: Int, began: FileEntry, offset: Int64, count: Int64) async throws -> Data? {
        try await perform(.read, at: began.location) {
            guard let data = nodes[id]?.data, version(of: id) == began.version else {
                throw FileSystemError(.changed, at: began.location)
            }
            guard offset < data.count, count > 0 else { return nil }
            let start = data.startIndex + Int(offset)
            return data.subdata(in: start..<min(data.endIndex, start + Int(min(count, Int64(data.count)))))
        }
    }

    public func write(_ file: FileLocation, options: WriteOptions) async throws -> any FileWriter {
        let upload = UUID()
        try await perform(.openWrite, at: file) {
            let (existing, _) = try target(file, options.disposition)
            if let size = options.size { try checkSize(size, replacing: existing, at: file) }
            openUploads.insert(upload)
        }
        return Writer(system: self, upload: upload, file: file, options: options)
    }

    fileprivate func accept(_ total: Int64, for file: FileLocation) async throws {
        try await perform(.write, at: file) { try checkSize(total, replacing: nil, at: file) }
    }

    fileprivate func commit(_ upload: UUID, _ data: Data, to file: FileLocation, options: WriteOptions) async throws -> FileEntry {
        try await perform(.commit, at: file, changes: true) {
            guard openUploads.contains(upload) else { throw FileSystemError(.invalidRequest, at: file) }
            if let size = options.size, size != data.count { throw FileSystemError(.invalidRequest, at: file) }
            // Checked again: someone else may have taken the name during the upload
            let (existing, _) = try target(file, options.disposition)
            try checkSize(Int64(data.count), replacing: existing, at: file)
            if let existing, !supports(.atomicReplace), let fault = nextFault(for: .finishReplace) {
                let parent = nodes[existing]!.parent
                remove(existing)
                let leftover = location(of: add(RemoteName(sanitizing: ".nspace-partial-\(upload)"), to: parent, .file(data)))
                openUploads.remove(upload)
                stranded[upload] = leftover
                throw FileSystemError(fault.code, at: leftover, effect: .unknown, retryAfter: fault.retryAfter)
            }
            let result = try put(data, modified: options.modified, at: file, over: existing)
            openUploads.remove(upload)
            return result
        }
    }

    /// Cleans up in a task of its own, because the caller's task may be cancelled already
    fileprivate func abort(_ upload: UUID, file: FileLocation) async throws {
        if let leftover = stranded[upload] { throw FileSystemError(.serverFailure, at: leftover, effect: .unknown) }
        guard openUploads.contains(upload) else { return }
        try await Task { try await perform(.abort, at: file) { _ = openUploads.remove(upload) } }.value
    }

    public func createFolder(_ folder: FileLocation) async throws -> FileEntry {
        try await perform(.createFolder, at: folder, changes: true) {
            _ = try target(folder, .createNew)
            let (parent, name) = try place(folder, makingParents: !supports(.realFolders))
            return entry(add(name, to: parent, .folder(isMarker: true)))
        }
    }

    public func createSymlink(_ link: FileLocation, target text: String) async throws -> FileEntry {
        try await perform(.createSymlink, at: link, changes: true) {
            try require(.symlinks, at: link)
            _ = try target(link, .createNew)
            let (parent, name) = try place(link)
            return entry(add(name, to: parent, .symlink(text)))
        }
    }

    public func setModificationDate(_ date: Date, of item: FileLocation) async throws -> FileEntry {
        try await perform(.setDate, at: item, changes: true) {
            try require(.settableDates, at: item)
            let id = try find(item)
            touch(id) { $0.modified = date }
            return entry(id)
        }
    }

    public func move(_ item: FileLocation, to destination: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        try await perform(.move, at: item, changes: true) {
            try require(.serverMove, at: item)
            let id = try find(item)
            guard id != Self.rootNode else { throw FileSystemError(.invalidRequest, at: item) }
            // Keeping the id in the target would name the item itself, so only its new name counts
            let landing = destination.remote.flatMap { remote in
                remote.name.flatMap { name in remote.parent.map { FileLocation.remote($0.appending(name)) } }
            } ?? destination
            let (existing, name) = try target(landing, disposition, ignoring: id)
            let (parent, _) = try place(landing)
            guard !chain(of: parent).contains(id) else { throw FileSystemError(.invalidRequest, at: destination) }
            // A folder never takes the place of a file
            if existing != nil, nodes[id]!.isFolder { throw FileSystemError(.wrongKind, at: destination) }
            if let existing { remove(existing) }
            let oldParent = nodes[id]!.parent
            nodes[id]!.parent = parent
            nodes[id]!.name = name
            notify(oldParent)
            notify(parent)
            return entry(id)
        }
    }

    public func copy(_ file: FileLocation, to destination: FileLocation, disposition: WriteDisposition) async throws -> FileEntry {
        try await perform(.copy, at: file, changes: true) {
            try require(.serverCopy, at: file)
            let id = try find(file)
            guard let data = nodes[id]!.data else { throw FileSystemError(.wrongKind, at: file) }
            let (existing, _) = try target(destination, disposition)
            guard existing != id else { throw FileSystemError(.invalidRequest, at: destination) }
            try checkSize(Int64(data.count), replacing: existing, at: destination)
            return try put(data, modified: nodes[id]!.modified, at: destination, over: existing)
        }
    }

    public func delete(_ item: FileLocation, recursively: Bool, expecting version: ContentVersion?) async throws {
        try await perform(.delete, at: item, changes: true) {
            if recursively { try require(.recursiveDelete, at: item) }
            let id = try find(item)
            guard id != Self.rootNode else { throw FileSystemError(.invalidRequest, at: item) }
            guard version == nil || version == self.version(of: id) else { throw FileSystemError(.changed, at: item) }
            guard recursively || (children(of: id).isEmpty && unsafeNames[id] == nil) else {
                throw FileSystemError(.folderNotEmpty, at: item)
            }
            remove(id)
        }
    }

    public func trash(_ item: FileLocation) async throws -> TrashedEntry {
        try await perform(.trash, at: item, changes: true) {
            try require(.trash, at: item)
            let id = try find(item)
            guard id != Self.rootNode else { throw FileSystemError(.invalidRequest, at: item) }
            let original = location(of: id), parent = nodes[id]!.parent
            nodes[id]!.parent = Self.trashNode
            notify(parent)
            dropEmptied(parent)
            let handle = RemoteLocation(connection: connection)
                .appending(RemoteName(sanitizing: ".trash")).appending(nodes[id]!.name, id: ItemID(rawValue: String(id)))
            return TrashedEntry(original: original, trashed: .remote(handle))
        }
    }

    public func restore(_ item: TrashedEntry) async throws -> FileEntry {
        try await perform(.restore, at: item.trashed, changes: true) {
            try require(.trash, at: item.trashed)
            guard let raw = try own(item.trashed).components.last?.id?.rawValue, let id = Int(raw),
                  nodes[id]?.parent == Self.trashNode else { throw FileSystemError(.notFound, at: item.trashed) }
            let (parent, name) = try place(item.original)
            guard children(of: parent, named: name).isEmpty else { throw FileSystemError(.alreadyExists, at: item.original) }
            nodes[id]!.parent = parent
            nodes[id]!.name = name
            notify(parent)
            return entry(id)
        }
    }

    public func watch(_ folder: FileLocation) async throws -> AsyncThrowingStream<FolderChange, any Error> {
        try await perform(.watch, at: folder) {
            guard profile.capabilities.changes == .push else { throw FileSystemError(.unsupported, at: folder) }
            let node = try find(folder)
            let key = UUID()
            let (stream, continuation) = AsyncThrowingStream.makeStream(of: FolderChange.self, throwing: (any Error).self)
            continuation.onTermination = { [weak self] _ in Task { await self?.stopWatching(key) } }
            watchers[key] = (node, continuation)
            return stream
        }
    }

    public var activeWatches: Int { watchers.count }

    private func stopWatching(_ key: UUID) { watchers[key] = nil }

    public func space(at location: FileLocation) async throws -> StorageSpace? {
        try await perform(.space, at: location) {
            _ = try own(location)
            return profile.capacity.map { StorageSpace(available: max(0, $0 - used()), total: $0) }
        }
    }
}

private actor Reader: FileReader {
    let entry: FileEntry
    private let system: InMemoryFileSystem
    private let node: Int
    private var offset: Int64
    private var remaining: Int64
    private var isClosed = false

    init(system: InMemoryFileSystem, node: Int, entry: FileEntry, range: ByteRange) {
        self.system = system
        self.node = node
        self.entry = entry
        offset = range.offset
        remaining = range.length ?? .max
    }

    func read(upTo count: Int) async throws -> Data? {
        guard !isClosed, count > 0 else { throw FileSystemError(.invalidRequest, at: entry.location) }
        let data = try await system.slice(of: node, began: entry, offset: offset, count: min(Int64(count), remaining))
        offset += Int64(data?.count ?? 0)
        remaining -= Int64(data?.count ?? 0)
        return data
    }

    func close() async { isClosed = true }
}

private actor Writer: FileWriter {
    private let system: InMemoryFileSystem
    private let upload: UUID
    private let file: FileLocation
    private let options: WriteOptions
    private var data = Data()
    private var isFinished = false

    init(system: InMemoryFileSystem, upload: UUID, file: FileLocation, options: WriteOptions) {
        self.system = system
        self.upload = upload
        self.file = file
        self.options = options
    }

    func write(_ chunk: Data) async throws {
        guard !isFinished else { throw FileSystemError(.invalidRequest, at: file) }
        try await system.accept(Int64(data.count + chunk.count), for: file)
        data.append(chunk)
    }

    func commit() async throws -> FileEntry {
        guard !isFinished else { throw FileSystemError(.invalidRequest, at: file) }
        isFinished = true
        return try await system.commit(upload, data, to: file, options: options)
    }

    func abort() async throws {
        isFinished = true
        try await system.abort(upload, file: file)
    }
}
