import Foundation
import NSpaceContracts

/// Connects, finds and disconnects shares. Holds the rules, and leaves the work to macOS behind `ShareSystem`.
public actor NetworkShares {
    /// Gives the password, or nil when the user declined. True: the server refused the last one.
    public typealias Password = @Sendable (Bool) async throws -> Secret?

    private let system: any ShareSystem
    private let answerLimit: Duration
    private let unmountLimit: Duration
    /// Connections being made, with those who wait for the same one
    private var opening: [ShareTarget: [UUID: AsyncStream<Result<OpenedShare, any Error>>.Continuation]] = [:]
    /// Looks that have not come back, by mount point
    private var looking: [String: Int] = [:]
    private var silent: Set<String> = []

    public init(system: any ShareSystem = SystemShares(), answerLimit: Duration = .seconds(5), unmountLimit: Duration = .seconds(20)) {
        self.system = system
        self.answerLimit = answerLimit
        self.unmountLimit = unmountLimit
    }

    /// Every volume, of this Mac too
    public nonisolated func table() -> [Mount] { system.mounts() }

    /// What is mounted now. Asks no server, so it is safe on the main thread.
    public nonisolated func mounted() -> [MountedShare] { system.mounts().compactMap(MountedShare.init) }

    // MARK: Connecting

    /// Uses the share if it is mounted, by whomever, and mounts it otherwise
    public func open(_ target: ShareTarget, password: Password) async throws -> OpenedShare {
        while true {
            try Task.checkCancellation()
            if let there = try existing(target) { return OpenedShare(mountPoint: there.mountPoint, wasMounted: true) }
            guard opening[target] != nil else { break }
            // Someone else is at it: one mount, and one dialog
            if let result = await outcome(of: target) { return try result.get() }
        }
        opening[target] = [:]
        let result: Result<OpenedShare, any Error>
        do { result = .success(try await mount(target, password)) } catch { result = .failure(error) }
        for waiting in (opening.removeValue(forKey: target) ?? [:]).values {
            // Whoever gave up did not decide for the others
            if case .failure(is CancellationError) = result {} else { waiting.yield(result) }
            waiting.finish()
        }
        return try result.get()
    }

    /// nil when it was given up, or this task is cancelled
    private func outcome(of target: ShareTarget) async -> Result<OpenedShare, any Error>? {
        let key = UUID()
        let (results, waiting) = AsyncStream<Result<OpenedShare, any Error>>.makeStream()
        opening[target]?[key] = waiting
        defer { opening[target]?[key] = nil }
        for await result in results { return result }
        return nil
    }

    private func existing(_ target: ShareTarget) throws -> MountedShare? {
        guard !target.share.isEmpty else { return nil }
        let found = mounted().map { ($0, $0.fit(target)) }
        if let match = found.first(where: { $0.1 == .yes }) { return match.0 }
        if found.contains(where: { $0.1 == .otherAccount }) { throw ShareError(.otherAccount) }
        return nil
    }

    private func mount(_ target: ShareTarget, _ password: Password) async throws -> OpenedShare {
        var rejected = false
        while true {
            var secret: Secret?
            if case .user = target.account {
                secret = try await password(rejected)
                try Task.checkCancellation()
                if secret == nil { throw ShareError(.declined) }
            }
            do {
                let points = try await system.mount(target, password: secret, mayAsk: target.account == .ask || target.share.isEmpty)
                // The path goes to the panes, so it has to be a volume that is really there
                let table = system.mounts()
                guard let point = points.first(where: { point in table.contains { $0.path == point } }) else { throw ShareError(.failed(0)) }
                return OpenedShare(mountPoint: point, wasMounted: false)
            } catch let error as ShareError {
                switch error.reason {
                case .wrongPassword where secret != nil: rejected = true
                case .wrongPassword where target.account == .guest: throw ShareError(.guestRefused)
                case .alreadyMounted:
                    // The Finder was faster, or knows the server under another name
                    guard let there = try existing(target) else { throw error }
                    return OpenedShare(mountPoint: there.mountPoint, wasMounted: true)
                default: throw error
                }
            }
        }
    }

    // MARK: Looking

    /// What the names lead to. Fails with `.notAnswering` when the server takes too long. The thread that asked is then lost
    /// until macOS gives up, so nothing more is asked on that share before it comes back.
    public func look(_ names: [String], on mountPoint: String) async throws -> ShareItem {
        // Looks that were given up hold a thread too
        guard !silent.contains(mountPoint), looking[mountPoint, default: 0] < 16 else { throw ShareError(.notAnswering) }
        looking[mountPoint, default: 0] += 1
        let answer = try await Self.within(answerLimit) { [system] in
            let result: Result<ShareItem, any Error>
            do { result = .success(try await system.look(names, on: mountPoint)) } catch { result = .failure(error) }
            await self.cameBack(from: mountPoint)
            return try result.get()
        }
        if let answer { return answer }
        if looking[mountPoint] != nil { silent.insert(mountPoint) }
        throw ShareError(.notAnswering)
    }

    private func cameBack(from mountPoint: String) {
        let left = (looking[mountPoint] ?? 1) - 1
        looking[mountPoint] = left > 0 ? left : nil
        if left == 0 { silent.remove(mountPoint) }
    }

    // MARK: Disconnecting

    /// Never forced unless told to. One that is gone already is not an error.
    public func disconnect(_ mountPoint: String, force: Bool = false) async throws {
        guard system.mounts().contains(where: { $0.path == mountPoint }) else { return }
        let done: Void? = try await Self.within(unmountLimit) { [system] in try await system.unmount(mountPoint, force: force) }
        guard done != nil else { throw ShareError(.notAnswering) }
    }

    /// nil when the time is up. The work then goes on by itself, because what it waits for cannot be stopped.
    private static func within<Value: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value? {
        let first = First<Value?>()
        let timer = Task.detached {
            do { try await Task.sleep(for: limit) } catch { return }
            first.settle(.success(nil))
        }
        defer { timer.cancel() }
        Task.detached {
            do { first.settle(.success(try await work())) } catch { first.settle(.failure(error)) }
        }
        return try await withTaskCancellationHandler { try await withCheckedThrowingContinuation(first.wait) } onCancel: {
            first.settle(.failure(CancellationError()))
        }
    }
}

/// Takes the first of several results
final class First<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var waiting: CheckedContinuation<Value, any Error>?

    var isSettled: Bool { lock.withLock { result != nil } }

    func wait(_ continuation: CheckedContinuation<Value, any Error>) {
        let known = lock.withLock {
            if result == nil { waiting = continuation }
            return result
        }
        if let known { continuation.resume(with: known) }
    }

    func settle(_ new: Result<Value, any Error>) {
        let continuation: CheckedContinuation<Value, any Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = new
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume(with: new)
    }
}
