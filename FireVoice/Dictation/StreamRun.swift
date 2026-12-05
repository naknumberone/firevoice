import Foundation

@MainActor
final class StreamRun {
    enum Update {
        case preview(String)
        case final(String)
        case failure(Error)
    }

    private let trace: DictationTrace
    private let timeout: Duration
    private let update: (Update) -> Void
    private var session: (any TranscriptionSession)?
    private var writer: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var sendDeadline: ContinuousClock.Instant?
    private var closed = false
    private var finishing = false

    init(
        timeout: Duration = .seconds(10), trace: DictationTrace = .standard,
        update: @escaping (Update) -> Void
    ) {
        self.trace = trace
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
                trace.record("provider.connecting")
                let connection = try await connect()
                trace.record("provider.connected")
                guard !closed else {
                    connection.cancel()
                    return
                }
                session = connection
                if !finishing { monitorSends() }
                receive(from: connection)
                for try await chunk in audio {
                    try Task.checkCancellation()
                    sendDeadline = .now + timeout
                    try await connection.send(chunk)
                    sendDeadline = nil
                }
                try Task.checkCancellation()
                trace.record("provider.endingAudio")
                try await connection.endAudio()
                trace.record("provider.audioEnded")
            } catch {
                if !closed { trace.record("provider.writerFailed code=\((error as NSError).code)") }
                fail(error)
            }
        }
    }

    private func monitorSends() {
        deadline?.cancel()
        deadline = Task {
            let clock = ContinuousClock()
            while !Task.isCancelled {
                let wake = sendDeadline ?? clock.now + timeout
                do { try await clock.sleep(until: wake) } catch { return }
                if let sendDeadline, clock.now >= sendDeadline {
                    trace.record("provider.sendTimeout")
                    fail(URLError(.timedOut))
                    return
                }
            }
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
                        trace.record("provider.final finishing=\(finishing) empty=\(text.isEmpty)")
                        guard finishing else { throw DictationError("The session ended early.") }
                        cancel()
                        update(.final(text))
                        return
                    }
                }
                throw DictationError("Connection closed before the final transcript.")
            } catch {
                if !closed { trace.record("provider.readerFailed code=\((error as NSError).code)") }
                fail(error)
            }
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
            trace.record(finishing ? "provider.finalTimeout" : "provider.connectionTimeout")
            fail(DictationError(message))
        }
    }

    func wait() async {
        await writer?.value
        await reader?.value
    }
}
