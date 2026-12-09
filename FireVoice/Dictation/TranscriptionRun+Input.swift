import Foundation

extension TranscriptionRun {
    struct Input {
        let sampleRate: Double
        let maxFileBytes: Int?
        let minimumFileDuration: TimeInterval
        /// When set, a long recording is uploaded in parts while it continues.
        let segments: SegmentPolicy?
        let transcribe: SegmentUploads.Transcribe?

        static func live(sampleRate: Double) -> Self {
            Self(
                sampleRate: sampleRate, maxFileBytes: nil, minimumFileDuration: 0, segments: nil,
                transcribe: nil)
        }

        static func recorded(
            sampleRate: Double, maxFileBytes: Int? = nil, minimumFileDuration: TimeInterval = 0,
            transcribe: @escaping @MainActor (URL) async throws -> String
        ) -> Self {
            Self(
                sampleRate: sampleRate, maxFileBytes: maxFileBytes,
                minimumFileDuration: minimumFileDuration, segments: nil,
                transcribe: { file, _ in try await transcribe(file) })
        }

        /// The closure also receives the end of the text before the part, when it is known.
        static func recorded(
            sampleRate: Double, maxFileBytes: Int? = nil, minimumFileDuration: TimeInterval = 0,
            segments: SegmentPolicy?, transcribe: @escaping SegmentUploads.Transcribe
        ) -> Self {
            Self(
                sampleRate: sampleRate, maxFileBytes: maxFileBytes,
                minimumFileDuration: minimumFileDuration, segments: segments,
                transcribe: transcribe)
        }
    }
}
