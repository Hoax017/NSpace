import Foundation
import NSpaceContracts

/// Lets so many callers in at a time, in the order they came. A cancelled caller stops waiting.
package final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var free: Int
    private var waiting: [(key: UUID, wake: CheckedContinuation<Bool, Never>)] = []

    package init(_ places: Int) { free = places }

    package func enter() async throws {
        let key = UUID()
        let isIn = await withTaskCancellationHandler {
            await withCheckedContinuation { (wake: CheckedContinuation<Bool, Never>) in
                let answer: Bool? = lock.withLock {
                    // Cancelled before it began: the handler has run already and found nobody
                    if Task.isCancelled { return false }
                    if free > 0 {
                        free -= 1
                        return true
                    }
                    waiting.append((key, wake))
                    return nil
                }
                if let answer { wake.resume(returning: answer) }
            }
        } onCancel: {
            let wake = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                guard let index = waiting.firstIndex(where: { $0.key == key }) else { return nil }
                return waiting.remove(at: index).wake
            }
            wake?.resume(returning: false)
        }
        guard isIn else { throw CancellationError() }
    }

    package func leave() {
        let next = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            if waiting.isEmpty {
                free += 1
                return nil
            }
            return waiting.removeFirst().wake
        }
        next?.resume(returning: true)
    }
}

/// Runs to its end even when the caller's task is cancelled, but not longer than the limit
package func inOwnTime<T: Sendable>(_ limit: Duration, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    let work = Task.detached { try await body() }
    let timer = Task.detached {
        try await Task.sleep(for: limit)
        work.cancel()
    }
    defer { timer.cancel() }
    do {
        return try await work.value
    } catch is CancellationError {
        throw FileSystemError(.timedOut)
    }
}

/// A value behind a lock
package final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    package init(_ value: Value) { self.value = value }
    package func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T { try lock.withLock { try body(&value) } }
}
