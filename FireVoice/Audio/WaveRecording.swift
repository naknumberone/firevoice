import Foundation

/// Mono signed 16-bit PCM, the format delivered by MicrophoneInput.
actor WaveRecording {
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

    func append(_ pcm: Data) throws {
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
        changes.continuation.yield(())
    }

    func finish() throws -> Bool {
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
        return byteCount > 0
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
