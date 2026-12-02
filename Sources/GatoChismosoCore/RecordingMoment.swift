import Foundation

/// The URL refers to a local session and an offset, independently of its display name and storage directories.
public struct RecordingMoment: Equatable, Sendable {
    public let recordingID: String
    public let seconds: TimeInterval

    public init?(recordingID: String, seconds: TimeInterval) {
        guard ConversationName.recordingIdentifier(in: recordingID) == recordingID,
              seconds.isFinite, seconds >= 0, seconds < 3_600_000 else { return nil }
        self.recordingID = recordingID
        self.seconds = seconds
    }

    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "gato-chismoso", components.host == "recording",
              components.user == nil, components.password == nil, components.port == nil,
              components.fragment == nil, components.path.hasPrefix("/"),
              let items = components.queryItems, items.count == 1, items[0].name == "t",
              let value = items[0].value, let seconds = Double(value) else { return nil }
        self.init(recordingID: String(components.path.dropFirst()), seconds: seconds)
    }

    public init?(artifact: URL, seconds: TimeInterval) {
        let name = artifact.lastPathComponent
        guard let suffix = ["-raw.txt", ".m4a"].first(where: { name.hasSuffix($0) }) else { return nil }
        let base = String(name.dropLast(suffix.count))
        guard !base.isEmpty else { return nil }
        self.init(recordingID: ConversationName.stableIdentifier(for: base), seconds: seconds)
    }

    public var url: URL {
        var parts = URLComponents()
        parts.scheme = "gato-chismoso"
        parts.host = "recording"
        parts.path = "/" + recordingID
        parts.queryItems = [URLQueryItem(name: "t", value: String(seconds))]
        return parts.url!
    }

    /// Outgoing material remains in the local application-open event, outside HTTP requests and browser history.
    public func draftURL(title: String, speaker: String? = nil, quote: String? = nil) -> URL? {
        var parts = URLComponents()
        parts.scheme = "llama-encargada"
        parts.host = "task-draft"
        var items = [URLQueryItem(name: "source", value: url.absoluteString), URLQueryItem(name: "title", value: title)]
        if let speaker { items.append(URLQueryItem(name: "speaker", value: speaker)) }
        if let quote { items.append(URLQueryItem(name: "quote", value: quote)) }
        parts.queryItems = items
        return parts.url
    }

    /// A partial TXT can exist before a mixed audio file or a completed health record.
    public func resolve(recordings: URL, transcripts: URL) -> (transcript: URL?, audio: URL?) {
        func match(in directory: URL, suffix: String) -> URL? {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
            let entries = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
            return entries.first { file in
                let name = file.lastPathComponent
                guard name.hasSuffix(suffix),
                      ConversationName.stableIdentifier(for: String(name.dropLast(suffix.count))) == recordingID,
                      let metadata = try? file.resourceValues(forKeys: keys) else { return false }
                return metadata.isRegularFile == true && metadata.isSymbolicLink != true
            }?.standardizedFileURL
        }
        return (match(in: transcripts, suffix: "-raw.txt"), match(in: recordings, suffix: ".m4a"))
    }
}
