import Foundation

@MainActor
final class StreamRun {
    enum Update {
        case preview(String)
        case final(String)
        case failure(Error)
    }

    private let timeout: Duration
    private let update: (Update) -> Void
    private var session: (any TranscriptionSession)?
    private var writer: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var closed = false
    private var finishing = false

    init(timeout: Duration = .seconds(10), update: @escaping (Update) -> Void) {
        self.timeout = timeout
        self.update = update
    }

    func start(
        audio: AsyncThrowingStream<Data, Error>,
        connect: @escaping @MainActor () async throws -> any TranscriptionSession
    ) {
        setDeadline("Connection timed out.")
        writer = Task {
            do {
                let connection = try await connect()
                guard !closed else {
                    connection.cancel()
                    return
                }
                session = connection
                if !finishing { deadline?.cancel() }
                receive(from: connection)
                for try await chunk in audio {
                    try Task.checkCancellation()
                    try await connection.send(chunk)
                }
                try Task.checkCancellation()
                try await connection.endAudio()
            } catch { fail(error) }
        }
    }

    private func receive(from connection: any TranscriptionSession) {
        reader = Task {
            do {
                for try await event in connection.events {
                    guard !closed else { return }
                    switch event {
                    case .preview(let text): update(.preview(text))
                    case .final(let text):
                        guard finishing else { throw DictationError("The session ended early.") }
                        cancel()
                        update(.final(text))
                        return
                    }
                }
                throw DictationError("Connection closed before the final transcript.")
            } catch { fail(error) }
        }
    }

    func expectFinal() {
        guard !closed, !finishing else { return }
        finishing = true
        setDeadline("The final transcript timed out.")
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        deadline?.cancel()
        reader?.cancel()
        writer?.cancel()
        session?.cancel()
        session = nil
    }

    private func fail(_ error: Error) {
        guard !closed else { return }
        cancel()
        update(.failure(error))
    }

    private func setDeadline(_ message: String) {
        deadline?.cancel()
        deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            fail(DictationError(message))
        }
    }

    func wait() async {
        await writer?.value
        await reader?.value
    }
}
