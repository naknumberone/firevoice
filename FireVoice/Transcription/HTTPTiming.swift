import Foundation

/// Where one HTTP request spent its time, in milliseconds.
struct HTTPTiming: Sendable {
    /// Set around a provider call to receive the timing of each request it makes.
    @TaskLocal static var report: (@Sendable (HTTPTiming) -> Void)?

    private let reused: Bool
    private let bytes: Int64
    private let connect: Int
    private let send: Int
    private let wait: Int
    private let receive: Int

    /// Each pair is the start and the end of a phase. A reused connection has no connect phase.
    init(
        reused: Bool, bytes: Int64, connect: (Date?, Date?), request: (Date?, Date?),
        response: (Date?, Date?)
    ) {
        self.reused = reused
        self.bytes = bytes
        self.connect = Self.milliseconds(from: connect.0, to: connect.1)
        send = Self.milliseconds(from: request.0, to: request.1)
        wait = Self.milliseconds(from: request.1, to: response.0)
        receive = Self.milliseconds(from: response.0, to: response.1)
    }

    init(_ transaction: URLSessionTaskTransactionMetrics) {
        self.init(
            reused: transaction.isReusedConnection,
            bytes: transaction.countOfRequestBodyBytesSent,
            connect: (
                transaction.domainLookupStartDate ?? transaction.connectStartDate,
                transaction.connectEndDate
            ),
            request: (transaction.requestStartDate, transaction.requestEndDate),
            response: (transaction.responseStartDate, transaction.responseEndDate))
    }

    var event: DiagnosticMessage {
        let phases: DiagnosticMessage =
            "connectMs=\(connect) sendMs=\(send) waitMs=\(wait) receiveMs=\(receive)"
        return "http.metrics reused=\(reused) \(phases) bytes=\(bytes)"
    }

    private static func milliseconds(from start: Date?, to end: Date?) -> Int {
        guard let start, let end else { return 0 }
        return max(0, Int((end.timeIntervalSince(start) * 1000).rounded()))
    }
}

/// Passes the timing of one URLSession task to the dictation that started it.
final class HTTPTimingCollector: NSObject, URLSessionTaskDelegate {
    private let report: @Sendable (HTTPTiming) -> Void

    init(_ report: @escaping @Sendable (HTTPTiming) -> Void) { self.report = report }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        if let last = metrics.transactionMetrics.last { report(HTTPTiming(last)) }
    }
}

extension DictationTrace {
    /// The trace of the dictation whose recorded upload is running in this task.
    @TaskLocal static var upload: DictationTrace?

    /// Records how long the provider took to return the transcript of a recorded file,
    /// and the timing of each request it made on the way.
    @MainActor
    func timingUpload(
        of file: URL, _ upload: @MainActor () async throws -> String
    ) async rethrows -> String {
        let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        record("upload.started bytes=\(bytes)")
        let began = ContinuousClock.now
        defer { record("upload.finished ms=\((ContinuousClock.now - began).milliseconds)") }
        return try await Self.$upload.withValue(self) {
            try await HTTPTiming.$report.withValue({ record($0.event) }, operation: upload)
        }
    }
}
