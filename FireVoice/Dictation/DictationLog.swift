import Foundation
import OSLog

/// Public diagnostics accept app-authored text, numeric status codes and flags.
/// A transcript, server reply, URL or arbitrary Swift String cannot be interpolated.
struct DiagnosticMessage: ExpressibleByStringInterpolation, Sendable {
    let text: String

    init(stringLiteral value: StaticString) { text = value.description }
    init(stringInterpolation: StringInterpolation) { text = stringInterpolation.text }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var text = ""

        init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity)
        }

        mutating func appendLiteral(_ value: StaticString) { text += value.description }
        mutating func appendInterpolation(_ value: StaticString) { text += value.description }
        mutating func appendInterpolation(_ value: DiagnosticMessage) { text += value.text }
        mutating func appendInterpolation<T: FixedWidthInteger>(_ value: T) {
            text += String(value)
        }
        mutating func appendInterpolation(_ value: Bool) { text += String(value) }
    }
}

struct DictationTrace: Sendable {
    static let standard = DictationTrace(category: "dictation")
    static let app = DictationTrace(category: "app")
    static let errors = DictationTrace(category: "errors")

    private let enabled: @Sendable (OSLogType) -> Bool
    private let emit: @Sendable (OSLogType, DiagnosticMessage, UUID?) -> Void
    private var session: UUID?

    private init(category: String) {
        let logger: Logger =
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            ? Logger(subsystem: "local.firevoice.FireVoice", category: category) : .disabled
        self.init(
            enabled: { logger.isEnabled(type: $0) },
            emit: { level, event, session in
                if let session {
                    logger.log(
                        level: level,
                        "session=\(session.uuidString, privacy: .public) \(event.text, privacy: .public)"
                    )
                } else {
                    logger.log(level: level, "\(event.text, privacy: .public)")
                }
            })
    }

    init(
        enabled: @escaping @Sendable (OSLogType) -> Bool = { _ in true },
        emit: @escaping @Sendable (OSLogType, DiagnosticMessage, UUID?) -> Void
    ) {
        self.enabled = enabled
        self.emit = emit
    }

    func forSession(_ id: UUID?) -> Self {
        var trace = self
        trace.session = id
        return trace
    }

    func record(_ event: @autoclosure () -> DiagnosticMessage, level: OSLogType = .debug) {
        guard enabled(level) else { return }
        emit(level, event(), session)
    }
}
