import AVFoundation

/// Mono signed 16-bit PCM, the format delivered by MicrophoneInput.
actor WaveRecording {
    struct Contents {
        let duration: TimeInterval
        let containsSignal: Bool
        let uploadURL: URL
    }

    private static let headerBytes = 44
    private static let bytesPerSample = MemoryLayout<Int16>.size

    static func fileBytes(forSampleCount count: Int) -> Int {
        headerBytes + count * bytesPerSample
    }

    static func pcmCapacity(forFileBytes limit: Int) -> Int {
        let payload = max(limit, headerBytes) - headerBytes
        return payload - payload % bytesPerSample
    }

    nonisolated let url: URL
    private let changes = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    nonisolated var updates: AsyncStream<Void> { changes.stream }
    private var reader: FileHandle?
    private let file: FileHandle
    private let sampleRate: UInt32
    private var byteCount: UInt32 = 0
    private var containsSignal = false
    private var aac: AACRecording?

    init(sampleRate: Double) throws {
        self.sampleRate = UInt32(sampleRate)
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
        let manager = FileManager.default
        guard
            manager.createFile(
                atPath: url.path, contents: Data(count: Self.headerBytes),
                attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        do {
            file = try FileHandle(forUpdating: url)
            try file.seek(toOffset: UInt64(Self.headerBytes))
        } catch {
            try? manager.removeItem(at: url)
            throw error
        }
    }

    deinit {
        try? file.close()
        try? FileManager.default.removeItem(at: url)
    }

    func prepareFileUpload() {
        aac = try? AACRecording(sampleRate: Double(sampleRate))
    }

    func append(_ pcm: Data, live: Bool = false) throws {
        guard pcm.count.isMultiple(of: Self.bytesPerSample),
            pcm.count <= Int(UInt32.max - 36 - byteCount)
        else {
            throw SourcedFailure(
                "Audio recording",
                DictationError(
                    "The recording exceeds the WAV format limit or contains incomplete audio."))
        }
        try SourcedFailure.tracking("Audio recording") { try file.write(contentsOf: pcm) }
        byteCount += UInt32(pcm.count)
        if !containsSignal { containsSignal = pcm.contains { $0 != 0 } }
        if live {
            aac = nil
        } else {
            // The lossless recovery file also serves as a fallback if the encoder fails.
            do { try aac?.append(pcm) } catch { aac = nil }
        }
        changes.continuation.yield(())
    }

    func finish() throws -> Contents {
        var header = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        append(byteCount + 36)
        header.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(sampleRate)
        append(sampleRate * UInt32(Self.bytesPerSample))
        append(UInt16(Self.bytesPerSample))
        append(UInt16(16))
        header.append(contentsOf: "data".utf8)
        append(byteCount)
        try SourcedFailure.tracking("Audio recording") {
            try file.seek(toOffset: 0)
            try file.write(contentsOf: header)
        }
        changes.continuation.finish()
        return Contents(
            duration: Double(byteCount) / Double(Self.bytesPerSample) / Double(sampleRate),
            containsSignal: containsSignal, uploadURL: finishUpload())
    }

    private func finishUpload() -> URL {
        guard let compressed = try? aac?.finish(),
            let bytes = try? compressed.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            bytes > 0, bytes < Self.headerBytes + Int(byteCount)
        else { return url }
        return compressed
    }

    func readPCM() throws -> Data? {
        try SourcedFailure.tracking("Audio recording") {
            if reader == nil {
                let handle = try FileHandle(forReadingFrom: url)
                try handle.seek(toOffset: UInt64(Self.headerBytes))
                reader = handle
            }
            return try reader?.read(upToCount: 32 * 1024)
        }
    }
}

/// Reads a finalized recovery file in the same mono Int16 format sent by the microphone.
actor SavedPCMReader {
    private let file: AVAudioFile
    private let buffer: AVAudioPCMBuffer

    init(url: URL) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
        guard file.processingFormat.channelCount == 1, file.length > 0,
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384)
        else { throw CocoaError(.fileReadCorruptFile) }
        self.buffer = buffer
    }

    func nextChunk() throws -> Data? {
        let remaining = file.length - file.framePosition
        guard remaining > 0 else { return nil }
        let count = AVAudioFrameCount(min(remaining, AVAudioFramePosition(buffer.frameCapacity)))
        try file.read(into: buffer, frameCount: count)
        guard buffer.frameLength == count, let samples = buffer.int16ChannelData?.pointee else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Data(bytes: samples, count: Int(count) * MemoryLayout<Int16>.size)
    }
}
