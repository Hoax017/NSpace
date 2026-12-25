import Foundation

/// Waits until something asynchronous has happened. False when it did not, so a test fails instead of hanging:
/// `#expect(await eventually { await system.log.count == 2 })`
public func eventually(isolation: isolated (any Actor)? = #isolation, _ condition: () async throws -> Bool) async rethrows -> Bool {
    // Generous: a cold CI runner has stalled the whole test process for over a minute.
    // Checked once more after the deadline, because the stall can end right there.
    let deadline = ContinuousClock.now + .seconds(120)
    while ContinuousClock.now < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return try await condition()
}

/// Time that only passes when the test says so
public final class ManualTime: @unchecked Sendable {
    private struct Sleeper {
        let duration: Duration
        let deadline: ContinuousClock.Instant
        let wake: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current = ContinuousClock.now
    private var sleepers: [UUID: Sleeper] = [:]

    public init() {}

    public var now: ContinuousClock.Instant { lock.withLock { current } }

    /// How long each sleeping caller asked for, shortest first
    public var sleeping: [Duration] { lock.withLock { sleepers.values.map(\.duration).sorted() } }

    public func sleep(_ duration: Duration) async throws {
        let key = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, any Error>) in
                lock.withLock {
                    // Cancelled before it began: the handler has run already and found nobody
                    if Task.isCancelled { return wake.resume(throwing: CancellationError()) }
                    sleepers[key] = Sleeper(duration: duration, deadline: current + duration, wake: wake)
                }
            }
        } onCancel: {
            lock.withLock { sleepers.removeValue(forKey: key) }?.wake.resume(throwing: CancellationError())
        }
    }

    public func advance(by duration: Duration) {
        let due = lock.withLock {
            current += duration
            let due = sleepers.filter { $0.value.deadline <= current }
            for key in due.keys { sleepers[key] = nil }
            return due.values.sorted { $0.deadline < $1.deadline }
        }
        for sleeper in due { sleeper.wake.resume() }
    }
}
