import Foundation
import NSpaceContracts

// Private concern: waiting. Every wait on the server goes through here, so that it ends when the task is cancelled, even
// when the server says nothing, and so that an answer nobody waits for any more can still be cleaned up after.

/// A value that arrives once. More than one caller can wait for it, and one that stopped waiting can come back.
final class Promise<Value: Sendable>: @unchecked Sendable {
    private final class Waiter {
        var continuation: CheckedContinuation<Value, any Error>?
        var stopped: (any Error)?
    }

    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var waiters: [ObjectIdentifier: Waiter] = [:]
    private var callbacks: [@Sendable (Result<Value, any Error>) -> Void] = []

    /// The first result counts, later ones are ignored
    func finish(_ value: Result<Value, any Error>) {
        let (waiting, callbacks) = lock.withLock { () -> ([Waiter], [@Sendable (Result<Value, any Error>) -> Void]) in
            guard result == nil else { return ([], []) }
            result = value
            defer {
                waiters = [:]
                self.callbacks = []
            }
            return (Array(waiters.values), self.callbacks)
        }
        for waiter in waiting { waiter.continuation?.resume(with: value) }
        for callback in callbacks { callback(value) }
    }

    /// Runs once the value is there, which may be now
    func whenDone(_ callback: @escaping @Sendable (Result<Value, any Error>) -> Void) {
        let known = lock.withLock { () -> Result<Value, any Error>? in
            if result == nil { callbacks.append(callback) }
            return result
        }
        if let known { callback(known) }
    }

    enum Cancellation: Sendable {
        case stopsWaiting
        /// For a change that was sent: its outcome is worth a short wait
        case stopsAfter(Duration)
        /// For cleaning up, which runs in cancelled tasks. Needs a limit.
        case isIgnored
    }

    func value(_ cancellation: Cancellation = .stopsWaiting, limit: Duration? = nil) async throws -> Value {
        let waiter = Waiter()
        let box = UncheckedBox(waiter)
        if let limit { after(limit) { self.stop(box.value, with: FileSystemError(.timedOut)) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let known = lock.withLock { () -> Result<Value, any Error>? in
                    if let result { return result }
                    if let stopped = waiter.stopped { return .failure(stopped) }
                    waiter.continuation = continuation
                    waiters[ObjectIdentifier(waiter)] = waiter
                    return nil
                }
                if let known { continuation.resume(with: known) }
            }
        } onCancel: {
            switch cancellation {
            case .stopsWaiting: stop(box.value, with: CancellationError())
            case .stopsAfter(let grace): after(grace) { self.stop(box.value, with: CancellationError()) }
            case .isIgnored: break
            }
        }
    }

    private func after(_ duration: Duration, _ work: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + duration.seconds, execute: work)
    }

    private func stop(_ waiter: Waiter, with error: any Error) {
        let continuation = lock.withLock { () -> CheckedContinuation<Value, any Error>? in
            waiter.stopped = waiter.stopped ?? error
            waiters[ObjectIdentifier(waiter)] = nil
            defer { waiter.continuation = nil }
            return result == nil ? waiter.continuation : nil
        }
        continuation?.resume(throwing: error)
    }
}

/// Only touched under the lock of its promise
private struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

extension Duration {
    var seconds: Double { self / .seconds(1) }
}

/// Lets so many callers in at once, in the order they came
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var free: Int
    private var queue: [Promise<Void>] = []

    init(_ places: Int) { free = places }

    func pass<T: Sendable>(_ work: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if let turn = enter() {
            do {
                try await turn.value()
            } catch {
                // The place may have come at the same moment: it goes to the next one then
                withdraw(turn)
                throw error
            }
        }
        defer { leave() }
        try Task.checkCancellation()
        return try await work()
    }

    private func enter() -> Promise<Void>? {
        lock.withLock {
            if free > 0 {
                free -= 1
                return nil
            }
            let turn = Promise<Void>()
            queue.append(turn)
            return turn
        }
    }

    private func withdraw(_ turn: Promise<Void>) {
        let hadPlace = lock.withLock {
            guard let index = queue.firstIndex(where: { $0 === turn }) else { return true }
            queue.remove(at: index)
            return false
        }
        if hadPlace { leave() }
    }

    private func leave() {
        let next = lock.withLock { () -> Promise<Void>? in
            if queue.isEmpty {
                free += 1
                return nil
            }
            return queue.removeFirst()
        }
        next?.finish(.success(()))
    }
}
