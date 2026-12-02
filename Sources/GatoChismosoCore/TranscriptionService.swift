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

public enum TranscriptionProgress: Equatable, Sendable {
    case preparing
    case uploading(fraction: Double)
    case waitingForServer(elapsed: TimeInterval)
    case finalizing
    case completed

    public var uploadFraction: Double? {
        guard case .uploading(let fraction) = self else { return nil }
        return fraction
    }

    public var serverWaitElapsed: TimeInterval? {
        guard case .waitingForServer(let elapsed) = self else { return nil }
        return elapsed
    }
}

public typealias TranscriptionProgressHandler = @Sendable (TranscriptionProgress) -> Void

public enum TranscriptFormatter {
    public static func turns(words: [TimedWord]) -> String {
        format(segments: grouped(words: words))
    }

    static func grouped(words: [TimedWord]) -> [SpeakerSegment] {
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
        return turns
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
    static let openAIUploadLimit = 25 * 1024 * 1024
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
        expectedSpeakers: Int?,
        progress: TranscriptionProgressHandler? = nil
    ) async throws -> URL? {
        guard provider != .none else { progress?(.preparing); progress?(.completed); return nil }
        if provider == .openAI,
           try IncrementalTranscript.byteCount(audioURL) >= openAIUploadLimit {
            return try await IncrementalTranscript.transcribeLargeFile(audioURL: audioURL, paths: paths,
                        provider: provider, apiKey: apiKey, language: language,
                        expectedSpeakers: expectedSpeakers, progress: progress)
        }
        let part = try await recognize(audioURL: audioURL, provider: provider, apiKey: apiKey,
                                       language: language, expectedSpeakers: expectedSpeakers, progress: progress)
        let body = part.segments.isEmpty ? part.text : TranscriptFormatter.format(segments: part.segments)
        let text = "# \(paths.conversationTitle ?? paths.baseName)\n" + part.header + "\n\n" + body + "\n"
        try commitTranscript(text: text, responseData: part.raw, paths: paths)
        progress?(.completed)
        return paths.transcriptTXT
    }

    struct Recognition {
        let text: String
        let segments: [SpeakerSegment]
        let header: String
        let raw: Data
    }

    static func recognize(audioURL: URL, provider: TranscriptionProvider, apiKey: String, language: String?,
                          expectedSpeakers: Int?, progress: TranscriptionProgressHandler?) async throws -> Recognition {
        progress?(.preparing)
        switch provider {
        case .none:
            throw GatoChismosoError.transcriptionFailed("Elige un proveedor en Ajustes.")
        case .elevenLabs:
            return try await transcribeWithElevenLabs(audioURL: audioURL, apiKey: apiKey, language: language,
                                                       expectedSpeakers: expectedSpeakers, progress: progress)
        case .openAI:
            return try await transcribeWithOpenAI(audioURL: audioURL, apiKey: apiKey, language: language,
                                                 progress: progress)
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
        apiKey: String,
        language: String?,
        expectedSpeakers: Int?,
        progress: TranscriptionProgressHandler?
    ) async throws -> Recognition {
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
            audioURL: audioURL,
            progress: progress
        )
        progress?(.finalizing)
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
        let speakerCount = Set(words.filter { $0.type != "audio_event" }.map(\.speaker)).count
        let probability = response.languageProbability.map { String(format: "%.2f", $0) } ?? "n/a"
        let header = """
        # Transcribed: \(Date().ISO8601Format()) | ElevenLabs Scribe (scribe_v2)
        # Language: \(response.languageCode ?? "auto") (p=\(probability)) | Speakers detected: \(max(1, speakerCount))
        """
        return Recognition(text: response.text, segments: TranscriptFormatter.grouped(words: words),
                           header: header, raw: responseData)
    }

    private static func transcribeWithOpenAI(
        audioURL: URL,
        apiKey: String,
        language: String?,
        progress: TranscriptionProgressHandler?
    ) async throws -> Recognition {
        let size = (try? audioURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size < openAIUploadLimit else {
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
            audioURL: audioURL,
            progress: progress
        )
        progress?(.finalizing)
        let response: OpenAIResponse
        do {
            response = try JSONDecoder().decode(OpenAIResponse.self, from: responseData)
        } catch {
            throw GatoChismosoError.transcriptionFailed("OpenAI devolvio una respuesta inesperada.")
        }

        let segments = response.segments?.map {
            SpeakerSegment(text: $0.text, start: $0.start, speaker: $0.speaker)
        } ?? []
        let header = """
        # Transcribed: \(Date().ISO8601Format()) | OpenAI (gpt-4o-transcribe-diarize)
        """
        return Recognition(text: response.text, segments: segments, header: header, raw: responseData)
    }

    /// Publica TXT y JSON como una sola transaccion logica. El TXT, que descubre
    /// el visor, se mueve al destino al final para que nunca anuncie un documento
    /// a medio escribir. Si falla un movimiento, restaura cualquier version previa.
    static func commitTranscript(
        text: String,
        responseData: Data,
        paths: RecordingPaths
    ) throws {
        try Task.checkCancellation()

        let fileManager = FileManager.default
        let directory = paths.transcriptsDirectory
        try FileProtection.ensurePrivateDirectory(at: directory)
        let identifier = UUID().uuidString
        let stagedTXT = directory.appendingPathComponent(".gato-transcript-\(identifier)-raw.txt")
        let stagedJSON = directory.appendingPathComponent(".gato-transcript-\(identifier).json")
        let backupJSON = directory.appendingPathComponent(".gato-transcript-\(identifier).backup")

        defer {
            for url in [stagedTXT, stagedJSON] {
                try? fileManager.removeItem(at: url)
            }
        }

        try FileProtection.write(responseData, to: stagedJSON)
        try FileProtection.write(text, to: stagedTXT)
        try Task.checkCancellation()

        func install(_ source: URL, at target: URL) throws {
            if fileManager.fileExists(atPath: target.path) {
                _ = try fileManager.replaceItemAt(target, withItemAt: source, options: [.usingNewMetadataOnly])
            } else {
                try fileManager.moveItem(at: source, to: target)
            }
        }

        // The visible names stay valid up to the atomic replacement. A hard link preserves the old
        // inode for rollback, without duplicating the full provider JSON for long conversations.
        var installedJSON = false
        do {
            if fileManager.fileExists(atPath: paths.transcriptJSON.path) {
                do { try fileManager.linkItem(at: paths.transcriptJSON, to: backupJSON) }
                catch { try fileManager.copyItem(at: paths.transcriptJSON, to: backupJSON) }
            }
            try install(stagedJSON, at: paths.transcriptJSON)
            installedJSON = true
            try install(stagedTXT, at: paths.transcriptTXT)
            try? fileManager.removeItem(at: backupJSON)
        } catch {
            if installedJSON {
                if fileManager.fileExists(atPath: backupJSON.path) {
                    // Leave the backup intact if restoring it fails.
                    try? install(backupJSON, at: paths.transcriptJSON)
                } else {
                    try? fileManager.removeItem(at: paths.transcriptJSON)
                }
            } else {
                try? fileManager.removeItem(at: backupJSON)
            }
            throw error
        }
    }

    private static func uploadMultipart(
        endpoint: URL,
        headers: [String: String],
        fields: [(String, String)],
        audioURL: URL,
        progress: TranscriptionProgressHandler?
    ) async throws -> Data {
        try Task.checkCancellation()
        let boundary = "GatoChismoso-\(UUID().uuidString)"
        let multipartURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("gato-upload-\(UUID().uuidString).multipart")
        guard FileManager.default.createFile(
            atPath: multipartURL.path,
            contents: nil,
            attributes: [.posixPermissions: NSNumber(value: FileProtection.filePermissions)]
        ) else {
            throw GatoChismosoError.transcriptionFailed("No pude preparar el archivo para subir.")
        }
        try FileProtection.protectFile(at: multipartURL)
        let handle = try FileHandle(forWritingTo: multipartURL)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: multipartURL)
        }

        for (name, value) in fields {
            try Task.checkCancellation()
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
        defer { try? input.close() }
        while true {
            try Task.checkCancellation()
            let chunk = input.readData(ofLength: 1_048_576)
            if chunk.isEmpty { break }
            try handle.write(contentsOf: chunk)
        }
        try input.close()
        try handle.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        try handle.synchronize()
        try handle.close()
        try Task.checkCancellation()

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 3_600
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let expectedBytes = Int64(
            (try? multipartURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        )
        let operation = MultipartUploadOperation(
            request: request,
            fileURL: multipartURL,
            expectedBytes: expectedBytes,
            progress: progress
        )
        let (data, response) = try await operation.run()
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

private final class MultipartUploadOperation: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    fileprivate typealias UploadResult = (Data, HTTPURLResponse)

    private let request: URLRequest
    private let fileURL: URL
    private let expectedBytes: Int64
    private let progress: TranscriptionProgressHandler?
    private let callbackQueue: DispatchQueue
    private let delegateQueue: OperationQueue
    private let stateLock = NSLock()

    private var continuation: CheckedContinuation<UploadResult, Error>?
    private var task: URLSessionUploadTask?
    private var responseData = Data()
    private var waitingStartedAt: TimeInterval?
    private var waitingTimer: DispatchSourceTimer?
    private var cancelled = false
    private var finished = false

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3_600
        configuration.timeoutIntervalForResource = 3_600
        return URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: delegateQueue
        )
    }()

    init(
        request: URLRequest,
        fileURL: URL,
        expectedBytes: Int64,
        progress: TranscriptionProgressHandler?
    ) {
        self.request = request
        self.fileURL = fileURL
        self.expectedBytes = expectedBytes
        self.progress = progress

        let callbackQueue = DispatchQueue(label: "com.spookfrook.gatochismoso.transcription-upload")
        self.callbackQueue = callbackQueue
        let delegateQueue = OperationQueue()
        delegateQueue.name = "com.spookfrook.gatochismoso.transcription-upload"
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = callbackQueue
        self.delegateQueue = delegateQueue
        super.init()
    }

    fileprivate func run() async throws -> UploadResult {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                stateLock.lock()
                guard !cancelled else {
                    stateLock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }

                self.continuation = continuation
                let task = session.uploadTask(with: request, fromFile: fileURL)
                self.task = task
                stateLock.unlock()

                progress?(.uploading(fraction: 0))
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func cancel() {
        stateLock.lock()
        cancelled = true
        let task = self.task
        let continuation: CheckedContinuation<UploadResult, Error>?
        if task == nil, !finished {
            finished = true
            continuation = self.continuation
            self.continuation = nil
        } else {
            continuation = nil
        }
        stateLock.unlock()

        task?.cancel()
        continuation?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let total = totalBytesExpectedToSend > 0 ? totalBytesExpectedToSend : expectedBytes
        guard total > 0 else { return }
        let fraction = min(1, max(0, Double(totalBytesSent) / Double(total)))
        progress?(.uploading(fraction: fraction))
        if totalBytesSent >= total {
            beginWaitingForServer()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        responseData.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if error == nil, waitingStartedAt == nil {
            beginWaitingForServer()
        }
        stopWaitingForServer()

        if let error {
            if isCancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(error))
            }
            return
        }

        guard let response = task.response as? HTTPURLResponse else {
            finish(.failure(GatoChismosoError.transcriptionFailed("La API no respondio.")))
            return
        }
        finish(.success((responseData, response)))
    }

    private var isCancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled
    }

    private func beginWaitingForServer() {
        guard waitingStartedAt == nil else { return }
        let startedAt = ProcessInfo.processInfo.systemUptime
        waitingStartedAt = startedAt
        progress?(.waitingForServer(elapsed: 0))

        let timer = DispatchSource.makeTimerSource(queue: callbackQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self, self.waitingStartedAt != nil else { return }
            let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
            self.progress?(.waitingForServer(elapsed: elapsed))
        }
        waitingTimer = timer
        timer.resume()
    }

    private func stopWaitingForServer() {
        waitingTimer?.setEventHandler {}
        waitingTimer?.cancel()
        waitingTimer = nil
        waitingStartedAt = nil
    }

    private func finish(_ result: Result<UploadResult, Error>) {
        stateLock.lock()
        guard !finished else {
            stateLock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        stateLock.unlock()

        session.finishTasksAndInvalidate()
        continuation?.resume(with: result)
    }
}
