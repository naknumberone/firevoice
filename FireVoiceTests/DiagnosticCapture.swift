import Foundation
import OSLog
import os

@testable import FireVoice

final class DiagnosticCapture: Sendable {
    struct Entry {
        let level: OSLogType
        let text: String
        let session: UUID?
    }

    private let storage = OSAllocatedUnfairLock(initialState: [Entry]())
    var entries: [Entry] { storage.withLock { $0 } }

    var trace: DictationTrace {
        DictationTrace { level, message, session in
            self.storage.withLock {
                $0.append(Entry(level: level, text: message.text, session: session))
            }
        }
    }
}
