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
        case recorded(
            sampleRate: Double, maxFileBytes: Int? = nil,
            transcribe: @MainActor (URL) async throws -> String)
    }

    private enum Phase {
        case capturing, draining, endingAudio, closed
    }

    private var live = true
    private let trace: DictationTrace
    private let clock: DictationClock
    private let timeout: Duration
    private let onRecordingLimit: () -> Void
    private let update: (Update) -> Void
    private var session: (any TranscriptionSession)?
    private var writer: Task<Void, Never>?
    private var replay: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var sendDeadline: ContinuousClock.Instant?
    private var phase = Phase.capturing
    private var sentAudio = false

    init(
        timeout: Duration = .seconds(10), clock: DictationClock = .continuous,
        trace: DictationTrace = .standard,
        onRecordingLimit: @escaping () -> Void = {},
        update: @escaping (Update) -> Void
    ) {
        self.clock = clock
        self.trace = trace
        self.timeout = timeout
        self.onRecordingLimit = onRecordingLimit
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
                if case .recorded(let rate, let maxFileBytes, let transcribe) = input, !live {
                    try await record(
                        audio, rate: rate, maxFileBytes: maxFileBytes, transcribe: transcribe,
                        connect: connect)
                } else {
                    try await stream(connect: connect) { connection in
                        for try await chunk in audio { try await self.send(chunk, to: connection) }
                    }
                }
            } catch {
                if phase != .closed {
                    trace.record("provider.writerFailed code=\((error as NSError).code)")
                }
                fail(error)
            }
        }
    }

    func enableLive() {
        guard phase == .capturing else { return }
        live = true
    }

    private func record(
        _ audio: AsyncThrowingStream<Data, Error>, rate: Double, maxFileBytes: Int?,
        transcribe: @MainActor (URL) async throws -> String,
        connect: @escaping @MainActor () async throws -> any TranscriptionSession
    ) async throws {
        let recording = try SourcedFailure.tracking("Audio recording") {
            try WaveRecording(sampleRate: rate)
        }
        var remainingPCMBytes = maxFileBytes.map(WaveRecording.pcmCapacity)
        for try await chunk in audio {
            try Task.checkCancellation()
            if !live, let remaining = remainingPCMBytes {
                if chunk.count >= remaining {
                    if phase == .capturing {
                        expectFinal()
                        onRecordingLimit()
                    }
                    try await recording.append(chunk.prefix(remaining))
                    break
                }
                remainingPCMBytes = remaining - chunk.count
            }
            try await recording.append(chunk)
            if live { startReplay(recording, connect: connect) }
        }
        try Task.checkCancellation()
        let hasAudio = try await recording.finish()
        if live {
            startReplay(recording, connect: connect)
        } else {
            guard phase == .draining else {
                throw SourcedFailure(
                    "Microphone", DictationError("The microphone stopped unexpectedly."))
            }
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
                    for await _ in recording.updates {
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
        guard phase != .closed else {
            connection.cancel()
            return
        }
        trace.record("provider.connected")
        session = connection
        monitorSends()
        receive(from: connection)
        try await sendAudio(connection)
        try Task.checkCancellation()
        guard phase == .draining else {
            throw SourcedFailure(
                "Microphone", DictationError("The microphone stopped unexpectedly."))
        }
        guard sentAudio else {
            deliver("")
            return
        }
        setDeadline("The final transcript timed out.")
        trace.record("provider.endingAudio")
        phase = .endingAudio
        try await connection.endAudio()
        trace.record("provider.audioEnded")
    }

    private func send(_ chunk: Data, to connection: any TranscriptionSession) async throws {
        try Task.checkCancellation()
        guard !chunk.isEmpty else { return }
        sendDeadline = clock.now() + timeout
        try await connection.send(chunk)
        sentAudio = true
        sendDeadline = nil
    }

    private func monitorSends() {
        deadline?.cancel()
        deadline = Task {
            while !Task.isCancelled {
                let wake = sendDeadline ?? clock.now() + timeout
                do { try await clock.sleep(wake) } catch { return }
                if let sendDeadline, clock.now() >= sendDeadline {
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
                    guard phase != .closed else {
                        trace.record("provider.ignoredClosedSessionEvent")
                        return
                    }
                    switch event {
                    case .preview(let text): update(.preview(text))
                    case .final(let text):
                        trace.record("provider.final empty=\(text.isEmpty)")
                        guard phase == .endingAudio else {
                            throw DictationError("The session ended early.")
                        }
                        deliver(text)
                        return
                    }
                }
                throw DictationError("Connection closed before the final transcript.")
            } catch {
                if phase != .closed {
                    trace.record("provider.readerFailed code=\((error as NSError).code)")
                }
                fail(error)
            }
        }
    }

    func expectFinal() {
        guard phase == .capturing else { return }
        phase = .draining
    }

    private func deliver(_ text: String) {
        guard phase != .closed else { return }
        cancel()
        update(.final(text))
    }

    func cancel() {
        guard phase != .closed else { return }
        phase = .closed
        deadline?.cancel()
        reader?.cancel()
        writer?.cancel()
        replay?.cancel()
        session?.cancel()
        session = nil
    }

    private func fail(_ error: Error) {
        guard phase != .closed else { return }
        cancel()
        update(.failure(error))
    }

    private func setDeadline(_ message: DiagnosticMessage, after duration: Duration? = nil) {
        deadline?.cancel()
        let wake = clock.now() + (duration ?? timeout)
        deadline = Task {
            do { try await clock.sleep(wake) } catch { return }
            trace.record(
                phase == .capturing ? "provider.connectionTimeout" : "provider.finalTimeout")
            fail(DictationError(message))
        }
    }

    func wait() async {
        await writer?.value
        await replay?.value
        await reader?.value
    }
}
