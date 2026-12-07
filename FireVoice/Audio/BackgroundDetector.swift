import AVFoundation
import Accelerate
import CoreML

/// One model per process, with independent recurrent state for each recording.
final class SpeechModel: @unchecked Sendable {
    static let shared: SpeechModel = {
        let store = SpeechModel()
        DispatchQueue.global(qos: .utility).async {
            guard let loaded = try? load() else { return }
            store.lock.withLock { store.model = loaded }
        }
        return store
    }()

    private let lock = NSLock()
    private var model: MLModel?

    init(model: MLModel? = nil) { self.model = model }

    static func load() throws -> MLModel {
        guard let bundle = Bundle.main.url(forResource: "VoiceActivity", withExtension: "bundle")
        else { throw CocoaError(.fileNoSuchFile) }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        return try MLModel(
            contentsOf: bundle.appendingPathComponent("SileroVAD.mlmodelc"), configuration: config)
    }

    func predict(_ input: MLFeatureProvider) -> MLFeatureProvider? {
        // Keep the frame if another recording is using Core ML or the first load is still running.
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return try? model?.prediction(from: input)
    }
}

/// Silero v6.2.1 consumes 256 ms of 16 kHz audio plus 64 preceding samples.
final class BackgroundDetector {
    private let model: SpeechModel
    private let converter: AVAudioConverter
    private let source: AVAudioPCMBuffer
    private let resampled: AVAudioPCMBuffer
    private let input: MLMultiArray
    private let zeroState: MLMultiArray
    private var hidden: MLMultiArray?
    private var cell: MLMultiArray?
    private static let context = 64
    private static let samples = 4096

    init?(sampleRate: Double, model: SpeechModel) {
        self.model = model
        guard
            let pcm = AVAudioFormat(
                commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1,
                interleaved: true),
            let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
            let converter = AVAudioConverter(from: pcm, to: target),
            let source = AVAudioPCMBuffer(
                pcmFormat: pcm, frameCapacity: UInt32((sampleRate * 0.256).rounded())),
            let resampled = AVAudioPCMBuffer(
                pcmFormat: target, frameCapacity: UInt32(Self.samples)),
            let input = try? MLMultiArray(shape: [1, 4160], dataType: .float32),
            let zeroState = try? MLMultiArray(shape: [1, 128], dataType: .float32)
        else { return nil }
        self.converter = converter
        self.source = source
        self.resampled = resampled
        self.input = input
        self.zeroState = zeroState
        converter.primeMethod = .none
        zeroState.dataPointer.initializeMemory(as: Float.self, repeating: 0, count: 128)
    }

    func isBackground(_ block: Data) -> Bool {
        guard block.count == Int(source.frameCapacity) * 2,
            let buffer = source.int16ChannelData?.pointee,
            let floats = resampled.floatChannelData?.pointee
        else { return false }
        source.frameLength = source.frameCapacity
        block.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer, count: block.count))
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: resampled, error: &error) { [source] _, flag in
            flag.pointee = supplied ? .noDataNow : .haveData
            if supplied { return nil }
            supplied = true
            return source
        }
        guard status != .error, resampled.frameLength == Self.samples else {
            hidden = nil
            cell = nil
            return false
        }

        let audio = input.dataPointer.assumingMemoryBound(to: Float.self)
        if hidden == nil {
            audio.update(repeating: 0, count: Self.context)
        } else {
            audio.update(from: audio + Self.samples, count: Self.context)
        }
        // A microphone's DC offset can dwarf quiet speech. Center only the analysis copy.
        let count = vDSP_Length(Self.samples)
        var mean: Float = 0
        vDSP_meanv(floats, 1, &mean, count)
        var shift = -mean
        vDSP_vsadd(floats, 1, &shift, floats, 1, count)
        var peak: Float = 0
        vDSP_maxmgv(floats, 1, &peak, count)
        // Digital silence is certain. Keep prominent audio without running the network.
        if (peak == 0 && mean == 0) || peak >= 0.125 {
            hidden = nil
            cell = nil
            return peak == 0 && !block.contains(where: { $0 != 0 })
        }
        // Only amplify the analysis copy. Restore enough level for faint words without clipping.
        var gain: Float = min(256, max(1, 0.03 / max(peak, 0.0001)))
        vDSP_vsmul(floats, 1, &gain, audio + Self.context, 1, count)
        return modelPredictsBackground()
    }

    private func modelPredictsBackground() -> Bool {
        guard
            let features = try? MLDictionaryFeatureProvider(dictionary: [
                "audio_input": input, "hidden_state": hidden ?? zeroState,
                "cell_state": cell ?? zeroState
            ]), let result = model.predict(features),
            let score = result.featureValue(for: "vad_output")?.multiArrayValue,
            let nextHidden = result.featureValue(for: "new_hidden_state")?.multiArrayValue,
            let nextCell = result.featureValue(for: "new_cell_state")?.multiArrayValue
        else {
            hidden = nil
            cell = nil
            return false
        }
        hidden = nextHidden
        cell = nextCell
        // This export combines eight 32 ms speech scores into one probability.
        return score[0].floatValue < 0.2
    }
}
