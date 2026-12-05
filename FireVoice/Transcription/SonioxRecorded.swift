import Foundation

extension SonioxProvider {
    func transcribe(file: URL, options: TranscriptionOptions) async throws -> String {
        let api = try await SonioxRecorded(key: apiKey(), http: http)
        return try await api.transcribe(file: file, options: options)
    }
}

private struct SonioxRecorded: Sendable {
    let key: String
    let http: TranscriptionHTTP

    private struct Resource: Decodable {
        let id: UUID
    }

    private struct Job: Decodable {
        let status: String
        let errorMessage: String?
    }

    func transcribe(file: URL, options: TranscriptionOptions) async throws -> String {
        let upload = try request("files", method: "POST")
        let data = try await http.upload(file, fields: [], request: upload)
        let fileID = try JSONDecoder().decode(Resource.self, from: data).id.uuidString.lowercased()
        var jobID: String?
        defer {
            let job = jobID
            Task { await remove(file: fileID, job: job) }
        }
        try Task.checkCancellation()
        var create = try request("transcriptions", method: "POST")
        create.setValue("application/json", forHTTPHeaderField: "Content-Type")
        create.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "stt-async-v6", "file_id": fileID, "language_hints": options.languages,
            "context": ["terms": options.terms]
        ])
        let submitted = try await http.send(create)
        let id = try JSONDecoder().decode(Resource.self, from: submitted).id.uuidString.lowercased()
        jobID = id
        return try await transcript(for: id)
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
                    job.errorMessage ?? "Soniox could not transcribe the recording.")
            case "queued", "processing", "downloading", "transcribing":
                try await Task.sleep(for: .seconds(delay))
                delay = min(delay + 1, 5)
            default:
                throw DictationError("Soniox returned an unknown transcription status.")
            }
        }
    }

    private func request(_ path: String, method: String = "GET") throws -> URLRequest {
        try TranscriptionHTTP.request("https://api.soniox.com/v1/" + path, key: key, method: method)
    }

    private func remove(file: String, job: String?) async {
        if let job {
            // Soniox refuses to delete a job while its transcription is processing.
            let deadline = ContinuousClock.now + .seconds(300)
            repeat {
                do {
                    _ = try await http.send(request("transcriptions/" + job, method: "DELETE"))
                    break
                } catch let error as TranscriptionHTTP.Failure where error.status == 409 {
                    try? await Task.sleep(for: .seconds(5))
                } catch { break }
            } while ContinuousClock.now < deadline
        }
        _ = try? await http.send(request("files/" + file, method: "DELETE"))
    }
}
