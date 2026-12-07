import Foundation

@MainActor
final class TranscriptionRun {
    static let recordedTimeout: Duration = .seconds(600)

    enum Update {
        case preview(String)
        case final(String)
        case failure(Error)
    }

    struct Input {
        let sampleRate: Double
        let maxFileBytes: Int?
        let minimumFileDuration: TimeInterval
        let transcribe: (@MainActor (URL) async throws -> String)?

        static func live(sampleRate: Double) -> Self {
            Self(sampleRate: sampleRate, maxFileBytes: nil, minimumFileDuration: 0, transcribe: nil)
        }

        static func recorded(
            sampleRate: Double, maxFileBytes: Int? = nil, minimumFileDuration: TimeInterval = 0,
            transcribe: @escaping @MainActor (URL) async throws -> String
        ) -> Self {
            Self(
                sampleRate: sampleRate, maxFileBytes: maxFileBytes,
                minimumFileDuration: minimumFileDuration, transcribe: transcribe)
        }
    }

    private enum Phase {
        case capturing, draining, endingAudio, closed
    }

    private enum Recording {
        case capturing
        case finalized(WaveRecording, WaveRecording.Contents)
        case none
    }

    private var live = true
    private let trace: DictationTrace
    private let clock: DictationClock
    private let timeout: Duration
    private let onRecordingLimit: () -> Void
    private let onUnrecognized: (URL, TimeInterval, Error) -> Void
    private let update: (Update) -> Void
    private var session: (any TranscriptionSession)?
    private var writer: Task<Void, Never>?
    private var replay: Task<Void, Never>?
    private var reader: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var sendDeadline: ContinuousClock.Instant?
    private var phase = Phase.capturing
    private var sentAudio = false
    private var providerError: Error?
    private var recording = Recording.capturing
    private(set) var duration: TimeInterval = 0

    init(
        timeout: Duration = .seconds(10), clock: DictationClock = .continuous,
        trace: DictationTrace = .standard,
        onRecordingLimit: @escaping () -> Void = {},
        onUnrecognized: @escaping (URL, TimeInterval, Error) -> Void = { _, _, _ in },
        update: @escaping (Update) -> Void
    ) {
        self.clock = clock
        self.trace = trace
        self.timeout = timeout
        self.onRecordingLimit = onRecordingLimit
        self.onUnrecognized = onUnrecognized
        self.update = update
    }

    func start(
        audio: AsyncThrowingStream<Data, Error>, input: Input = .live(sampleRate: 16_000),
        connect: @escaping @MainActor () async throws -> any TranscriptionSession
    ) {
        live = input.transcribe == nil
        writer = Task {
            do {
                try Task.checkCancellation()
                try await record(audio, input: input, connect: connect)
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
        _ audio: AsyncThrowingStream<Data, Error>, input: Input,
        connect: @escaping @MainActor () async throws -> any TranscriptionSession
    ) async throws {
        let recording = try SourcedFailure.tracking("Audio recording") {
            try WaveRecording(sampleRate: input.sampleRate)
        }
        if live {
            startReplay(recording, connect: connect)
        } else {
            await recording.prepareFileUpload()
        }
        var captureError: Error?
        do {
            try await capture(
                audio, in: recording, maxFileBytes: input.maxFileBytes, connect: connect)
        } catch { captureError = error }
        try Task.checkCancellation()
        let contents: WaveRecording.Contents
        do { contents = try await recording.finish() } catch { throw captureError ?? error }
        try Task.checkCancellation()
        self.recording = .finalized(recording, contents)
        duration = contents.duration
        if let error = captureError ?? providerError {
            failWithRecording(error)
        } else if live {
            startReplay(recording, connect: connect)
        } else if let transcribe = input.transcribe {
            guard duration > 0, duration >= input.minimumFileDuration else {
                finishSuccessfully("")
                return
            }
            setDeadline("Recorded transcription timed out.", after: Self.recordedTimeout)
            do {
                let text = try await transcribe(contents.uploadURL)
                deliver(text)
            } catch { providerFailed(error) }
        }
    }

    private func capture(
        _ audio: AsyncThrowingStream<Data, Error>, in recording: WaveRecording, maxFileBytes: Int?,
        connect: @escaping @MainActor () async throws -> any TranscriptionSession
    ) async throws {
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
            try await recording.append(chunk, live: live)
            if live { startReplay(recording, connect: connect) }
        }
        if phase == .capturing {
            throw SourcedFailure(
                "Microphone", DictationError("The microphone stopped unexpectedly."))
        }
    }

    func expectFinal() {
        guard phase == .capturing else { return }
        phase = .draining
    }

    private func deliver(_ text: String) {
        guard phase != .closed, providerError == nil else { return }
        if text.allSatisfy(\.isWhitespace), case .finalized(_, let contents) = recording,
            contents.containsSignal
        {
            providerFailed(DictationError.noSpeech)
            return
        }
        finishSuccessfully(text)
    }

    private func finishSuccessfully(_ text: String) {
        cancel()
        update(.final(text))
    }

    func cancel() {
        guard phase != .closed else { return }
        phase = .closed
        recording = .none
        writer?.cancel()
        stopProvider()
    }

    private func stopProvider() {
        deadline?.cancel()
        reader?.cancel()
        replay?.cancel()
        session?.cancel()
        session = nil
    }

    private func providerFailed(_ error: Error) {
        guard phase != .closed, providerError == nil else { return }
        providerError = error
        stopProvider()
        failWithRecording(error)
    }

    private func failWithRecording(_ error: Error) {
        switch recording {
        case .capturing: return
        case .finalized(let file, let contents) where contents.duration > 0:
            onUnrecognized(file.url, contents.duration, error)
        default: break
        }
        fail(error)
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
            guard !Task.isCancelled else { return }
            trace.record(
                phase == .capturing ? "provider.connectionTimeout" : "provider.finalTimeout")
            providerFailed(DictationError(message))
        }
    }

    func wait() async {
        await writer?.value
        await replay?.value
        await reader?.value
    }
}

extension TranscriptionRun {
    static func retranscribe(
        file: URL, connect: @escaping @MainActor () async throws -> any TranscriptionSession
    ) async throws -> String {
        try Task.checkCancellation()
        let result = AsyncThrowingStream<String, Error>.makeStream()
        let run = TranscriptionRun { update in
            switch update {
            case .preview: break
            case .failure(let error): result.continuation.finish(throwing: error)
            case .final(let text):
                result.continuation.yield(text)
                result.continuation.finish()
            }
        }
        run.phase = .draining
        run.recording = .none
        run.writer = Task {
            do {
                let reader = try SavedPCMReader(url: file)
                try await run.stream(connect: connect) { session in
                    while let pcm = try await reader.nextChunk() {
                        try await run.send(pcm, to: session)
                    }
                }
            } catch { run.fail(error) }
        }
        defer { run.cancel() }
        var iterator = result.stream.makeAsyncIterator()
        guard let text = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return text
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
                    // The writer installs the finalized file before a provider can deliver a final.
                    await self.writer?.value
                }
            } catch { providerFailed(error) }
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
        guard phase != .closed, !Task.isCancelled else {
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
                    providerFailed(URLError(.timedOut))
                    return
                }
            }
        }
    }

    private func receive(from connection: any TranscriptionSession) {
        reader = Task {
            do {
                for try await event in connection.events {
                    guard phase != .closed, providerError == nil else {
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
                providerFailed(error)
            }
        }
    }
}
