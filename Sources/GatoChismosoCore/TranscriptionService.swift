import Foundation

public struct TimedWord: Equatable {
    public let text: String
    public let start: TimeInterval
    public let speaker: String
    public let type: String

    public init(text: String, start: TimeInterval, speaker: String, type: String = "word") {
        self.text = text
        self.start = start
        self.speaker = speaker
        self.type = type
    }
}

public struct SpeakerSegment: Equatable {
    public let text: String
    public let start: TimeInterval
    public let speaker: String

    public init(text: String, start: TimeInterval, speaker: String) {
        self.text = text
        self.start = start
        self.speaker = speaker
    }
}

public enum TranscriptFormatter {
    public static func turns(words: [TimedWord]) -> String {
        var turns: [SpeakerSegment] = []
        var current: SpeakerSegment?

        for word in words where word.type != "audio_event" {
            if current?.speaker != word.speaker {
                if let current { turns.append(current) }
                current = SpeakerSegment(text: word.text, start: word.start, speaker: word.speaker)
            } else if let active = current {
                current = SpeakerSegment(
                    text: active.text + word.text,
                    start: active.start,
                    speaker: active.speaker
                )
            }
        }
        if let current { turns.append(current) }
        return format(segments: turns)
    }

    public static func format(segments: [SpeakerSegment]) -> String {
        var labels: [String: String] = [:]
        for segment in segments where labels[segment.speaker] == nil {
            labels[segment.speaker] = "Speaker \(labels.count + 1)"
        }
        return segments.map { segment in
            "[\(timestamp(segment.start))] \(labels[segment.speaker] ?? segment.speaker): \(segment.text.trimmingCharacters(in: .whitespacesAndNewlines))"
        }.joined(separator: "\n\n")
    }

    public static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}

public enum TranscriptionService {
    private struct ScribeResponse: Decodable {
        struct Word: Decodable {
            let text: String
            let start: Double?
            let type: String
            let speakerID: String?

            enum CodingKeys: String, CodingKey {
                case text, start, type
                case speakerID = "speaker_id"
            }
        }

        let languageCode: String?
        let languageProbability: Double?
        let text: String
        let words: [Word]?

        enum CodingKeys: String, CodingKey {
            case text, words
            case languageCode = "language_code"
            case languageProbability = "language_probability"
        }
    }

    private struct OpenAIResponse: Decodable {
        struct Segment: Decodable {
            let text: String
            let start: Double
            let speaker: String
        }

        let text: String
        let segments: [Segment]?
    }

    public static func transcribe(
        audioURL: URL,
        paths: RecordingPaths,
        provider: TranscriptionProvider,
        apiKey: String,
        language: String?,
        expectedSpeakers: Int?
    ) async throws -> URL? {
        switch provider {
        case .none:
            return nil
        case .elevenLabs:
            return try await transcribeWithElevenLabs(
                audioURL: audioURL,
                paths: paths,
                apiKey: apiKey,
                language: language,
                expectedSpeakers: expectedSpeakers
            )
        case .openAI:
            return try await transcribeWithOpenAI(
                audioURL: audioURL,
                paths: paths,
                apiKey: apiKey,
                language: language
            )
        }
    }

    public static func verifyAPIKey(_ apiKey: String, provider: TranscriptionProvider) async throws {
        guard provider != .none else { return }
        let url: URL
        var request: URLRequest
        switch provider {
        case .elevenLabs:
            url = URL(string: "https://api.elevenlabs.io/v1/user")!
            request = URLRequest(url: url)
            request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        case .openAI:
            url = URL(string: "https://api.openai.com/v1/models")!
            request = URLRequest(url: url)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        case .none:
            return
        }
        let (_, response) = try await data(for: request)
        guard (200..<300).contains(response.statusCode) else {
            throw GatoChismosoError.transcriptionFailed("La API key fue rechazada (HTTP \(response.statusCode)).")
        }
    }

    private static func transcribeWithElevenLabs(
        audioURL: URL,
        paths: RecordingPaths,
        apiKey: String,
        language: String?,
        expectedSpeakers: Int?
    ) async throws -> URL {
        var fields: [(String, String)] = [
            ("model_id", "scribe_v2"),
            ("diarize", "true"),
            ("tag_audio_events", "false"),
            ("timestamps_granularity", "word")
        ]
        if let language { fields.append(("language_code", language)) }
        if let expectedSpeakers { fields.append(("num_speakers", String(expectedSpeakers))) }

        let responseData = try await uploadMultipart(
            endpoint: URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!,
            headers: ["xi-api-key": apiKey],
            fields: fields,
            audioURL: audioURL
        )
        let response: ScribeResponse
        do {
            response = try JSONDecoder().decode(ScribeResponse.self, from: responseData)
        } catch {
            throw GatoChismosoError.transcriptionFailed("ElevenLabs devolvio una respuesta inesperada.")
        }

        let words = response.words?.map {
            TimedWord(
                text: $0.text,
                start: $0.start ?? 0,
                speaker: $0.speakerID ?? "speaker_0",
                type: $0.type
            )
        } ?? []
        let body = words.isEmpty ? response.text : TranscriptFormatter.turns(words: words)
        let speakerCount = Set(words.filter { $0.type != "audio_event" }.map(\.speaker)).count
        let probability = response.languageProbability.map { String(format: "%.2f", $0) } ?? "n/a"
        let header = """
        # \(paths.baseName)
        # Transcribed: \(Date().ISO8601Format()) | ElevenLabs Scribe (scribe_v2)
        # Language: \(response.languageCode ?? "auto") (p=\(probability)) | Speakers detected: \(max(1, speakerCount))


        """
        try (header + body + "\n").write(to: paths.transcriptTXT, atomically: true, encoding: .utf8)
        try responseData.write(to: paths.transcriptJSON, options: .atomic)
        return paths.transcriptTXT
    }

    private static func transcribeWithOpenAI(
        audioURL: URL,
        paths: RecordingPaths,
        apiKey: String,
        language: String?
    ) async throws -> URL {
        let size = (try? audioURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size < 25 * 1024 * 1024 else {
            throw GatoChismosoError.uploadTooLarge(
                "OpenAI acepta hasta 25 MB por archivo. Usa ElevenLabs para esta grabacion larga."
            )
        }

        var fields: [(String, String)] = [
            ("model", "gpt-4o-transcribe-diarize"),
            ("response_format", "diarized_json"),
            ("chunking_strategy", "auto")
        ]
        if let language { fields.append(("language", language)) }
        let responseData = try await uploadMultipart(
            endpoint: URL(string: "https://api.openai.com/v1/audio/transcriptions")!,
            headers: ["Authorization": "Bearer \(apiKey)"],
            fields: fields,
            audioURL: audioURL
        )
        let response: OpenAIResponse
        do {
            response = try JSONDecoder().decode(OpenAIResponse.self, from: responseData)
        } catch {
            throw GatoChismosoError.transcriptionFailed("OpenAI devolvio una respuesta inesperada.")
        }

        let segments = response.segments?.map {
            SpeakerSegment(text: $0.text, start: $0.start, speaker: $0.speaker)
        } ?? []
        let body = segments.isEmpty ? response.text : TranscriptFormatter.format(segments: segments)
        let header = """
        # \(paths.baseName)
        # Transcribed: \(Date().ISO8601Format()) | OpenAI (gpt-4o-transcribe-diarize)


        """
        try (header + body + "\n").write(to: paths.transcriptTXT, atomically: true, encoding: .utf8)
        try responseData.write(to: paths.transcriptJSON, options: .atomic)
        return paths.transcriptTXT
    }

    private static func uploadMultipart(
        endpoint: URL,
        headers: [String: String],
        fields: [(String, String)],
        audioURL: URL
    ) async throws -> Data {
        let boundary = "GatoChismoso-\(UUID().uuidString)"
        let multipartURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gato-upload-\(UUID().uuidString).multipart")
        FileManager.default.createFile(atPath: multipartURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: multipartURL)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: multipartURL)
        }

        for (name, value) in fields {
            try handle.write(contentsOf: Data("--\(boundary)\r\n".utf8))
            try handle.write(contentsOf: Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            try handle.write(contentsOf: Data("\(value)\r\n".utf8))
        }
        try handle.write(contentsOf: Data("--\(boundary)\r\n".utf8))
        try handle.write(contentsOf: Data(
            "Content-Disposition: form-data; name=\"file\"; filename=\"\(audioURL.lastPathComponent)\"\r\n".utf8
        ))
        try handle.write(contentsOf: Data("Content-Type: audio/mp4\r\n\r\n".utf8))
        let input = try FileHandle(forReadingFrom: audioURL)
        while true {
            let chunk = input.readData(ofLength: 1_048_576)
            if chunk.isEmpty { break }
            try handle.write(contentsOf: chunk)
        }
        try input.close()
        try handle.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        try handle.synchronize()
        try handle.close()

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 3_600
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let (data, response) = try await upload(request: request, fromFile: multipartURL)
        guard (200..<300).contains(response.statusCode) else {
            let message = apiErrorMessage(data: data) ?? "HTTP \(response.statusCode)"
            throw GatoChismosoError.transcriptionFailed(message)
        }
        return data
    }

    private static func apiErrorMessage(data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(data: data, encoding: .utf8)
        }
        if let detail = object["detail"] as? [String: Any], let message = detail["message"] as? String {
            return message
        }
        if let error = object["error"] as? [String: Any], let message = error["message"] as? String {
            return message
        }
        return object["message"] as? String
    }

    private static func upload(request: URLRequest, fromFile fileURL: URL) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3_600
        configuration.timeoutIntervalForResource = 3_600
        let session = URLSession(configuration: configuration)
        return try await withCheckedThrowingContinuation { continuation in
            session.uploadTask(with: request, fromFile: fileURL) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let response = response as? HTTPURLResponse else {
                    continuation.resume(throwing: GatoChismosoError.transcriptionFailed("La API no respondio."))
                    return
                }
                continuation.resume(returning: (data ?? Data(), response))
            }.resume()
        }
    }

    private static func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            URLSession.shared.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let response = response as? HTTPURLResponse else {
                    continuation.resume(throwing: GatoChismosoError.transcriptionFailed("La API no respondio."))
                    return
                }
                continuation.resume(returning: (data ?? Data(), response))
            }.resume()
        }
    }
}
