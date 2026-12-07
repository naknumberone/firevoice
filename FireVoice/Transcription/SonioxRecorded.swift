import Foundation

extension SonioxProvider {
    func transcribe(file: URL, key: String, options: TranscriptionOptions) async throws -> String {
        let api = SonioxRecorded(key: key, http: http, cleanup: cleanup, waitToPoll: waitToPoll)
        return try await api.transcribe(file: file, options: options)
    }
}

private struct SonioxRecorded: Sendable {
    let key: String
    let http: TranscriptionHTTP
    let cleanup: SonioxCleanup
    let waitToPoll: @Sendable (Duration) async throws -> Void

    private struct Resource: Decodable {
        let id: UUID
    }

    private struct Job: Decodable {
        let status: String
        let errorMessage: String?
    }

    func transcribe(file: URL, options: TranscriptionOptions) async throws -> String {
        try Task.checkCancellation()
        let upload = try request("files", method: "POST")
        let operation = UUID()
        defer { Task { await cleanup.finish(operation: operation, key: key, http: http) } }
        let reference = operation.uuidString.lowercased()
        let fileID = try await submit(.file, operation: operation) {
            try await http.upload(
                file, fields: [("client_reference_id", reference)], request: upload
            ) {
                try await cleanup.begin(
                    operation: operation, key: key, sessionID: options.sessionID)
            }
        }
        try Task.checkCancellation()
        var create = try request("transcriptions", method: "POST")
        create.setValue("application/json", forHTTPHeaderField: "Content-Type")
        create.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "stt-async-v6", "file_id": fileID.uuidString.lowercased(),
            "client_reference_id": reference, "language_hints": options.languages,
            "context": ["terms": options.terms]
        ])
        try await cleanup.prepareJob(for: operation)
        let id = try await submit(.job, operation: operation) { try await http.send(create) }
        return try await transcript(for: id.uuidString.lowercased())
    }

    private func submit(_ kind: SonioxResource, operation: UUID, send: () async throws -> Data)
        async throws -> UUID
    {
        do {
            let data = try await send()
            let id = try JSONDecoder().decode(Resource.self, from: data).id
            await cleanup.resolve(kind, id: id, for: operation)
            return id
        } catch let error as TranscriptionHTTP.Failure {
            if (400..<500).contains(error.status), error.status != 408 {
                // A rejected request created no resource. A lost or undecodable reply is ambiguous.
                await cleanup.resolve(kind, id: nil, for: operation)
            }
            throw error
        }
    }

    private func transcript(for id: String) async throws -> String {
        let path = "transcriptions/" + id
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var delay = 1
        while true {
            try Task.checkCancellation()
            let data = try await http.send(request(path))
            let job = try decoder.decode(Job.self, from: data)
            switch job.status {
            case "completed":
                let result = try await http.send(request(path + "/transcript"))
                return try decoder.decode(RecordedTranscript.self, from: result).text
            case "error", "failed":
                throw DictationError(
                    job.errorMessage ?? "Soniox could not transcribe the recording.",
                    historyMessage: "Soniox could not transcribe the recording.")
            case "queued", "processing", "downloading", "transcribing":
                try await waitToPoll(.seconds(delay))
                delay = min(delay + 1, 5)
            default:
                throw DictationError("Soniox returned an unknown transcription status.")
            }
        }
    }

    private func request(_ path: String, method: String = "GET") throws -> URLRequest {
        try TranscriptionHTTP.request("https://api.soniox.com/v1/" + path, key: key, method: method)
    }
}
