import Foundation
import NSpaceContracts

/// ssh's standard error while it connects: its questions, and the answers of the user. On the queue of its owner only.
package final class SSHConversation: @unchecked Sendable {
    private let context: SSHContext?
    private let queue: DispatchQueue
    /// Ends the connection
    private let refuse: (FileSystemError) -> Void
    /// The server or the user did something
    private let heard: () -> Void
    private var socket: Duplex?
    private var dialog: SSHDialog?
    private var questions: [Task<Void, Never>] = []
    private var isOver = false
    /// Once set, ssh has nothing more to ask, and what comes is given on as it is
    package var output: ((Data) -> Void)?
    /// How many answers the user still owes
    package private(set) var openQuestions = 0

    package init(with child: ChildProcess, _ context: SSHContext?, on queue: DispatchQueue, burst: Int = .max,
                 heard: @escaping () -> Void = {}, refuse: @escaping (FileSystemError) -> Void) {
        self.context = context
        self.queue = queue
        self.heard = heard
        self.refuse = refuse
        dialog = SSHDialog(context, pid: child.pid, reply: { [weak self] in self?.reply($0) },
                           ask: { [weak self] in self?.ask($0, rejected: $1, prompt: $2) },
                           refuse: { [weak self] in self?.refuse($0) })
        socket = Duplex(child.errors, on: queue, burst: burst, received: { [weak self] in self?.receive($0) }, ended: {})
    }

    private func receive(_ data: Data) {
        if let output { output(data) } else { dialog?.receive(data) }
    }

    /// Its last words, once the process has ended
    package func readAll() { socket?.readAll() }
    /// Why ssh ended before the server answered
    package func reason() -> (any Error)? { dialog?.reason() }
    package var lastWords: String? { dialog?.lastWords }

    private func reply(_ line: String) { socket?.write(Data("\(line)\n".utf8)) }

    private func ask(_ kind: CredentialKind, rejected: Bool, prompt: ServerPrompt?) {
        guard let context else { return reply("-") }
        openQuestions += 1
        questions.append(Task { [weak self] in
            let result: Result<Secret?, any Error>
            do { result = .success(try await context.secret(kind, rejected, prompt)) } catch { result = .failure(error) }
            self?.answered(result)
        })
    }

    private func answered(_ result: Result<Secret?, any Error>) {
        queue.async { [self] in
            openQuestions -= 1
            heard()
            guard !isOver else { return }
            switch result {
            case .success(let secret?):
                let bytes = secret.reveal()
                // ssh reads one line, so anything after it would be left for the next question
                guard !bytes.contains(where: { $0 == 0 || $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") }) else {
                    return refuse(FileSystemError(.authenticationFailed))
                }
                socket?.write(Data("+".utf8) + bytes + Data("\n".utf8))
            case .success(nil):
                refuse(FileSystemError(.authenticationRequired))
            case .failure(let error):
                refuse(error as? FileSystemError ?? FileSystemError(.authenticationRequired))
            }
        }
    }

    /// Takes back the open questions and closes the socket
    package func close() {
        isOver = true
        questions.forEach { $0.cancel() }
        questions = []
        socket?.close()
    }
}
