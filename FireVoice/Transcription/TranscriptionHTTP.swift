import Foundation

struct TranscriptionHTTP: Sendable {
    var perform: @Sendable (URLRequest, URL?) async throws -> (Data, URLResponse)

    static let shared = Self { [session = URLSession(configuration: .ephemeral)] request, file in
        let timing = HTTPTiming.report.map(HTTPTimingCollector.init)
        if let file {
            return try await session.upload(for: request, fromFile: file, delegate: timing)
        }
        return try await session.data(for: request, delegate: timing)
    }

    struct Failure: LocalizedError {
        let status: Int
        let errorDescription: String?
    }

    static func request(_ endpoint: String, key: String, method: String) throws -> URLRequest {
        guard let url = URL(string: endpoint) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        return request
    }

    func send(_ request: URLRequest) async throws -> Data {
        try await Self.checked(perform(request, nil))
    }

    func upload(
        _ file: URL, fields: [(String, String)], request: URLRequest,
        beforeSend: (@Sendable () async throws -> Void)? = nil
    ) async throws -> Data {
        let boundary = UUID().uuidString
        let manager = FileManager.default
        let body = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard
            manager.createFile(
                atPath: body.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        defer { try? manager.removeItem(at: body) }
        let output = try FileHandle(forWritingTo: body)
        do {
            func write(_ value: String) throws { try output.write(contentsOf: Data(value.utf8)) }
            for (name, value) in fields {
                try write(
                    "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
                )
            }
            let isAAC = file.pathExtension.lowercased() == "m4a"
            let filename = isAAC ? "dictation.m4a" : "dictation.wav"
            let contentType = isAAC ? "audio/mp4" : "audio/wav"
            try write(
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\n"
            )
            try write("Content-Type: \(contentType)\r\n\r\n")
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 128 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
            }
            try write("\r\n--\(boundary)--\r\n")
            try output.close()
        } catch {
            try? output.close()
            throw error
        }
        var request = request
        request.setValue(
            "multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        try Task.checkCancellation()
        try await beforeSend?()
        return try await Self.checked(perform(request, body))
    }

    private static func checked(_ result: (Data, URLResponse)) throws -> Data {
        guard let response = result.1 as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200..<300).contains(response.statusCode) else {
            let json = (try? JSONSerialization.jsonObject(with: result.0)) as? [String: Any]
            let message =
                (json?["error"] as? [String: Any])?["message"] as? String ?? json?["message"]
                as? String
            throw Failure(
                status: response.statusCode,
                errorDescription: message
                    ?? "Transcription service returned HTTP \(response.statusCode).")
        }
        return result.0
    }
}

struct RecordedTranscript: Decodable {
    let text: String
}
