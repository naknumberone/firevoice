import Foundation

@MainActor
final class TranscriptionRun {
    enum Update {
        case preview(String)
        case final(String)
        case failure(Error)
    }

    enum Input {
        case live
        case recorded(sampleRate: Double, transcribe: @MainActor (URL) async throws -> String)
    }

    private var live = true
    private let trace: DictationTrace
    private let timeout: Duration
    private let update: (Update) -> Void
    private var session: (any TranscriptionSession)?
    private var writer: Task<Void, Never>?
    private var replay: Task<Void, Never>?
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
        audio: AsyncThrowingStream<Data, Error>, input: Input = .live,
        connect: @escaping @MainActor () async throws -> any TranscriptionSession
    ) {
        if case .recorded = input { live = false }
        writer = Task {
            do {
                try Task.checkCancellation()
                if case .recorded(let rate, let transcribe) = input, !live {
                    try await record(audio, rate: rate, transcribe: transcribe, connect: connect)
                } else {
                    try await stream(connect: connect) { connection in
                        for try await chunk in audio { try await self.send(chunk, to: connection) }
                    }
                }
            } catch {
                if !closed { trace.record("provider.writerFailed code=\((error as NSError).code)") }
                fail(error)
            }
        }
    }

    func enableLive() {
        guard !finishing else { return }
        live = true
    }

    private func record(
        _ audio: AsyncThrowingStream<Data, Error>, rate: Double,
        transcribe: @MainActor (URL) async throws -> String,
        connect: @escaping @MainActor () async throws -> any TranscriptionSession
    ) async throws {
        let recording = try WaveRecording(sampleRate: rate)
        for try await chunk in audio {
            try Task.checkCancellation()
            try await recording.append(chunk)
            if live { startReplay(recording, connect: connect) }
        }
        try Task.checkCancellation()
        let hasAudio = try await recording.finish()
        if live {
            startReplay(recording, connect: connect)
        } else {
            guard finishing else { throw DictationError("The microphone stopped unexpectedly.") }
            defer { withExtendedLifetime(recording) {} }
            setDeadline("Recorded transcription timed out.", after: .seconds(600))
            let text = hasAudio ? try await transcribe(recording.url) : ""
            deliver(text)
        }
    }

    private func startReplay(
        _ recording: WaveRecording,
        connect: @escaping @MainActor () async throws -> any TranscriptionSession
    ) {
        guard replay == nil else { return }
        replay = Task {
            do {
                try await stream(connect: connect) { connection in
                    for await _ in await recording.updates {
                        while let chunk = try await recording.readPCM(), !chunk.isEmpty {
                            try await self.send(chunk, to: connection)
                        }
                    }
                }
            } catch { fail(error) }
        }
    }

    private func stream(
        connect: @MainActor () async throws -> any TranscriptionSession,
        sendAudio: @MainActor (any TranscriptionSession) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        setDeadline("Connection timed out.")
        trace.record("provider.connecting")
        let connection = try await connect()
        guard !closed else {
            connection.cancel()
            return
        }
        trace.record("provider.connected")
        session = connection
        monitorSends()
        receive(from: connection)
        try await sendAudio(connection)
        try Task.checkCancellation()
        setDeadline("The final transcript timed out.")
        trace.record("provider.endingAudio")
        try await connection.endAudio()
        trace.record("provider.audioEnded")
    }

    private func send(_ chunk: Data, to connection: any TranscriptionSession) async throws {
        try Task.checkCancellation()
        sendDeadline = .now + timeout
        try await connection.send(chunk)
        sendDeadline = nil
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
                        deliver(text)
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
    }

    private func deliver(_ text: String) {
        guard !closed else { return }
        cancel()
        update(.final(text))
    }

    func cancel() {
        guard !closed else { return }
        closed = true
        deadline?.cancel()
        reader?.cancel()
        writer?.cancel()
        replay?.cancel()
        session?.cancel()
        session = nil
    }

    private func fail(_ error: Error) {
        guard !closed else { return }
        cancel()
        update(.failure(error))
    }

    private func setDeadline(_ message: String, after duration: Duration? = nil) {
        deadline?.cancel()
        deadline = Task {
            do { try await Task.sleep(for: duration ?? timeout) } catch { return }
            trace.record(finishing ? "provider.finalTimeout" : "provider.connectionTimeout")
            fail(DictationError(message))
        }
    }

    func wait() async {
        await writer?.value
        await replay?.value
        await reader?.value
    }
}
