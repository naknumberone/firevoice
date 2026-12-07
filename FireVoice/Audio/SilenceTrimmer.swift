import Foundation

/// Only removes audio from the upload. The recovery WAV retains every sample.
struct SilenceTrimmer {
    private let detector: BackgroundDetector?
    private let blockBytes: Int
    private let maxPauseBytes: Int
    private let edgeBytes: Int
    private var block = Data()
    private var pauseBytes = 0
    private var held = Data()

    init(sampleRate: Double, model: SpeechModel = .shared) {
        detector = BackgroundDetector(sampleRate: sampleRate, model: model)
        blockBytes = Int((sampleRate * 0.256).rounded()) * 2
        maxPauseBytes = Int(sampleRate * 1.5) * 2
        edgeBytes = Int(sampleRate * 0.25) * 2
    }

    mutating func process(_ pcm: Data) -> Data {
        var output = Data()
        var index = pcm.startIndex
        while index < pcm.endIndex {
            let count = min(blockBytes - block.count, pcm.endIndex - index)
            block.append(pcm[index..<(index + count)])
            index += count
            guard block.count == blockBytes else { continue }
            if detector?.isBackground(block) == true {
                appendPause(block, to: &output)
            } else {
                preserveSignal(block, in: &output)
            }
            block.removeAll(keepingCapacity: true)
        }
        return output
    }

    mutating func finish() -> Data {
        var output = Data()
        // The last partial block may contain the end of a word. Finalization needs no inference.
        preserveSignal(block, in: &output)
        flushPause(into: &output)
        block.removeAll()
        return output
    }

    private mutating func preserveSignal(_ pcm: Data, in output: inout Data) {
        // Even a speech-positive (or unclassified) block can start or end in digital silence.
        guard let first = pcm.firstIndex(where: { $0 != 0 }),
            let last = pcm.lastIndex(where: { $0 != 0 })
        else {
            appendPause(pcm, to: &output)
            return
        }
        let start = first - (first - pcm.startIndex) % 2
        let end = last - (last - pcm.startIndex) % 2 + 2
        appendPause(pcm[..<start], to: &output)
        flushPause(into: &output)
        output.append(pcm[start..<end])
        appendPause(pcm[end...], to: &output)
    }

    private mutating func appendPause(_ pcm: Data, to output: inout Data) {
        let leading = min(pcm.count, max(0, edgeBytes - pauseBytes))
        output.append(pcm.prefix(leading))
        held.append(pcm.dropFirst(leading))
        pauseBytes += pcm.count
        if pauseBytes > maxPauseBytes && held.count > edgeBytes {
            held = Data(held.suffix(edgeBytes))
        }
    }

    private mutating func flushPause(into output: inout Data) {
        output.append(held)
        held.removeAll(keepingCapacity: true)
        pauseBytes = 0
    }
}
