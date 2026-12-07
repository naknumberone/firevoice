import AVFoundation
import Testing

@testable import FireVoice

struct AudioEncodingTests {
    @Test(arguments: [16_000.0, 24_000.0])
    func finishedWAVDecodesToTheRecordedSamples(sampleRate: Double) async throws {
        let recording = try WaveRecording(sampleRate: sampleRate)
        defer { withExtendedLifetime(recording) {} }
        try await recording.append(Data([0x00, 0x80, 0xFF, 0xFF]))
        try await recording.append(Data([0x00, 0x00, 0x34, 0x12, 0xFF, 0x7F]))
        let contents = try await recording.finish()
        #expect(contents.duration == 5 / sampleRate)

        let file = try AVAudioFile(
            forReading: recording.url, commonFormat: .pcmFormatInt16, interleaved: true)
        #expect(file.fileFormat.commonFormat == .pcmFormatInt16)
        #expect(file.fileFormat.sampleRate == sampleRate)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.length == 5)
        let buffer = try #require(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8))
        try file.read(into: buffer)
        try #require(buffer.frameLength == 5)
        let samples = try #require(buffer.int16ChannelData?.pointee)
        #expect(
            Array(UnsafeBufferPointer(start: samples, count: 5)) == [-32768, -1, 0, 0x1234, 32767])
    }

    @Test(arguments: [16_000, 24_000])
    func longPauseIsShortenedOnlyInTheUpload(sampleRate: Int) async throws {
        let recording = try WaveRecording(sampleRate: Double(sampleRate))
        defer { withExtendedLifetime(recording) {} }
        await recording.prepareFileUpload()
        let speech = (0..<sampleRate).map {
            Int16(8_000 * sin(2 * Double.pi * 440 * Double($0) / Double(sampleRate)))
        }.withUnsafeBytes { Data($0) }
        try await recording.append(speech)
        try await recording.append(Data(count: 3 * sampleRate * 2))
        try await recording.append(speech)
        let contents = try await recording.finish()
        let upload = try AVAudioFile(forReading: contents.uploadURL)
        let recovery = try AVAudioFile(forReading: recording.url)
        // The AAC container may include a final padded packet.
        #expect(abs(Double(upload.length) / Double(sampleRate) - 2.5) < 0.2)
        #expect(recovery.length == Int64(sampleRate * 5))
        #expect(contents.duration == 5)
    }

    @Test(arguments: [16_000, 24_000])
    func microphoneConvertsStereoFloatToMonoLittleEndianInt16(sampleRate: Int) async throws {
        let input = try stereoBuffer()
        let output = AsyncThrowingStream<Data, Error>.makeStream()
        let encoder = try PCMEncoder(
            input: input.format, sampleRate: Double(sampleRate), output: output.continuation,
            meter: MicrophoneMeter())
        let format = encoder.converter.outputFormat
        #expect(format.sampleRate == Double(sampleRate))
        #expect(format.commonFormat == .pcmFormatInt16)
        #expect(format.channelCount == 1)
        encoder.append(input)
        output.continuation.finish()
        var iterator = output.stream.makeAsyncIterator()
        let bytes = try #require(try await iterator.next())
        // 20 ms of stereo input should produce 20 ms of mono Int16 samples.
        try #require(bytes.count == sampleRate / 50 * 2)
        // Away from the resampler's leading edge, 0.25 full scale is 0x2000.
        let middle = bytes.count / 2
        let sample = Int(bytes[middle]) | (Int(bytes[middle + 1]) << 8)
        #expect(abs(sample - 8192) <= 1)
        #expect(try await iterator.next() == nil)
    }

    @Test func microphoneReportsTheSourceOfDroppedAudio() async throws {
        let input = try stereoBuffer()
        let output = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(1))
        let encoder = try PCMEncoder(
            input: input.format, sampleRate: 16_000, output: output.continuation,
            meter: MicrophoneMeter())
        encoder.append(input)
        encoder.append(input)
        output.continuation.finish()
        var iterator = output.stream.makeAsyncIterator()
        _ = try #require(try await iterator.next())
        do {
            _ = try await iterator.next()
            Issue.record("Dropping microphone samples ended the stream without an error")
        } catch let failure as SourcedFailure {
            #expect(failure.source.description == "Microphone")
            #expect(failure.cause is DictationError)
        }
    }

    private func stereoBuffer() throws -> AVAudioPCMBuffer {
        let format = try #require(
            AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
        buffer.frameLength = buffer.frameCapacity
        let channels = try #require(buffer.floatChannelData)
        for channel in 0..<2 {
            channels[channel].update(repeating: 0.25, count: Int(buffer.frameLength))
        }
        return buffer
    }
}
