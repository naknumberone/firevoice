import Foundation

/// Transcribes the closed parts of a recording while the user is still speaking, then joins
/// their texts in the order of the speech.
@MainActor
final class SegmentUploads {
    typealias Transcribe = @MainActor (_ file: URL, _ context: String?) async throws -> String

    private let transcribe: Transcribe
    private var parts: [Task<String, Error>] = []
    private var texts: [Int: String] = [:]

    init(transcribe: @escaping Transcribe) { self.transcribe = transcribe }

    /// Starts transcribing a part that will not change any more.
    func add(_ file: URL) { add(file, attempts: 2) }

    /// Sends the last file and waits for every part. A whole recording replaces the parts sent
    /// so far and is sent once, as a recording without parts always was.
    func finish(with file: URL, whole: Bool) async throws -> String {
        if whole {
            cancel()
            parts.removeAll()
            texts.removeAll()
        }
        add(file, attempts: whole ? 1 : 2)
        var replies: [String] = []
        for part in parts { replies.append(try await part.value) }
        if replies.count == 1 { return replies[0] }
        return replies.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    func cancel() { for part in parts { part.cancel() } }

    private func add(_ file: URL, attempts: Int) {
        let index = parts.count
        parts.append(
            Task {
                // The end of the previous part tells the model where the sentence left off.
                // A part never waits for it.
                let context = self.texts[index - 1].map { String($0.suffix(200)) }
                var failure: Error = CancellationError()
                for _ in 0..<attempts {
                    do {
                        let text = try await self.transcribe(file, context)
                        self.texts[index] = text
                        return text
                    } catch {
                        try Task.checkCancellation()
                        failure = error
                    }
                }
                throw failure
            })
    }
}
