import AVFoundation
import os

@MainActor
protocol MicrophoneInput: AnyObject {
    var meter: MicrophoneMeter { get }
    func start(sampleRate: Double) throws
        -> AsyncThrowingStream<Data, Error>
    func stop()
}

@MainActor
final class MicrophoneCapture: MicrophoneInput {
    let meter = MicrophoneMeter()
    private let engine = AVAudioEngine()
    private var output: AsyncThrowingStream<Data, Error>.Continuation?
    private var interruption: NSObjectProtocol?

    func start(sampleRate: Double) throws
        -> AsyncThrowingStream<Data, Error>
    {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw DictationError("Allow microphone access in Settings.")
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(192))
        let encoder = try PCMEncoder(
            input: format, sampleRate: sampleRate, output: continuation, meter: meter)
        output = continuation
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in
            encoder.append(buffer)
        }
        interruption = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { _ in
            continuation.finish(
                throwing: SourcedFailure(
                    "Microphone", DictationError("The microphone configuration changed.")))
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
        meter.finish()
        self.output = nil
    }
}

// One converter per tap. Only the serial audio callback calls append.
final class PCMEncoder: @unchecked Sendable {
    let converter: AVAudioConverter
    let output: AsyncThrowingStream<Data, Error>.Continuation

    let meter: MicrophoneMeter
    private var frameCount = 0
    private var sumOfSquares = 0.0

    init(
        input: AVAudioFormat, sampleRate: Double,
        output: AsyncThrowingStream<Data, Error>.Continuation, meter: MicrophoneMeter
    ) throws {
        guard input.channelCount > 0, input.sampleRate > 0,
            let target = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: sampleRate,
                channels: 1, interleaved: true),
            let converter = AVAudioConverter(from: input, to: target)
        else { throw DictationError("No compatible microphone is available.") }
        self.meter = meter
        self.converter = converter
        self.output = output
        converter.primeMethod = .none
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let target = converter.outputFormat
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
        guard let result = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            output.finish(
                throwing: SourcedFailure("Microphone", DictationError("Audio conversion failed.")))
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
            let cause: Error =
                error.map { $0 as Error } ?? DictationError("Audio conversion failed.")
            output.finish(throwing: SourcedFailure("Microphone", cause))
            return
        }
        let count = Int(result.frameLength)
        guard count > 0, let samples = result.int16ChannelData?.pointee else { return }
        for sample in UnsafeBufferPointer(start: samples, count: count) {
            let value = Double(sample) / 32768
            sumOfSquares += value * value
        }
        frameCount += count
        if Double(frameCount) >= target.sampleRate / 20 {
            meter.publish(meanSquare: sumOfSquares / Double(frameCount))
            frameCount = 0
            sumOfSquares = 0
        }
        if case .dropped = output.yield(Data(bytes: samples, count: count * 2)) {
            output.finish(
                throwing: SourcedFailure(
                    "Microphone", DictationError("The audio connection could not keep up.")))
        }
    }
}

final class MicrophoneMeter: Sendable {
    private let channel = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
    // Bluetooth microphones such as AirPods send exact zeros while their link switches to
    // headset mode, so speech in that moment never reaches the recording.
    private let sound = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let heard = OSAllocatedUnfairLock(initialState: false)
    var levels: AsyncStream<Double> { channel.stream }
    var hasSound: Bool { heard.withLock { $0 } }

    /// Returns once the microphone delivers its first non-zero audio, or when capture ends.
    /// Only one task may wait at a time.
    func waitForSound() async {
        for await _ in sound.stream { return }
    }

    func publish(meanSquare: Double) {
        let first =
            meanSquare > 0
            && heard.withLock { heard in
                defer { heard = true }
                return !heard
            }
        if first {
            sound.continuation.yield()
            sound.continuation.finish()
        }
        let decibels = 10 * log10(max(meanSquare, 1e-10))
        channel.continuation.yield(min(1, max(0, (decibels + 54) / 45)))
    }

    func finish() {
        channel.continuation.finish()
        sound.continuation.finish()
    }
}
