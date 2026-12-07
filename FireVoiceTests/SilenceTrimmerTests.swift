import Foundation
import Testing

@testable import FireVoice

struct SilenceTrimmerTests {
    private let sampleRate = 16_000

    @Test func preservesQuietSpeechShortPausesAndTheLastPartialFrame() {
        let quietSpeech = pcm(samples: (0..<32_000).map { Int16(($0 % 80) - 40) })
        let loud = frame(12_000)
        let shortPause = Data(count: sampleRate * 2 * 3 / 2)
        let input = quietSpeech + loud + shortPause + pcm(samples: [12, -9, 4])
        #expect(filtered(input) == input)
    }

    @Test func keepsTheOriginalEdgesOfLongPausesIncludingAtEndOfRecording() {
        let loud = frame(12_000)
        let quiet = (0..<110).map { frame(Int16($0 % 70)) }
        let pause = quiet.reduce(into: Data()) { $0.append($1) }
        let edges = (quiet.prefix(12) + quiet.suffix(13)).reduce(into: Data()) { $0.append($1) }
        let tail = pcm(samples: [-11, 0, 7])
        let input = loud + pause + loud + pause + tail
        #expect(filtered(input) == loud + edges + loud + edges + tail)
    }

    private func filtered(_ input: Data) -> Data {
        var trimmer = SilenceTrimmer(sampleRate: Double(sampleRate))
        var result = Data()
        // Microphone callbacks need not coincide with analysis-frame boundaries.
        for start in stride(from: 0, to: input.count, by: 514) {
            result.append(trimmer.process(input[start..<min(start + 514, input.count)]))
        }
        result.append(trimmer.finish())
        return result
    }

    private func frame(_ value: Int16) -> Data {
        pcm(samples: Array(repeating: value, count: sampleRate / 50))
    }

    private func pcm(samples: [Int16]) -> Data {
        samples.withUnsafeBytes { Data($0) }
    }
}
