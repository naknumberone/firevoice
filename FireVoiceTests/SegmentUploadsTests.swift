import Foundation
import Testing

@testable import FireVoice

@MainActor
struct SegmentUploadsTests {
    private let first = URL(fileURLWithPath: "/tmp/first.m4a")
    private let second = URL(fileURLWithPath: "/tmp/second.m4a")
    private let tail = URL(fileURLWithPath: "/tmp/tail.m4a")

    @Test func partsAreJoinedInSpokenOrderWhateverOrderTheRepliesArrive() async throws {
        let server = FixtureServer(
            texts: [first: " Первая часть. ", second: "Вторая\n", tail: "хвост"])
        server.hold(first)
        // A failed expectation must not leave the first reply held, or the test never ends.
        defer { server.release(first) }
        let uploads = SegmentUploads(transcribe: server.transcribe)
        uploads.add(first)
        uploads.add(second)
        try await waitFor { server.finished == [second] }
        let text = Task { try await uploads.finish(with: tail, whole: false) }
        try await waitFor { server.finished == [second, tail] }
        server.release(first)
        #expect(try await text.value == "Первая часть. Вторая хвост")
    }

    @Test func eachPartContinuesFromTheEndOfThePreviousText() async throws {
        let long = String(repeating: "слово ", count: 60) + "конец первой части."
        let server = FixtureServer(texts: [first: long, second: "Вторая.", tail: "Хвост."])
        let uploads = SegmentUploads(transcribe: server.transcribe)
        uploads.add(first)
        try await waitFor { server.finished == [first] }
        uploads.add(second)
        _ = try await uploads.finish(with: tail, whole: false)
        #expect(server.contexts[first] == .some(nil))
        #expect(server.contexts[second] == .some(String(long.suffix(200))))
    }

    @Test func nextPartDoesNotWaitForAnUnfinishedPreviousOne() async throws {
        let server = FixtureServer(texts: [first: "Первая.", second: "Вторая.", tail: "Хвост."])
        server.hold(first)
        defer { server.release(first) }
        let uploads = SegmentUploads(transcribe: server.transcribe)
        uploads.add(first)
        uploads.add(second)
        try await waitFor { server.finished == [second] }
        #expect(server.contexts[second] == .some(nil))
        server.release(first)
        #expect(try await uploads.finish(with: tail, whole: false) == "Первая. Вторая. Хвост.")
    }

    @Test(arguments: [1, 2])
    func failedPartIsRetriedOnceBeforeTheDictationFails(failures: Int) async throws {
        let server = FixtureServer(texts: [first: "Первая.", tail: "Хвост."])
        server.failures[first] = failures
        let uploads = SegmentUploads(transcribe: server.transcribe)
        uploads.add(first)
        if failures == 1 {
            #expect(try await uploads.finish(with: tail, whole: false) == "Первая. Хвост.")
        } else {
            await #expect(throws: URLError.self) {
                try await uploads.finish(with: tail, whole: false)
            }
        }
        #expect(server.requests.filter { $0 == first }.count == 2)
    }

    @Test func wholeRecordingReplacesThePartsAndIsSentExactlyAsToday() async throws {
        let server = FixtureServer(texts: [first: "Первая.", tail: " целиком "])
        server.hold(first)
        let uploads = SegmentUploads(transcribe: server.transcribe)
        uploads.add(first)
        try await waitFor { server.requests == [first] }
        #expect(try await uploads.finish(with: tail, whole: true) == " целиком ")
        #expect(server.cancelled == [first])
        #expect(server.contexts[tail] == .some(nil))
    }

    @Test func failedWholeRecordingIsNotSentTwice() async throws {
        let server = FixtureServer(texts: [tail: "целиком"])
        server.failures[tail] = 1
        let uploads = SegmentUploads(transcribe: server.transcribe)
        await #expect(throws: URLError.self) { try await uploads.finish(with: tail, whole: true) }
        #expect(server.requests == [tail])
    }

    @Test func cancellingStopsEveryRequestWithoutARetry() async throws {
        let server = FixtureServer(texts: [first: "Первая.", second: "Вторая."])
        server.hold(first)
        server.hold(second)
        let uploads = SegmentUploads(transcribe: server.transcribe)
        uploads.add(first)
        uploads.add(second)
        try await waitFor { server.requests == [first, second] }
        uploads.cancel()
        try await waitFor { Set(server.cancelled) == [first, second] }
        #expect(server.requests == [first, second])
    }
}

@MainActor
private final class FixtureServer {
    private let texts: [URL: String]
    private var gates: [URL: AsyncStream<Void>.Continuation] = [:]
    private var waits: [URL: AsyncStream<Void>] = [:]
    var failures: [URL: Int] = [:]
    private(set) var requests: [URL] = []
    private(set) var finished: [URL] = []
    private(set) var cancelled: [URL] = []
    private(set) var contexts: [URL: String?] = [:]

    init(texts: [URL: String]) { self.texts = texts }

    func hold(_ file: URL) {
        let gate = AsyncStream<Void>.makeStream()
        gates[file] = gate.continuation
        waits[file] = gate.stream
    }

    func release(_ file: URL) { gates[file]?.finish() }

    var transcribe: SegmentUploads.Transcribe {
        { file, context in
            self.requests.append(file)
            self.contexts[file] = context
            if let wait = self.waits[file] { for await _ in wait {} }
            if Task.isCancelled {
                self.cancelled.append(file)
                throw CancellationError()
            }
            if let left = self.failures[file], left > 0 {
                self.failures[file] = left - 1
                throw URLError(.networkConnectionLost)
            }
            self.finished.append(file)
            return self.texts[file] ?? ""
        }
    }
}
