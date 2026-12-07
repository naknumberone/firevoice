import Foundation

/// Shortens sustained low-level PCM in the upload while retaining both edges of a pause.
struct SilenceTrimmer {
    // At 20 ms per frame, retain 240 ms before the cut and 260 ms after it.
    private static let leadingFrames = 12
    private static let trailingFrames = 13
    private static let pauseFrames = 75

    private let frameBytes: Int
    private var frame = Data()
    private var quietFrames = 0
    private var held: [Data] = []
    private var referencePeak = 0

    init(sampleRate: Double) {
        frameBytes = max(1, Int((sampleRate / 50).rounded())) * MemoryLayout<Int16>.size
    }

    mutating func process(_ pcm: Data) -> Data {
        var output = Data()
        var index = pcm.startIndex
        while index < pcm.endIndex {
            let count = min(frameBytes - frame.count, pcm.endIndex - index)
            frame.append(pcm[index..<(index + count)])
            index += count
            guard frame.count == frameBytes else { continue }

            if isQuiet(frame) {
                quietFrames += 1
                if quietFrames <= Self.leadingFrames {
                    output.append(frame)
                } else {
                    held.append(frame)
                    if quietFrames > Self.pauseFrames {
                        held.removeFirst(held.count - Self.trailingFrames)
                    }
                }
            } else {
                flushHeld(into: &output)
                output.append(frame)
            }
            frame.removeAll(keepingCapacity: true)
        }
        return output
    }

    mutating func finish() -> Data {
        var output = Data()
        flushHeld(into: &output)
        output.append(frame)
        frame.removeAll()
        return output
    }

    private mutating func flushHeld(into output: inout Data) {
        for quiet in held { output.append(quiet) }
        held.removeAll(keepingCapacity: true)
        quietFrames = 0
    }

    private mutating func isQuiet(_ pcm: Data) -> Bool {
        // Require both low RMS (at most -50 dBFS) and low peaks. On a quiet mic
        // lower the threshold further, relative to the strongest recent signal.
        let rmsLimit = min(104, max(4, referencePeak / 100))
        var peak = 0
        var energy = 0
        pcm.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count, by: 2) {
                let sample = Int(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                peak = max(peak, abs(sample))
                energy += sample * sample
            }
        }
        let quiet = peak <= 2 * rmsLimit && energy <= rmsLimit * rmsLimit * (pcm.count / 2)
        if !quiet {
            referencePeak = max(peak, referencePeak - max(1, referencePeak / 200))
        }
        return quiet
    }
}
