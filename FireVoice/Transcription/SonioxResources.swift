import Foundation

enum SonioxResource: String, Codable, Sendable {
    case file = "files"
    case job = "transcriptions"

    var description: StaticString { self == .file ? "file" : "transcription" }
}

struct SonioxResources: Sendable {
    struct NotVisible: Error {}
    let key: String
    let http: TranscriptionHTTP
    let delays: [Duration]

    private struct Resource: Decodable {
        let id: UUID
        let clientReferenceId: String?
    }

    private struct Page: Decodable {
        let files: [Resource]?
        let transcriptions: [Resource]?
        let nextPageCursor: String?
    }

    func discover(_ kind: SonioxResource, reference: UUID, expired: Bool) async throws -> [UUID] {
        try await retry {
            let ids = try await matching(kind, reference: reference.uuidString.lowercased())
            guard !ids.isEmpty || expired else { throw NotVisible() }
            return ids
        }
    }

    private func matching(_ kind: SonioxResource, reference: String) async throws -> [UUID] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var ids: Set<UUID> = []
        var cursor: String?
        var visited: Set<String> = []
        repeat {
            var endpoint = "https://api.soniox.com/v1/" + kind.rawValue
            if let cursor {
                guard visited.insert(cursor).inserted,
                    let encoded = cursor.addingPercentEncoding(
                        withAllowedCharacters: .alphanumerics)
                else { throw URLError(.cannotParseResponse) }
                endpoint += "?cursor=" + encoded
            }
            let request = try TranscriptionHTTP.request(endpoint, key: key, method: "GET")
            let page = try await decoder.decode(Page.self, from: http.send(request))
            guard let resources = kind == .file ? page.files : page.transcriptions else {
                throw URLError(.cannotParseResponse)
            }
            for item in resources where item.clientReferenceId == reference { ids.insert(item.id) }
            cursor = page.nextPageCursor
        } while cursor != nil
        return Array(ids)
    }

    func delete(_ kind: SonioxResource, id: UUID) async throws {
        let endpoint =
            "https://api.soniox.com/v1/" + kind.rawValue + "/" + id.uuidString.lowercased()
        let request = try TranscriptionHTTP.request(endpoint, key: key, method: "DELETE")
        try await retry {
            do {
                _ = try await http.send(request)
            } catch let failure as TranscriptionHTTP.Failure where failure.status == 404 {
                return
            }
        }
    }

    private func retry<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        var backoff = delays.makeIterator()
        while true {
            do { return try await operation() } catch {
                guard isTransient(error), let delay = backoff.next() else { throw error }
                try await Task.sleep(for: delay)
            }
        }
    }

    private func isTransient(_ error: Error) -> Bool {
        if let failure = error as? TranscriptionHTTP.Failure {
            return [408, 409, 429].contains(failure.status) || (500...599).contains(failure.status)
        }
        if let error = error as? URLError {
            return error.code != .cancelled && error.code != .cannotParseResponse
        }
        return error is NotVisible
    }
}
