import AVFoundation
import Testing

@testable import FireVoice

struct SilenceTrimmerTests {
    private let sampleRate = 16_000

    @Test func unavailableModelPreservesNonzeroAudioShortPausesAndTheLastSample() {
        let signal = pcm(samples: (0..<32_000).map { Int16(($0 % 80) - 40) })
        let loud = pcm(samples: [12_000])
        let shortPause = Data(count: sampleRate * 2 * 3 / 2)
        let input = signal + loud + shortPause + pcm(samples: [12, -9, 4])
        #expect(filtered(input, rate: sampleRate, model: SpeechModel()) == input)
    }

    @Test(arguments: [16_000, 24_000])
    func preservesQuietWordsAfterAClickAndShortensRoomNoise(rate: Int) throws {
        let model = SpeechModel(model: try SpeechModel.load())
        let word = pcm(samples: try quietPhrase(rate: rate, level: 160))
        let click = pcm(samples: [.max])
        var random: UInt32 = 123456
        let noise = pcm(
            samples: (0..<(rate * 5)).map { _ in
                random = 1_664_525 &* random &+ 1_013_904_223
                return Int16(Int(random >> 16) % 359 - 179)
            })
        let input = click + word + noise + word
        let upload = filtered(input, rate: rate, model: model)
        // The entire phrase between its first and last nonzero samples must survive both times.
        let first = try #require(word.firstIndex(where: { $0 != 0 }))
        let last = try #require(word.lastIndex(where: { $0 != 0 }))
        let voiced = word[first...last]
        let one = try #require(upload.range(of: voiced))
        #expect(upload.range(of: voiced, in: one.upperBound..<upload.endIndex) != nil)
        // Allow uncertain windows near the words while requiring at least half the noise to be removed.
        #expect(input.count - upload.count >= noise.count / 2)
    }

    @Test(arguments: [16_000, 24_000])
    func preservesQuietWordsOnAMicrophoneWithDCOffset(rate: Int) throws {
        let model = SpeechModel(model: try SpeechModel.load())
        let phrase = try quietPhrase(rate: rate, level: 100)
        let start = try #require(phrase.firstIndex(where: { $0 != 0 }))
        let end = try #require(phrase.lastIndex(where: { $0 != 0 }))
        let offset: Int16 = 1100
        let room = pcm(samples: Array(repeating: offset, count: 3 * rate))
        let word = pcm(samples: phrase.map { $0 + offset })
        let input = room + word + room
        let upload = filtered(input, rate: rate, model: model)

        #expect(upload.range(of: pcm(samples: phrase[start...end].map { $0 + offset })) != nil)
        #expect(input.count - upload.count >= room.count)
    }

    @Test func keepsBothSidesOfLongPausesAndFlushesThePartialFrameAtTheEnd() {
        let speech = pcm(samples: Array(repeating: 12_000, count: sampleRate / 50))
        let pause = Data(count: sampleRate * 4)
        let retained = Data(count: sampleRate)
        let tail = pcm(samples: [-11, 0, 7])
        let input = pause + speech + pause + speech + pause + tail
        #expect(
            filtered(input, rate: sampleRate, model: SpeechModel()) == retained + speech + retained
                + speech + retained + tail)
    }

    private func filtered(_ input: Data, rate: Int, model: SpeechModel) -> Data {
        var trimmer = SilenceTrimmer(sampleRate: Double(rate), model: model)
        var result = Data()
        for start in stride(from: 0, to: input.count, by: 514) {
            result.append(trimmer.process(input[start..<min(start + 514, input.count)]))
        }
        result.append(trimmer.finish())
        return result
    }

    // Synthetic Russian speech: “Марина, перенеси встречу на половину третьего.”
    private func quietPhrase(rate: Int, level: Int) throws -> [Int16] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "Fixtures/marina-8khz.wav")
        let file = try AVAudioFile(
            forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try #require(
            AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = Array(
            UnsafeBufferPointer(
                start: try #require(buffer.int16ChannelData?.pointee),
                count: Int(buffer.frameLength)))
        let peak = try #require(samples.map { abs(Int($0)) }.max())
        return samples.flatMap { sample in
            Array(repeating: Int16(Int(sample) * level / peak), count: rate / 8_000)
        }
    }

    private func pcm(samples: [Int16]) -> Data {
        samples.withUnsafeBytes { Data($0) }
    }
}
