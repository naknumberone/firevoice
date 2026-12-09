import AVFoundation
import Testing

@testable import FireVoice

/// A long recording is split at pauses so its earlier parts can be transcribed during dictation.
struct UploadSegmentTests {
    private let rate = 16_000
    private let policy = SegmentPolicy(
        minimum: 1, pause: 0.3, relaxedAfter: 3, relaxedPause: 0.2, confirmation: 0.5)

    @Test func partEndsAtAPauseOnlyOnceItIsLongEnough() {
        let policy = SegmentPolicy.standard
        #expect(!policy.endsPart(after: 14.9, pause: 2))
        #expect(!policy.endsPart(after: 15, pause: 0.49))
        #expect(policy.endsPart(after: 15, pause: 0.5))
        #expect(!policy.endsPart(after: 29.9, pause: 0.4))
        #expect(policy.endsPart(after: 30, pause: 0.3))
        #expect(!policy.endsPart(after: 120, pause: 0.29))
    }

    // Pauses are measured in 32 ms frames of 512 samples. In these recordings the first pause
    // is the 24 frames after sample 24 064, and a part ends in the middle of its pause.
    @Test(arguments: [514, 8_192, 100_000])
    func longSpeechSplitsInTheMiddleOfThePause(step: Int) {
        let input = tone(1.5) + silence(0.8) + tone(1.5)
        let cut = (24_064 + 12 * 512) * 2
        #expect(parts(of: input, step: step) == [input[..<cut], input[cut...]])
    }

    @Test(arguments: [(0.5, 0.8), (1.5, 0.15)])
    func shortPartOrShortPauseKeepsOneFile(spoken: Double, pause: Double) {
        let input = tone(spoken) + silence(pause) + tone(1.5)
        #expect(parts(of: input) == [input])
    }

    @Test func longPartSplitsAtAShorterPause() {
        // The pause holds seven whole quiet frames after sample 51 200.
        let input = tone(3.2) + silence(0.25) + tone(1)
        let cut = (51_200 + 7 * 512 / 2) * 2
        #expect(parts(of: input) == [input[..<cut], input[cut...]])
    }

    @Test func pauseBeforeTheKeyIsReleasedOpensNoPart() {
        let tail = [Int16(-11), 0, 7].withUnsafeBytes { Data($0) }
        let input = tone(1.5) + silence(0.8) + tail
        #expect(parts(of: input) == [input])
    }

    @Test func briefSoundAfterThePauseOpensNoPart() {
        let input = tone(1.5) + silence(0.8) + tone(0.1) + silence(0.3)
        #expect(parts(of: input) == [input])
    }

    // A built-in microphone at arm's length: the room is only 20 dB quieter than the voice,
    // and the recording starts with the room before the first word.
    @Test func pauseIsFoundInARoomOnlyTwentyDecibelsQuieterThanTheVoice() {
        let voice = tone(1.5, level: 400)
        let input = hiss(0.5, level: 50) + voice + hiss(0.8, level: 50) + voice
        // The pause is the 24 frames after sample 32 256.
        let cut = (32_256 + 12 * 512) * 2
        #expect(parts(of: input) == [input[..<cut], input[cut...]])
    }

    @Test(arguments: [0, 1_100])
    func pauseIsAudioNearTheRoomNoiseEvenOnAMicrophoneWithDCOffset(offset: Int16) {
        let room = hiss(0.8, level: 20)
        // No room was heard before the first word, so the pause is recognised five frames
        // late: 19 quiet frames after sample 26 624.
        let cut = (26_624 + 19 * 512 / 2) * 2
        let quiet = shifted(tone(1.5) + room + tone(1.5), by: offset)
        #expect(parts(of: quiet) == [quiet[..<cut], quiet[cut...]])
        // Talk over the pause, a third as loud as the speech, is not a pause.
        let busy = shifted(tone(1.5) + tone(0.8, level: 4_000) + tone(1.5), by: offset)
        #expect(parts(of: busy) == [busy])
    }

    @Test func summaryCountsThePausesByLength() {
        var splitter = PartSplitter(sampleRate: Double(rate), policy: policy)
        // Pauses of 24, 7 and 11 whole frames: 768 ms, 224 ms and 352 ms.
        let input = tone(1.5) + silence(0.8) + tone(1.5) + silence(0.25) + tone(1.5) + silence(0.4)
        _ = splitter.process(input)
        _ = splitter.finish(Data())
        #expect(
            splitter.summary.text
                == "upload.split frames=185 quiet=42 from200=1 from300=1 from500=1 longestMs=768 parts=2"
        )
    }

    @Test func recordingClosesAPartWhileItContinuesAndEndsWithTheTail() async throws {
        let recording = try WaveRecording(sampleRate: Double(rate))
        defer { withExtendedLifetime(recording) {} }
        await recording.prepareFileUpload(segments: policy)
        var closed: [URL] = []
        for piece in [tone(1.5), silence(0.8), tone(1.5)] {
            closed += try await recording.append(piece)
        }
        try #require(closed.count == 1)
        let contents = try await recording.finish()
        #expect(!contents.isWhole)
        #expect(contents.duration == 3.8)
        #expect(contents.summary?.text.hasPrefix("upload.split frames=") == true)
        #expect(contents.summary?.text.hasSuffix(" parts=2") == true)
        let first = try AVAudioFile(forReading: closed[0])
        let tail = try AVAudioFile(forReading: contents.uploadURL)
        #expect(first.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
        // Each part takes half of the pause. The AAC container may add a final padded packet.
        #expect(abs(Double(first.length) / Double(rate) - 1.89) < 0.2)
        #expect(abs(Double(tail.length) / Double(rate) - 1.91) < 0.2)
    }

    @Test func recordingWithoutALongEnoughPartStaysOneWholeFile() async throws {
        let recording = try WaveRecording(sampleRate: Double(rate))
        defer { withExtendedLifetime(recording) {} }
        await recording.prepareFileUpload(segments: policy)
        var closed: [URL] = []
        for piece in [tone(0.5), silence(0.8), tone(1.5)] {
            closed += try await recording.append(piece)
        }
        let contents = try await recording.finish()
        #expect(closed.isEmpty)
        #expect(contents.isWhole)
        let upload = try AVAudioFile(forReading: contents.uploadURL)
        #expect(abs(Double(upload.length) / Double(rate) - 2.8) < 0.2)
    }

    private func parts(of input: Data, step: Int = 514) -> [Data] {
        var splitter = PartSplitter(sampleRate: Double(rate), policy: policy)
        var parts = [Data()]
        for start in stride(from: 0, to: input.count, by: step) {
            let audio = Data(splitter.process(input[start..<min(start + step, input.count)]))
            var from = 0
            for cut in splitter.cuts {
                parts[parts.count - 1].append(audio[from..<cut])
                parts.append(Data())
                from = cut
            }
            parts[parts.count - 1].append(audio[from...])
        }
        parts[parts.count - 1].append(splitter.finish(Data()))
        return parts
    }

    private func tone(_ seconds: Double, level: Double = 12_000) -> Data {
        (0..<Int(seconds * Double(rate))).map {
            Int16(level * sin(2 * Double.pi * 440 * Double($0) / Double(rate)))
        }.withUnsafeBytes { Data($0) }
    }

    private func silence(_ seconds: Double) -> Data {
        Data(count: Int(seconds * Double(rate)) * 2)
    }

    private func hiss(_ seconds: Double, level: Int) -> Data {
        var random: UInt32 = 123_456
        return (0..<Int(seconds * Double(rate))).map { _ in
            random = 1_664_525 &* random &+ 1_013_904_223
            return Int16(Int(random >> 16) % (2 * level + 1) - level)
        }.withUnsafeBytes { Data($0) }
    }

    private func shifted(_ audio: Data, by offset: Int16) -> Data {
        audio.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }.map { $0 + offset }
            .withUnsafeBytes { Data($0) }
    }
}
