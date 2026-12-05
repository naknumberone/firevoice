import AVFoundation

@MainActor
protocol MicrophoneInput: AnyObject {
    func start(sampleRate: Double, level: @escaping @Sendable (Double) -> Void) throws
        -> AsyncThrowingStream<Data, Error>
    func stop()
}

@MainActor
final class MicrophoneCapture: MicrophoneInput {
    private let engine = AVAudioEngine()
    private var output: AsyncThrowingStream<Data, Error>.Continuation?
    private var interruption: NSObjectProtocol?

    func start(sampleRate: Double, level: @escaping @Sendable (Double) -> Void) throws
        -> AsyncThrowingStream<Data, Error>
    {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw DictationError("Allow microphone access in Dictation settings.")
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0,
            let target = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: sampleRate,
                channels: 1, interleaved: true),
            let converter = AVAudioConverter(from: format, to: target)
        else { throw DictationError("No compatible microphone is available.") }
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(192))
        let encoder = PCMEncoder(converter: converter, output: continuation, level: level)
        output = continuation
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in
            encoder.append(buffer)
        }
        interruption = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            continuation.finish(throwing: DictationError("The microphone configuration changed."))
        }
        do {
            try engine.start()
            return stream
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        guard let output else { return }
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        interruption = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        output.finish()
        self.output = nil
    }
}

// One converter per tap. Only the serial audio callback calls append.
private final class PCMEncoder: @unchecked Sendable {
    let converter: AVAudioConverter
    let output: AsyncThrowingStream<Data, Error>.Continuation
    let level: @Sendable (Double) -> Void
    private var meterFrames = 0

    init(
        converter: AVAudioConverter, output: AsyncThrowingStream<Data, Error>.Continuation,
        level: @escaping @Sendable (Double) -> Void
    ) {
        self.converter = converter
        self.output = output
        self.level = level
        converter.primeMethod = .none
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let target = converter.outputFormat
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
        guard let result = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            output.finish(throwing: DictationError("Audio conversion failed."))
            return
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: result, error: &error) { _, flag in
            if supplied {
                flag.pointee = .noDataNow
                return nil
            }
            supplied = true
            flag.pointee = .haveData
            return buffer
        }
        if status == .error {
            output.finish(throwing: error ?? DictationError("Audio conversion failed.") as NSError)
            return
        }
        let count = Int(result.frameLength)
        guard count > 0, let samples = result.int16ChannelData?.pointee else { return }
        meterFrames += count
        if meterFrames >= Int(target.sampleRate / 12) {
            meterFrames = 0
            let peak = UnsafeBufferPointer(start: samples, count: count).reduce(0) {
                max($0, abs(Int($1)))
            }
            level(min(1, Double(peak) / 16000))
        }
        if case .dropped = output.yield(Data(bytes: samples, count: count * 2)) {
            output.finish(throwing: DictationError("The audio connection could not keep up."))
        }
    }
}
