import Foundation

// The child process and the two sockets to it. Used on one serial queue only.
//
// Process cannot start a new session, hence posix_spawn. A session of its own keeps ssh off the terminal NSpace may have been
// started from, and makes a process group: helpers of ssh, such as a ProxyCommand, end with it.

package struct LaunchFailure: Error {
    package let reason: String
}

private func socketPair() throws -> (ours: Int32, theirs: Int32) {
    var ends: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw LaunchFailure(reason: String(cString: strerror(errno))) }
    for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
    var on: Int32 = 1
    // A write to a process that ended must fail, not raise SIGPIPE in the app
    setsockopt(ends[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
    return (ends[0], ends[1])
}

/// Our end of a socket. Never blocks: what the other side does not take yet waits here.
package final class Duplex {
    private let descriptor: Int32
    private let queue: DispatchQueue
    private let reading: any DispatchSourceRead
    private var writing: (any DispatchSourceWrite)?
    private var outbound: [Data] = []
    private var isClosed = false
    /// The descriptor may be closed only when no source uses it any more
    private let sources = DispatchGroup()
    private let received: (Data) -> Void
    private let ended: () -> Void
    /// How often it reads before others on the queue get their turn
    private let burst: Int

    /// `burst` keeps a side that never stops talking from holding the queue: what is left comes with the next event
    package init(_ descriptor: Int32, on queue: DispatchQueue, burst: Int = .max, received: @escaping (Data) -> Void, ended: @escaping () -> Void) {
        self.descriptor = descriptor
        self.queue = queue
        self.burst = burst
        self.received = received
        self.ended = ended
        reading = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        sources.enter()
        reading.setCancelHandler { [sources] in sources.leave() }
        reading.setEventHandler { [weak self] in self?.read(times: burst) }
        reading.activate()
    }

    /// Takes everything that is there. Also called when the process has ended, for its last words.
    package func readAll() { read(times: .max) }

    private func read(times: Int) {
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        var left = times
        while !isClosed, left > 0 {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count > 0 {
                left -= 1
                received(Data(buffer.prefix(count)))
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN {
                return
            } else {
                // Stays readable for ever once at its end
                if !reading.isCancelled { reading.cancel() }
                ended()
                return
            }
        }
    }

    package func write(_ data: Data) {
        guard !isClosed, !data.isEmpty else { return }
        outbound.append(data)
        if writing == nil { flush() }
    }

    private func flush() {
        while let next = outbound.first {
            let count = next.withUnsafeBytes { send(descriptor, $0.baseAddress!, $0.count, 0) }
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN {
                if writing == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
                    sources.enter()
                    source.setCancelHandler { [sources] in sources.leave() }
                    source.setEventHandler { [weak self] in self?.flush() }
                    writing = source
                    source.activate()
                }
                return
            }
            guard count >= 0 else {
                // The other side is gone. The reading side tells the owner.
                outbound = []
                break
            }
            if count == next.count { outbound.removeFirst() } else { outbound[0] = Data(next.dropFirst(count)) }
        }
        writing?.cancel()
        writing = nil
    }

    package func close() {
        guard !isClosed else { return }
        isClosed = true
        outbound = []
        shutdown(descriptor, SHUT_RDWR)
        if !reading.isCancelled { reading.cancel() }
        writing?.cancel()
        writing = nil
        sources.notify(queue: queue) { [descriptor] in Darwin.close(descriptor) }
    }
}

package final class ChildProcess: @unchecked Sendable {
    package let pid: pid_t
    /// Our ends: the protocol, and the child's standard error
    package let channel: Int32
    package let errors: Int32
    /// Known once it exited by itself, and nil when a signal ended it
    package private(set) var exitCode: Int32?
    private let queue: DispatchQueue
    private var source: (any DispatchSourceProcess)?
    private var exited: (() -> Void)?
    private var isReaped = false

    /// `exited` runs on the queue, once, after the process is gone
    package init(_ path: String, _ arguments: [String], environment: [String: String], on queue: DispatchQueue,
         exited: @escaping () -> Void) throws {
        let channel = try socketPair()
        defer { Darwin.close(channel.theirs) }
        let errors: (ours: Int32, theirs: Int32)
        do { errors = try socketPair() } catch {
            Darwin.close(channel.ours)
            throw error
        }
        defer { Darwin.close(errors.theirs) }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, channel.theirs, 0)
        posix_spawn_file_actions_adddup2(&actions, channel.theirs, 1)
        posix_spawn_file_actions_adddup2(&actions, errors.theirs, 2)
        // The app may ignore or block signals that the child needs in order to end
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))

        let argv = ([path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        guard result == 0 else {
            Darwin.close(channel.ours)
            Darwin.close(errors.ours)
            throw LaunchFailure(reason: String(cString: strerror(result)))
        }
        self.pid = pid
        self.channel = channel.ours
        self.errors = errors.ours
        self.queue = queue
        self.exited = exited
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        self.source = source
        // Keeps this object until the process is gone, whoever let go of it
        source.setEventHandler { self.reap() }
        source.activate()
    }

    private func reap() {
        guard !isReaped else { return }
        var info = siginfo_t()
        // Looks without reaping: until then neither the pid nor the group can belong to someone else
        guard waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0, info.si_pid == pid else { return }
        killpg(pid, SIGKILL)    // What it started and left behind
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        if status & 0x7F == 0 { exitCode = status >> 8 & 0xFF }
        isReaped = true
        source?.cancel()
        source = nil
        exited?()
        exited = nil
    }

    /// Ends the process whatever it is doing. The caller has closed the sockets, so an idle one leaves on its own first.
    package func stop(after grace: Duration) {
        guard !isReaped else { return }
        queue.asyncAfter(deadline: .now() + grace.seconds) { self.signal(SIGTERM) }
        queue.asyncAfter(deadline: .now() + grace.seconds + 2) { self.signal(SIGKILL) }
    }

    private func signal(_ number: Int32) {
        reap()
        if !isReaped { killpg(pid, number) }
    }
}
