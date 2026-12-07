import Foundation

/// Preserve the subsystem where a local operation failed as its error passes through the provider pipeline.
struct SourcedFailure: LocalizedError {
    let source: StaticString
    let cause: Error
    var errorDescription: String? { cause.localizedDescription }

    init(_ source: StaticString, _ cause: Error) {
        self.source = source
        self.cause = cause
    }

    static func tracking<T>(_ source: StaticString, _ work: () throws -> T) throws -> T {
        do { return try work() } catch { throw SourcedFailure(source, error) }
    }
}
