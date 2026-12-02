import AVFoundation
import Foundation
import CryptoKit

/// The standard -raw.txt remains readable at every published cut. Its paired JSON stores the exact
/// (subsecond) committed boundary and original provider payloads. Failed requests never advance it.
public enum IncrementalTranscript {
    public struct Checkpoint {
        public let end: TimeInterval
        public let provider: TranscriptionProvider
        public let isComplete: Bool
    }

    private static let format = "gato.incremental.1"
    private static let commitLock = NSLock()

    private static func readParts(_ paths: RecordingPaths) throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: paths.transcriptJSON.path) else { return nil }
        guard let value = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.transcriptJSON)) as? [String: Any],
              value["format"] as? String == format else { throw IncrementalError.invalidCheckpoint }
        return value
    }

    private static func digest(_ data: Data) -> String { Data(SHA256.hash(data: data)).base64EncodedString() }

    public static func checkpoint(_ paths: RecordingPaths) throws -> Checkpoint? {
        guard let value = try readParts(paths) else { return nil }
        guard let end = value["through"] as? Double, end.isFinite, end > 0,
              let rawProvider = value["provider"] as? String,
              let provider = TranscriptionProvider(rawValue: rawProvider) else {
            throw IncrementalError.invalidCheckpoint
        }
        // A power loss can separate the two atomic renames. Recover the reader's copy only if it
        // is absent or still the exact previous revision; preserve any independent user edits.
        let current = try? Data(contentsOf: paths.transcriptTXT)
        if let published = value["publishedText"] as? String,
           current == nil || current.map(digest) == value["previousTextDigest"] as? String {
            try FileProtection.write(published, to: paths.transcriptTXT)
        } else if current == nil { throw IncrementalError.invalidCheckpoint }
        return Checkpoint(end: end, provider: provider, isComplete: value["complete"] as? Bool == true)
    }

    static func byteCount(_ url: URL) throws -> Int {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw CocoaError(.fileReadUnknown)
        }
        return size
    }

    private static func capturedDuration(audioURL: URL, paths: RecordingPaths) async throws -> Double {
        let encoded = try await AVURLAsset(url: audioURL).load(.duration).seconds
        guard encoded.isFinite, encoded > 0 else { throw GatoChismosoError.noAudioCaptured }
        // AAC can include trailing priming/padding. The recorder's PCM time base wins for new sessions.
        guard let data = try? Data(contentsOf: paths.healthJSON),
              let health = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let exact = health["capturedAudioSeconds"] as? Double, exact.isFinite, exact > 0 else { return encoded }
        return min(exact, encoded)
    }

    static func transcribeLargeFile(audioURL: URL, paths: RecordingPaths, provider: TranscriptionProvider, apiKey: String,
                                    language: String?, expectedSpeakers: Int?, progress: TranscriptionProgressHandler?) async throws -> URL {
        func recognize(_ cut: URL) async throws -> TranscriptionService.Recognition {
            try await TranscriptionService.recognize(audioURL: cut, provider: provider, apiKey: apiKey, language: language,
                                                     expectedSpeakers: expectedSpeakers, progress: progress)
        }
        let url: URL
        if let saved = try checkpoint(paths) {
            url = try await finishRemainder(audioURL: audioURL, paths: paths, saved: saved, provider: provider, recognize: recognize)
        } else {
            let end = try await capturedDuration(audioURL: audioURL, paths: paths)
            url = try await append(audioURL: audioURL, from: 0, through: end, final: true,
                                   paths: paths, provider: provider, recognize: recognize)
        }
        progress?(.completed)
        return url
    }

    public static func append(audioURL: URL, from start: TimeInterval, through end: TimeInterval,
                              final: Bool, paths: RecordingPaths, configuration: RecordingConfiguration,
                              progress: TranscriptionProgressHandler? = nil,
                              committed: (@Sendable (TimeInterval) -> Void)? = nil) async throws -> URL {
        guard let apiKey = configuration.apiKey, !apiKey.isEmpty else {
            throw GatoChismosoError.missingAPIKey(configuration.provider.displayName)
        }
        return try await append(audioURL: audioURL, from: start, through: end, final: final,
                                paths: paths, provider: configuration.provider, committed: committed) { audio in
            try await TranscriptionService.recognize(audioURL: audio, provider: configuration.provider, apiKey: apiKey,
                                                     language: configuration.language,
                                                     expectedSpeakers: configuration.expectedSpeakers, progress: progress)
        }
    }

    static func append(audioURL: URL, from start: TimeInterval, through end: TimeInterval, final: Bool,
                       paths: RecordingPaths, provider: TranscriptionProvider,
                       committed: (@Sendable (TimeInterval) -> Void)? = nil,
                       uploadLimit: Int = TranscriptionService.openAIUploadLimit,
                       recognize: (URL) async throws -> TranscriptionService.Recognition) async throws -> URL {
        guard end.isFinite, start.isFinite, end > start, start >= 0 else { throw IncrementalError.noNewAudio }
        try validate(start: start, paths: paths, provider: provider)
        try Task.checkCancellation()
        if provider == .openAI {
            let size = try byteCount(audioURL)
            let limit = uploadLimit
            if size >= limit {
                // Re-check every rendered part. Encoded byte size varies with the source rate and content.
                // Each successful request publishes its own cursor before another byte is uploaded.
                let count = max(2, Int(ceil(Double(size) / Double(limit - 1))))
                return try await split(audioURL: audioURL, from: start, through: end, final: final, count: count,
                                       paths: paths, provider: provider, committed: committed, uploadLimit: uploadLimit, recognize: recognize)
            }
        }
        let part = try await recognize(audioURL)
        try publish(part, from: start, through: end, final: final, paths: paths, provider: provider)
        committed?(end)
        return paths.transcriptTXT
    }

    private static func split(audioURL: URL, from start: Double, through end: Double, final: Bool, count: Int,
                              paths: RecordingPaths, provider: TranscriptionProvider,
                              committed: (@Sendable (TimeInterval) -> Void)?, uploadLimit: Int,
                              recognize: (URL) async throws -> TranscriptionService.Recognition) async throws -> URL {
        guard (end - start) / Double(count) > 1.0 / 48_000 else {
            throw GatoChismosoError.audioExportFailed("No se pudo dividir el tramo en muestras completas.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gato-parts-" + UUID().uuidString)
        try FileProtection.ensurePrivateDirectory(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        var cursor = start
        for index in 1...count {
            try Task.checkCancellation()
            let boundary = index == count ? end : start + (end - start) * Double(index) / Double(count)
            let part = directory.appendingPathComponent("parte-\(index).m4a")
            defer { try? FileManager.default.removeItem(at: part) }
            try await AudioProcessor.sliceM4A(source: audioURL, from: cursor - start,
                                               through: boundary - start, destination: part)
            _ = try await append(audioURL: part, from: cursor, through: boundary, final: final && index == count,
                                 paths: paths, provider: provider, committed: committed, uploadLimit: uploadLimit, recognize: recognize)
            cursor = boundary
        }
        return paths.transcriptTXT
    }

    private static func validate(start: Double, paths: RecordingPaths, provider: TranscriptionProvider) throws {
        let previous = try checkpoint(paths)
        guard (previous?.end ?? 0) == start, previous?.isComplete != true,
              (previous?.provider ?? provider) == provider else { throw IncrementalError.invalidCheckpoint }
        if previous == nil, FileManager.default.fileExists(atPath: paths.transcriptTXT.path) {
            throw IncrementalError.invalidCheckpoint
        }
    }

    private static func publish(_ recognition: TranscriptionService.Recognition?, from start: Double,
                                through end: Double, final: Bool, paths: RecordingPaths,
                                provider: TranscriptionProvider) throws {
        commitLock.lock()
        defer { commitLock.unlock() }
        // Recheck after the network await, so a duplicate completion cannot append a second time.
        try validate(start: start, paths: paths, provider: provider)
        var parts = try readParts(paths)?["parts"] as? [[String: Any]] ?? []
        let oldBody = try parts.isEmpty ? "" : TranscriptDocument.parse(
            String(contentsOf: paths.transcriptTXT, encoding: .utf8), sourceURL: paths.transcriptTXT
        ).bodyText
        var body = oldBody
        if let recognition {
            let raw = try JSONSerialization.jsonObject(with: recognition.raw)
            parts.append(["start": start, "end": end, "response": raw])
            var voices: [String: String] = [:]
            var segments = recognition.segments
            if segments.isEmpty && !recognition.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                segments = [SpeakerSegment(text: recognition.text, start: 0, speaker: "")]
            }
            let lines = segments.compactMap { segment -> String? in
                let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, segment.start.isFinite else { return nil }
                // Providers restart their speaker IDs for each upload. Scope inferred voices to the cut.
                let label = voices[segment.speaker] ?? (segment.speaker.isEmpty ? "Voz" : "Voz \(voices.count + 1)")
                voices[segment.speaker] = label
                let absolute = min(end, start + max(0, segment.start))
                return "[\(TranscriptFormatter.timestamp(absolute))] \(label) · tramo \(parts.count): \(text)"
            }
            body = ([body] + lines).filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        let coverage = final ? "Completa" : "Parcial"
        let header = "# \(paths.conversationTitle ?? paths.baseName)\n# \(coverage) hasta \(TranscriptFormatter.timestamp(end)) · \(provider.displayName)\n\n"
        var metadata: [String: Any] = ["format": format, "provider": provider.rawValue, "through": end,
                                       "complete": final, "parts": parts]
        // Keep the provider-shaped top level for existing attribution tools, alongside the unmodified responses.
        let collection = provider == .elevenLabs ? "words" : "segments"
        let speakerKey = provider == .elevenLabs ? "speaker_id" : "speaker"
        var merged: [[String: Any]] = []
        var text: [String] = []
        for (index, item) in parts.enumerated() {
            guard let response = item["response"] as? [String: Any], let offset = item["start"] as? Double,
                  let boundary = item["end"] as? Double else { continue }
            if index == 0 {
                for key in ["language", "language_code", "language_probability", "task"] {
                    metadata[key] = response[key]
                }
            }
            if let phrase = response["text"] as? String { text.append(phrase) }
            for var token in response[collection] as? [[String: Any]] ?? [] {
                for field in ["start", "end"] {
                    if let seconds = token[field] as? Double { token[field] = min(boundary, offset + max(0, seconds)) }
                }
                if let speaker = token[speakerKey] as? String { token[speakerKey] = "cut_\(index + 1)_\(speaker)" }
                if provider == .openAI {
                    if let id = token["id"] as? String { token["id"] = "cut_\(index + 1)_\(id)" }
                    else if token["id"] is Int { token["id"] = merged.count }
                }
                merged.append(token)
            }
        }
        metadata[collection] = merged
        metadata["text"] = text.joined(separator: " ")
        let publication = header + body + "\n"
        metadata["publishedText"] = publication
        if let previous = try? Data(contentsOf: paths.transcriptTXT) {
            metadata["previousTextDigest"] = digest(previous)
        }
        let json = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
        try TranscriptionService.commitTranscript(text: publication, responseData: json, paths: paths)
    }

    /// Returns the historical full-file format when there were no manual cuts.
    public static func finish(audioURL: URL, paths: RecordingPaths, configuration: RecordingConfiguration,
                              progress: TranscriptionProgressHandler? = nil) async throws -> URL? {
        guard let saved = try checkpoint(paths) else {
            guard let key = configuration.apiKey, !key.isEmpty else {
                throw GatoChismosoError.missingAPIKey(configuration.provider.displayName)
            }
            return try await TranscriptionService.transcribe(audioURL: audioURL, paths: paths,
                provider: configuration.provider, apiKey: key, language: configuration.language,
                expectedSpeakers: configuration.expectedSpeakers, progress: progress)
        }
        guard let apiKey = configuration.apiKey, !apiKey.isEmpty else {
            throw GatoChismosoError.missingAPIKey(configuration.provider.displayName)
        }
        return try await finishRemainder(audioURL: audioURL, paths: paths, saved: saved, provider: configuration.provider) { url in
            try await TranscriptionService.recognize(audioURL: url, provider: configuration.provider, apiKey: apiKey,
                                                     language: configuration.language, expectedSpeakers: configuration.expectedSpeakers,
                                                     progress: progress)
        }
    }

    static func finishRemainder(audioURL: URL, paths: RecordingPaths, saved: Checkpoint, provider: TranscriptionProvider,
                                uploadLimit: Int = TranscriptionService.openAIUploadLimit,
                                recognize: (URL) async throws -> TranscriptionService.Recognition) async throws -> URL {
        if saved.isComplete { return paths.transcriptTXT }
        let end = try await capturedDuration(audioURL: audioURL, paths: paths)
        guard end.isFinite, end > 0 else { throw GatoChismosoError.noAudioCaptured }
        if end - saved.end < 1.0 / 48_000 {
            try publish(nil, from: saved.end, through: saved.end, final: true, paths: paths, provider: saved.provider)
            return paths.transcriptTXT
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("gato-tail-" + UUID().uuidString)
        try FileProtection.ensurePrivateDirectory(at: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tail = directory.appendingPathComponent("tramo-final.m4a")
        try await AudioProcessor.sliceM4A(source: audioURL, from: saved.end, through: end, destination: tail)
        return try await append(audioURL: tail, from: saved.end, through: end, final: true,
                                paths: paths, provider: provider, uploadLimit: uploadLimit, recognize: recognize)
    }
}
