import AudioToolbox
import Foundation

/// Incremental AAC-LC writer. The recording actor serializes access to the encoder.
final class AACRecording {
    private let directory: URL
    private let url: URL
    private var file: ExtAudioFileRef?
    private var silenceTrimmer: SilenceTrimmer

    init(sampleRate: Double) throws {
        silenceTrimmer = SilenceTrimmer(sampleRate: sampleRate)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        self.directory = directory
        url = directory.appendingPathComponent("dictation.m4a")

        var aac = AudioStreamBasicDescription()
        aac.mSampleRate = sampleRate
        aac.mFormatID = kAudioFormatMPEG4AAC
        aac.mChannelsPerFrame = 1
        var size = UInt32(MemoryLayout.size(ofValue: aac))
        try Self.check(AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &aac))
        try Self.check(
            ExtAudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, &aac, nil, 0, &file))

        guard let file else { throw CocoaError(.fileWriteUnknown) }
        try Self.configure(file, sampleRate: sampleRate)
    }

    private static func configure(_ file: ExtAudioFileRef, sampleRate: Double) throws {
        var pcm = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
            mBitsPerChannel: 16, mReserved: 0)
        try Self.check(
            ExtAudioFileSetProperty(
                file, kExtAudioFileProperty_ClientDataFormat,
                UInt32(MemoryLayout.size(ofValue: pcm)), &pcm))

        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout.size(ofValue: converter))
        try Self.check(
            ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter))
        guard let converter else { throw CocoaError(.fileWriteUnknown) }
        var bitRate: UInt32 = 32_000
        try Self.check(
            AudioConverterSetProperty(
                converter, kAudioConverterEncodeBitRate,
                UInt32(MemoryLayout.size(ofValue: bitRate)), &bitRate))
        // A null configuration synchronizes the file format with the updated converter.
        var config: Unmanaged<CFArray>?
        try Self.check(
            ExtAudioFileSetProperty(
                file, kExtAudioFileProperty_ConverterConfig,
                UInt32(MemoryLayout.size(ofValue: config)), &config))
    }

    deinit {
        if let file { ExtAudioFileDispose(file) }
        try? FileManager.default.removeItem(at: directory)
    }

    func append(_ pcm: Data) throws {
        try write(silenceTrimmer.process(pcm))
    }

    private func write(_ pcm: Data) throws {
        guard let file, !pcm.isEmpty else { return }
        try pcm.withUnsafeBytes { bytes in
            var buffer = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(bytes.count),
                    mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)))
            try Self.check(ExtAudioFileWrite(file, UInt32(bytes.count / 2), &buffer))
        }
    }

    func finish() throws -> URL {
        if let file {
            try write(silenceTrimmer.finish())
            self.file = nil
            try Self.check(ExtAudioFileDispose(file))
        }
        return url
    }

    private static func check(_ status: OSStatus) throws {
        if status != noErr { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
