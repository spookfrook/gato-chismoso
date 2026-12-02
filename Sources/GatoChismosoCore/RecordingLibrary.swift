import Foundation

public struct SavedConversation: Identifiable, Sendable {
    public let id: URL
    public let title: String
    public let date: Date
    public let duration: TimeInterval?
    public let audioURL: URL?
    public let transcriptURL: URL?
    public let warningCount: Int

    public func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}

/// Reads completed Gato sessions. Never indexes unrelated audio, temporary tracks, or active captures.
public enum RecordingLibrary {
    public static func discover(recordings: URL, transcripts: URL) async throws -> [SavedConversation] {
        try await Task.detached(priority: .utility) {
            try discoverSynchronously(recordings: recordings, transcripts: transcripts)
        }.value
    }

    public static func discoverSynchronously(recordings: URL, transcripts: URL) throws -> [SavedConversation] {
        let manager = FileManager.default
        let urls = try manager.contentsOfDirectory(at: recordings, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
        let formatter = ISO8601DateFormatter()
        func date(_ value: Any?) -> Date? {
            guard let value = value as? String else { return nil }
            formatter.formatOptions = [.withInternetDateTime]
            if let parsed = formatter.date(from: value) { return parsed }
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: value)
        }
        func existing(_ url: URL) -> URL? {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
            return url.standardizedFileURL
        }
        return urls.compactMap { url -> SavedConversation? in
            guard url.lastPathComponent.hasSuffix("-health.json"),
                  let data = try? Data(contentsOf: url),
                  let metadata = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  metadata["app"] as? String == "Gato Chismoso",
                  let stopped = date(metadata["stoppedAt"]) else { return nil }
            let base = String(url.lastPathComponent.dropLast("-health.json".count))
            let audio = existing(recordings.appendingPathComponent(base + ".m4a"))
            let transcript = existing(transcripts.appendingPathComponent(base + "-raw.txt"))
            guard audio != nil || transcript != nil else { return nil }
            let started = date(metadata["startedAt"])
            let title = (metadata["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return SavedConversation(
                id: url.standardizedFileURL,
                title: title.flatMap { $0.isEmpty ? nil : $0 } ?? base,
                date: started ?? stopped,
                duration: started.map { max(0, stopped.timeIntervalSince($0)) },
                audioURL: audio, transcriptURL: transcript,
                warningCount: (metadata["warnings"] as? [Any])?.count ?? 0
            )
        }.sorted { $0.date == $1.date ? $0.title < $1.title : $0.date > $1.date }
    }

    public static func audioURL(for transcript: URL, recordings: URL) -> URL? {
        let name = transcript.lastPathComponent
        guard name.hasSuffix("-raw.txt") else { return nil }
        let audio = recordings.appendingPathComponent(String(name.dropLast("-raw.txt".count)) + ".m4a")
        guard (try? audio.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return audio
    }
}
