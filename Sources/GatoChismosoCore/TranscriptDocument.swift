import Foundation

public struct TranscriptFile: Identifiable, Hashable, Sendable {
    public let url: URL
    public let modificationDate: Date
    public let byteCount: Int
    public let title: String?

    public var id: URL { url }

    public var displayName: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return title
        }
        return Self.displayName(for: url)
    }

    public init(
        url: URL,
        modificationDate: Date,
        byteCount: Int,
        title: String? = nil
    ) {
        self.url = url.standardizedFileURL
        self.modificationDate = modificationDate
        self.byteCount = byteCount
        self.title = title
    }

    static func displayName(for url: URL) -> String {
        let filename = url.deletingPathExtension().lastPathComponent
        guard filename.lowercased().hasSuffix("-raw") else { return filename }
        return String(filename.dropLast(4))
    }
}

public struct TranscriptQuote: Equatable, Sendable {
    public let text: String
    public let seconds: TimeInterval
    public let usesTurnStartForSelection: Bool

    public func sourceTitle(_ title: String) -> String {
        usesTurnStartForSelection ? title + " · inicio del turno" : title
    }
}

private struct TranscriptWordTiming: Equatable, Sendable {
    let range: NSRange
    let seconds: TimeInterval?
}

public struct TranscriptSegment: Equatable, Sendable {
    public let timestamp: String
    public let startTime: TimeInterval
    public let speaker: String
    public let text: String

    fileprivate var wordTimings: [TranscriptWordTiming] = []

    public func quote(for selection: NSRange?) -> TranscriptQuote {
        guard let selection, selection.length > 0, selection.location != NSNotFound,
              let range = Range(selection, in: text) else {
            return TranscriptQuote(text: text, seconds: startTime, usesTurnStartForSelection: false)
        }
        let word = wordTimings.first { NSIntersectionRange($0.range, selection).length > 0 }
        let time = word?.seconds
        return TranscriptQuote(text: String(text[range]), seconds: time ?? startTime,
                               usesTurnStartForSelection: time == nil && selection.length != text.utf16.count)
    }

    public init(timestamp: String, startTime: TimeInterval, speaker: String, text: String) {
        self.timestamp = timestamp
        self.startTime = startTime
        self.speaker = speaker
        self.text = text
    }

    public var formattedText: String {
        "[\(timestamp)] \(speaker): \(text)"
    }
}

public struct TranscriptDocument: Equatable, Sendable {
    public let sourceURL: URL
    public let title: String
    public let headers: [String]
    public let segments: [TranscriptSegment]
    public let preamble: String
    public let bodyText: String
    public let rawText: String
    public let modificationDate: Date?

    public var hasTimedSegments: Bool { !segments.isEmpty }
    public var speakers: [String] {
        var seen: Set<String> = []
        return segments.compactMap { segment in
            seen.insert(segment.speaker).inserted ? segment.speaker : nil
        }
    }

    public static func parse(
        _ text: String,
        sourceURL: URL,
        modificationDate: Date? = nil
    ) -> TranscriptDocument {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let parsedHeader = parseLeadingHeaders(from: lines)
        let bodyLines = Array(lines.dropFirst(parsedHeader.consumedLineCount))
        let bodyText = bodyLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedBody = parseBody(bodyLines)
        let fallbackTitle = TranscriptFile.displayName(for: sourceURL)
        let title = parsedHeader.values.first(where: { !$0.isEmpty }) ?? fallbackTitle

        return TranscriptDocument(
            sourceURL: sourceURL.standardizedFileURL,
            title: title,
            headers: parsedHeader.values,
            segments: parsedBody.segments,
            preamble: parsedBody.preamble,
            bodyText: bodyText,
            rawText: normalized,
            modificationDate: modificationDate
        )
    }

    public func localizedContains(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return rawText.localizedCaseInsensitiveContains(query)
    }

    /// Original positions keep time links stable while search or a participant filter is active.
    public func turnIndices(matching query: String = "", speaker: String? = nil) -> [Int] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return segments.indices.filter { index in
            let turn = segments[index]
            guard speaker == nil || turn.speaker == speaker else { return false }
            return term.isEmpty || turn.formattedText.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    public func occurrenceCount(of query: String, locale: Locale = .current) -> Int {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return 0 }

        var count = 0
        var searchStart = rawText.startIndex
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        while searchStart < rawText.endIndex,
              let match = rawText.range(
                of: query,
                options: options,
                range: searchStart..<rawText.endIndex,
                locale: locale
              ) {
            count += 1
            searchStart = match.upperBound
        }
        return count
    }

    private struct ParsedHeader {
        let values: [String]
        let consumedLineCount: Int
    }

    private struct ParsedBody {
        let preamble: String
        let segments: [TranscriptSegment]
    }

    private struct SegmentBuilder {
        let timestamp: String
        let startTime: TimeInterval
        let speaker: String
        var lines: [String]

        func build() -> TranscriptSegment {
            TranscriptSegment(
                timestamp: timestamp,
                startTime: startTime,
                speaker: speaker,
                text: lines.joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    private static let segmentExpression = try! NSRegularExpression(
        pattern: #"^\s*\[(\d{1,3}):([0-5]\d):([0-5]\d)\]\s*([^:\r\n]+?)\s*:\s*(.*)$"#
    )

    private static func parseLeadingHeaders(from lines: [String]) -> ParsedHeader {
        var values: [String] = []
        var consumed = 0
        var foundHeader = false

        for (index, rawLine) in lines.enumerated() {
            let line = index == 0
                ? rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
                : rawLine
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("#") {
                foundHeader = true
                values.append(
                    String(trimmed.dropFirst())
                        .trimmingCharacters(in: .whitespaces)
                )
                consumed = index + 1
            } else if trimmed.isEmpty {
                if foundHeader { consumed = index + 1 }
            } else {
                break
            }
        }

        return ParsedHeader(values: values, consumedLineCount: consumed)
    }

    private static func parseBody(_ lines: [String]) -> ParsedBody {
        var preambleLines: [String] = []
        var segments: [TranscriptSegment] = []
        var current: SegmentBuilder?

        for line in lines {
            if let start = parseSegmentStart(line) {
                if let current { segments.append(current.build()) }
                current = SegmentBuilder(
                    timestamp: start.timestamp,
                    startTime: start.startTime,
                    speaker: start.speaker,
                    lines: [start.text]
                )
            } else if current != nil {
                current?.lines.append(line)
            } else {
                preambleLines.append(line)
            }
        }

        if let current { segments.append(current.build()) }
        return ParsedBody(
            preamble: preambleLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines),
            segments: segments
        )
    }

    private static func parseSegmentStart(
        _ line: String
    ) -> (timestamp: String, startTime: TimeInterval, speaker: String, text: String)? {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = segmentExpression.firstMatch(in: line, range: range),
              match.numberOfRanges == 6,
              let hoursRange = Range(match.range(at: 1), in: line),
              let minutesRange = Range(match.range(at: 2), in: line),
              let secondsRange = Range(match.range(at: 3), in: line),
              let speakerRange = Range(match.range(at: 4), in: line),
              let textRange = Range(match.range(at: 5), in: line),
              let hours = Int(line[hoursRange]),
              let minutes = Int(line[minutesRange]),
              let seconds = Int(line[secondsRange]) else {
            return nil
        }

        let timestamp = "\(line[hoursRange]):\(line[minutesRange]):\(line[secondsRange])"
        return (
            timestamp: timestamp,
            startTime: TimeInterval(hours * 3_600 + minutes * 60 + seconds),
            speaker: String(line[speakerRange]).trimmingCharacters(in: .whitespaces),
            text: String(line[textRange])
        )
    }
}

public enum TranscriptSpeakerEditorError: LocalizedError, Sendable {
    case invalidName
    case speakerNotFound(String)
    case cannotWrite(String)

    public var errorDescription: String? {
        switch self {
        case .invalidName:
            return "Escribe un nombre de speaker valido."
        case .speakerNotFound(let speaker):
            return "No encontre turnos de \(speaker) en este transcript."
        case .cannotWrite(let detail):
            return "No pude guardar el nombre del speaker. \(detail)"
        }
    }
}

public enum TranscriptSpeakerEditor {
    public static func rename(
        _ speaker: String,
        to replacement: String,
        in transcriptURL: URL
    ) throws -> TranscriptDocument {
        let replacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !replacement.isEmpty,
              replacement.count <= 80,
              !replacement.contains(":"),
              !replacement.contains("\n"),
              !replacement.contains("\r") else {
            throw TranscriptSpeakerEditorError.invalidName
        }

        let text: String
        do {
            text = try String(contentsOf: transcriptURL, encoding: .utf8)
        } catch {
            throw TranscriptSpeakerEditorError.cannotWrite(error.localizedDescription)
        }

        let escapedSpeaker = NSRegularExpression.escapedPattern(for: speaker)
        let pattern = "(?m)^(\\s*\\[\\d{1,3}:[0-5]\\d:[0-5]\\d\\]\\s*)\(escapedSpeaker)(\\s*:)"
        let expression = try NSRegularExpression(pattern: pattern)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard expression.firstMatch(in: text, range: range) != nil else {
            throw TranscriptSpeakerEditorError.speakerNotFound(speaker)
        }

        let template = "$1\(NSRegularExpression.escapedTemplate(for: replacement))$2"
        let updated = expression.stringByReplacingMatches(
            in: text,
            range: range,
            withTemplate: template
        )
        do {
            try FileProtection.write(updated, to: transcriptURL)
        } catch {
            throw TranscriptSpeakerEditorError.cannotWrite(error.localizedDescription)
        }
        return TranscriptDocument.parse(
            updated,
            sourceURL: transcriptURL,
            modificationDate: Date()
        )
    }
}

public enum TranscriptLibraryError: LocalizedError, Sendable {
    case directoryUnavailable(URL)
    case fileUnavailable(URL)
    case invalidTextEncoding(URL)
    case cannotRead(URL, String)

    public var errorDescription: String? {
        switch self {
        case .directoryUnavailable:
            return "No pude abrir la carpeta de transcripts. Revisa la ubicacion en Configuracion."
        case .fileUnavailable:
            return "Este transcript fue movido o eliminado."
        case .invalidTextEncoding:
            return "No pude interpretar este transcript como un archivo de texto."
        case .cannotRead(_, let detail):
            return "No pude leer este transcript. \(detail)"
        }
    }
}

public enum TranscriptLibrary {
    public static func discover(in directory: URL) async throws -> [TranscriptFile] {
        try await Task.detached(priority: .utility) {
            try discoverSynchronously(in: directory)
        }.value
    }

    public static func load(_ url: URL) async throws -> TranscriptDocument {
        try await Task.detached(priority: .userInitiated) {
            try loadSynchronously(url)
        }.value
    }

    public static func isAvailable(_ url: URL) async -> Bool {
        await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && !isDirectory.boolValue
                && fileManager.isReadableFile(atPath: url.path)
        }.value
    }

    private static func discoverSynchronously(in directory: URL) throws -> [TranscriptFile] {
        let directory = directory.standardizedFileURL
        guard directory.isFileURL,
              let values = try? directory.resourceValues(forKeys: [.isDirectoryKey]),
              values.isDirectory == true else {
            throw TranscriptLibraryError.directoryUnavailable(directory)
        }

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .contentModificationDateKey,
            .fileSizeKey
        ]
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw TranscriptLibraryError.directoryUnavailable(directory)
        }

        let files = urls.compactMap { url -> TranscriptFile? in
            guard url.lastPathComponent.lowercased().hasSuffix("-raw.txt"),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else {
                return nil
            }
            return TranscriptFile(
                url: url,
                modificationDate: values.contentModificationDate ?? .distantPast,
                byteCount: values.fileSize ?? 0,
                title: leadingTitle(at: url)
            )
        }

        return files.sorted { lhs, rhs in
            if lhs.modificationDate != rhs.modificationDate {
                return lhs.modificationDate > rhs.modificationDate
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    private static func leadingTitle(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        for (index, rawLine) in text.components(separatedBy: .newlines).prefix(8).enumerated() {
            let line = index == 0
                ? rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
                : rawLine
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                let title = String(trimmed.dropFirst())
                    .trimmingCharacters(in: .whitespaces)
                return title.isEmpty ? nil : title
            }
            if !trimmed.isEmpty { return nil }
        }
        return nil
    }

    private static func loadSynchronously(_ url: URL) throws -> TranscriptDocument {
        let url = url.standardizedFileURL
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [
                .isRegularFileKey,
                .isReadableKey,
                .contentModificationDateKey
            ])
        } catch {
            throw TranscriptLibraryError.fileUnavailable(url)
        }

        guard values.isRegularFile == true else {
            throw TranscriptLibraryError.fileUnavailable(url)
        }
        guard values.isReadable != false else {
            throw TranscriptLibraryError.cannotRead(url, "El archivo no tiene permiso de lectura.")
        }

        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw TranscriptLibraryError.fileUnavailable(url)
        } catch {
            throw TranscriptLibraryError.cannotRead(url, error.localizedDescription)
        }

        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .isoLatin1)
        guard let text else {
            throw TranscriptLibraryError.invalidTextEncoding(url)
        }

        let document = TranscriptDocument.parse(
            text,
            sourceURL: url,
            modificationDate: values.contentModificationDate
        )
        // TXT preserves the readable second and any manually renamed voices. Provider JSON retains the original offset.
        let suffix = "-raw.txt"
        guard url.lastPathComponent.hasSuffix(suffix), !document.segments.isEmpty else { return document }
        let json = url.deletingLastPathComponent()
            .appendingPathComponent(String(url.lastPathComponent.dropLast(suffix.count)) + "-transcription.json")
        guard let data = try? Data(contentsOf: json, options: .mappedIfSafe),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return document }
        let turns: [ProviderTurn]
        if let words = raw["words"] as? [[String: Any]], !words.isEmpty {
            turns = scribeTurns(words)
        } else if let segments = raw["segments"] as? [[String: Any]] {
            turns = segments.compactMap { item in
                guard let text = item["text"] as? String, let start = item["start"] as? Double else { return nil }
                return ProviderTurn(text: text.trimmingCharacters(in: .whitespacesAndNewlines), start: start, words: [])
            }
        } else { return document }
        guard turns.count == document.segments.count else { return document }
        let precise = zip(document.segments, turns).map { original, provider in
            guard provider.start.isFinite, provider.start.rounded(.down) == original.startTime,
                  provider.text == original.text else { return original }
            var turn = TranscriptSegment(timestamp: original.timestamp, startTime: provider.start,
                                         speaker: original.speaker, text: original.text)
            // NSString ranges from NSTextView are UTF-16 offsets. Canonically equivalent spellings can occupy different lengths.
            if provider.text.utf16.elementsEqual(original.text.utf16) { turn.wordTimings = provider.words }
            return turn
        }
        return TranscriptDocument(sourceURL: document.sourceURL, title: document.title, headers: document.headers,
                                  segments: precise, preamble: document.preamble, bodyText: document.bodyText,
                                  rawText: document.rawText, modificationDate: document.modificationDate)

    }
    private struct ProviderTurn {
        let text: String
        let start: Double
        let words: [TranscriptWordTiming]
    }

    /// Rebuild the speaker turns exactly as the TXT formatter does, retaining the position of each real word.
    private static func scribeTurns(_ tokens: [[String: Any]]) -> [ProviderTurn] {
        var turns: [ProviderTurn] = []
        var words: [TranscriptWordTiming] = []
        var speaker: String?
        var start: Double = 0
        var text = ""
        var nextOffset = 0

        func finishTurn() {
            guard speaker != nil else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let original = text as NSString
            let body = original.rangeOfCharacter(from: .whitespacesAndNewlines.inverted)
            var aligned: [TranscriptWordTiming] = []
            if body.location != NSNotFound {
                let visible = NSRange(location: body.location, length: trimmed.utf16.count)
                aligned = words.compactMap { word in
                    let intersection = NSIntersectionRange(word.range, visible)
                    guard intersection.length > 0 else { return nil }
                    return TranscriptWordTiming(range: NSRange(location: intersection.location - visible.location,
                                                              length: intersection.length), seconds: word.seconds)
                }
            }
            turns.append(ProviderTurn(text: trimmed, start: start, words: aligned))
        }

        for token in tokens {
            let type = token["type"] as? String ?? "word"
            guard type != "audio_event", let spelling = token["text"] as? String else { continue }
            let voice = token["speaker_id"] as? String ?? "speaker_0"
            let seconds = (token["start"] as? Double).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            if speaker != voice {
                finishTurn()
                speaker = voice
                start = seconds ?? 0
                text = ""
                words = []
                nextOffset = 0
            }
            if type == "word", !spelling.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let lexical = spelling.trimmingCharacters(in: .whitespacesAndNewlines)
                let offset = (spelling as NSString).rangeOfCharacter(from: .whitespacesAndNewlines.inverted).location
                words.append(TranscriptWordTiming(range: NSRange(location: nextOffset + offset, length: lexical.utf16.count),
                                                  seconds: seconds.flatMap { $0 >= start ? $0 : nil }))
            }
            text += spelling
            nextOffset += spelling.utf16.count
        }
        finishTurn()
        return turns
    }

}
