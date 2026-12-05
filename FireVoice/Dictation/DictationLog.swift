import Foundation
import OSLog

struct DictationTrace: Sendable {
    private static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/FireVoice/dictation.log")
    static let standard = DictationTrace(
        log:
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
            ? DictationLog(url: defaultURL) : nil)
    let log: DictationLog?
    var session: UUID?

    func record(_ event: String) {
        log?.append(session.map { "session=" + $0.uuidString + " " + event } ?? event)
    }
}

final class DictationLog: Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "local.firevoice.dictation-log", qos: .utility)
    private let maxBytes: Int

    init(url: URL, maxBytes: Int = 1024 * 1024) {
        self.url = url
        self.maxBytes = maxBytes
    }

    func append(_ event: String) {
        let line =
            Date.now.ISO8601Format(
                .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(
                    separator: .omitted))
            + " pid=" + String(ProcessInfo.processInfo.processIdentifier) + " " + event + "\n"
        queue.async { [self] in
            do {
                let files = FileManager.default
                try files.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                    size >= maxBytes
                {
                    let backup = url.appendingPathExtension("1")
                    if files.fileExists(atPath: backup.path) { try files.removeItem(at: backup) }
                    try files.moveItem(at: url, to: backup)
                }
                let descriptor = Darwin.open(
                    url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
                guard descriptor >= 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                try file.write(contentsOf: Data(line.utf8))
            } catch {
                Logger(subsystem: "local.firevoice.FireVoice", category: "diagnostics")
                    .error("Could not write dictation.log, error code \((error as NSError).code)")
            }
        }
    }

    func flush() { queue.sync {} }
}
