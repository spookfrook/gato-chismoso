import Foundation

public enum ConversationName {
    public static let maximumTitleLength = 120
    public static let maximumSlugLength = 64

    public static func normalizedTitle(_ value: String) -> String {
        let collapsed = value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(maximumTitleLength))
    }

    public static func slug(for title: String) -> String {
        let folded = normalizedTitle(title)
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            )
            .lowercased()

        var result = ""
        var needsSeparator = false
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if needsSeparator, !result.isEmpty, result.count < maximumSlugLength {
                    result.append("-")
                }
                guard result.count < maximumSlugLength else { break }
                result.unicodeScalars.append(scalar)
                needsSeparator = false
            } else if !result.isEmpty {
                needsSeparator = true
            }
        }
        return result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    public static func recordingIdentifier(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter.string(from: date)
    }

    public static func baseName(
        for title: String,
        recordingIdentifier: String? = nil,
        date: Date = Date()
    ) -> String {
        let safeSlug = slug(for: title)
        let identifier = recordingIdentifier ?? self.recordingIdentifier(date: date)
        return "gato-chismoso-\(safeSlug.isEmpty ? "conversacion" : safeSlug)--\(identifier)"
    }

    public static func recordingIdentifier(in baseName: String) -> String? {
        let pattern = #"((?:\d{8}-\d{6}(?:-\d{3})?)|(?:legacy-[0-9a-f]{16}))$"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                in: baseName,
                range: NSRange(baseName.startIndex..<baseName.endIndex, in: baseName)
              ),
              let range = Range(match.range(at: 1), in: baseName) else {
            return nil
        }
        return String(baseName[range])
    }

    public static func renamedBaseName(from baseName: String, title: String) throws -> String {
        self.baseName(for: title, recordingIdentifier: stableIdentifier(for: baseName))
    }

    public static func stableIdentifier(for baseName: String) -> String {
        recordingIdentifier(in: baseName) ?? legacyIdentifier(for: baseName)
    }

    private static func legacyIdentifier(for baseName: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in baseName.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(format: "legacy-%016llx", hash)
    }

    public static func isSafeStorageComponent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == value,
              trimmed.count <= 180,
              trimmed != ".",
              trimmed != "..",
              URL(fileURLWithPath: trimmed).lastPathComponent == trimmed else {
            return false
        }
        return !trimmed.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || $0 == ":"
        })
    }
}

public enum ConversationRenameError: LocalizedError {
    case emptyTitle
    case invalidTranscript(URL)
    case unrecognizedRecording(String)
    case destinationExists(String)
    case unreadableMetadata(String)
    case renameFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyTitle:
            return "Escribe un nombre para la conversacion."
        case .invalidTranscript:
            return "No pude identificar a que grabacion pertenece este transcript."
        case .unrecognizedRecording:
            return "Esta grabacion no tiene un identificador que Gato Chismoso pueda conservar."
        case .destinationExists(let filename):
            return "Ya existe otro archivo llamado \(filename). Elige un nombre distinto."
        case .unreadableMetadata(let detail):
            return "No pude actualizar los datos de la conversacion. \(detail)"
        case .renameFailed(let detail):
            return "No pude completar el renombrado. \(detail)"
        }
    }
}

public struct ConversationRenameResult: Sendable {
    public let title: String
    public let recordingIdentifier: String
    public let baseName: String
    public let audioURL: URL?
    public let transcriptURL: URL?
}

public enum ConversationLibrary {
    private struct PlannedMove {
        let source: URL
        let destination: URL
    }

    public static func rename(
        transcriptURL: URL,
        recordingsDirectory: URL,
        to rawTitle: String
    ) throws -> ConversationRenameResult {
        try rename(
            referenceURL: transcriptURL,
            recordingsDirectory: recordingsDirectory,
            transcriptsDirectory: transcriptURL.deletingLastPathComponent(),
            to: rawTitle
        )
    }

    public static func rename(
        referenceURL: URL,
        recordingsDirectory: URL,
        transcriptsDirectory: URL,
        to rawTitle: String
    ) throws -> ConversationRenameResult {
        let title = ConversationName.normalizedTitle(rawTitle)
        guard !title.isEmpty else { throw ConversationRenameError.emptyTitle }

        let referenceURL = referenceURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: referenceURL.path),
              let oldBaseName = baseName(for: referenceURL) else {
            throw ConversationRenameError.invalidTranscript(referenceURL)
        }

        let transcriptsDirectory = transcriptsDirectory.standardizedFileURL
        let recordingsDirectory = recordingsDirectory.standardizedFileURL
        guard isRecognizedRecording(
            baseName: oldBaseName,
            recordingsDirectory: recordingsDirectory
        ) else {
            throw ConversationRenameError.unrecognizedRecording(oldBaseName)
        }

        let newBaseName = try ConversationName.renamedBaseName(from: oldBaseName, title: title)
        guard let recordingIdentifier = ConversationName.recordingIdentifier(in: newBaseName) else {
            throw ConversationRenameError.unrecognizedRecording(oldBaseName)
        }

        try FileProtection.ensurePrivateDirectory(at: transcriptsDirectory)
        try FileProtection.ensurePrivateDirectory(at: recordingsDirectory)

        let specifications: [(URL, String)] = [
            (recordingsDirectory, ".m4a"),
            (recordingsDirectory, "-mic.m4a"),
            (recordingsDirectory, "-system.m4a"),
            (recordingsDirectory, "-health.json"),
            (transcriptsDirectory, "-raw.txt"),
            (transcriptsDirectory, "-transcription.json")
        ]
        let allMoves = specifications.compactMap { directory, suffix -> PlannedMove? in
            let source = directory.appendingPathComponent(oldBaseName + suffix)
            guard FileManager.default.fileExists(atPath: source.path) else { return nil }
            return PlannedMove(
                source: source,
                destination: directory.appendingPathComponent(newBaseName + suffix)
            )
        }

        let oldAudioURL = recordingsDirectory.appendingPathComponent(oldBaseName + ".m4a")
        let oldTranscriptURL = transcriptsDirectory.appendingPathComponent(oldBaseName + "-raw.txt")
        guard FileManager.default.fileExists(atPath: oldAudioURL.path)
                || FileManager.default.fileExists(atPath: oldTranscriptURL.path),
              allMoves.contains(where: { $0.source.standardizedFileURL == referenceURL }) else {
            throw ConversationRenameError.invalidTranscript(referenceURL)
        }

        if oldBaseName != newBaseName {
            for (directory, suffix) in specifications {
                let destination = directory.appendingPathComponent(newBaseName + suffix)
                if FileManager.default.fileExists(atPath: destination.path) {
                    throw ConversationRenameError.destinationExists(destination.lastPathComponent)
                }
            }
        }

        let moves = allMoves.filter {
            $0.source.standardizedFileURL != $0.destination.standardizedFileURL
        }

        let oldHealthURL = recordingsDirectory.appendingPathComponent(oldBaseName + "-health.json")
        let newHealthURL = recordingsDirectory.appendingPathComponent(newBaseName + "-health.json")
        let newTranscriptURL = transcriptsDirectory.appendingPathComponent(newBaseName + "-raw.txt")
        let hasTranscript = FileManager.default.fileExists(atPath: oldTranscriptURL.path)
        let originalTranscriptData = hasTranscript ? try Data(contentsOf: oldTranscriptURL) : nil
        let transcriptModificationDate = try? oldTranscriptURL.resourceValues(
            forKeys: [.contentModificationDateKey]
        ).contentModificationDate
        let updatedTranscriptData = try originalTranscriptData.map {
            try transcriptData(replacingTitleIn: $0, with: title)
        }

        var originalHealthData: Data?
        var updatedHealthData: Data?
        var healthModificationDate: Date?
        if FileManager.default.fileExists(atPath: oldHealthURL.path) {
            let data = try Data(contentsOf: oldHealthURL)
            originalHealthData = data
            healthModificationDate = try? oldHealthURL.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate
            updatedHealthData = try healthData(
                updating: data,
                title: title,
                recordingIdentifier: recordingIdentifier,
                baseName: newBaseName,
                recordingsDirectory: recordingsDirectory,
                transcriptsDirectory: transcriptsDirectory,
                hasTranscript: hasTranscript
            )
        }

        var completedMoves: [PlannedMove] = []
        var metadataWritesBegan = false
        do {
            for move in moves {
                try FileManager.default.moveItem(at: move.source, to: move.destination)
                completedMoves.append(move)
            }

            metadataWritesBegan = true
            if let updatedTranscriptData {
                try FileProtection.write(updatedTranscriptData, to: newTranscriptURL)
                try restoreModificationDate(transcriptModificationDate, at: newTranscriptURL)
            }
            if let updatedHealthData {
                try FileProtection.write(updatedHealthData, to: newHealthURL)
                try restoreModificationDate(healthModificationDate, at: newHealthURL)
            }
            for artifact in allMoves {
                let finalURL = artifact.destination.standardizedFileURL == artifact.source.standardizedFileURL
                    ? artifact.source
                    : artifact.destination
                try FileProtection.protectFile(at: finalURL)
            }
        } catch {
            let originalFailure = error.localizedDescription
            var rollbackFailures: [String] = []
            if metadataWritesBegan, let originalTranscriptData {
                do {
                    try FileProtection.write(originalTranscriptData, to: newTranscriptURL)
                    try restoreModificationDate(transcriptModificationDate, at: newTranscriptURL)
                } catch {
                    rollbackFailures.append("transcript: \(error.localizedDescription)")
                }
            }
            if metadataWritesBegan, let originalHealthData {
                do {
                    try FileProtection.write(originalHealthData, to: newHealthURL)
                    try restoreModificationDate(healthModificationDate, at: newHealthURL)
                } catch {
                    rollbackFailures.append("health: \(error.localizedDescription)")
                }
            }
            for move in completedMoves.reversed() {
                if FileManager.default.fileExists(atPath: move.destination.path),
                   !FileManager.default.fileExists(atPath: move.source.path) {
                    do {
                        try FileManager.default.moveItem(at: move.destination, to: move.source)
                    } catch {
                        rollbackFailures.append("\(move.destination.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }
            let rollbackDetail = rollbackFailures.isEmpty
                ? ""
                : " Rollback incompleto: \(rollbackFailures.joined(separator: "; "))"
            throw ConversationRenameError.renameFailed(originalFailure + rollbackDetail)
        }

        let newAudioURL = recordingsDirectory.appendingPathComponent(newBaseName + ".m4a")
        return ConversationRenameResult(
            title: title,
            recordingIdentifier: recordingIdentifier,
            baseName: newBaseName,
            audioURL: FileManager.default.fileExists(atPath: newAudioURL.path) ? newAudioURL : nil,
            transcriptURL: hasTranscript ? newTranscriptURL : nil
        )
    }

    private static func baseName(for artifactURL: URL) -> String? {
        let filename = artifactURL.lastPathComponent
        let suffixes = [
            "-transcription.json",
            "-health.json",
            "-system.m4a",
            "-mic.m4a",
            "-raw.txt",
            ".m4a"
        ]
        guard let suffix = suffixes.first(where: { filename.hasSuffix($0) }) else { return nil }
        let baseName = String(filename.dropLast(suffix.count))
        return baseName.isEmpty ? nil : baseName
    }

    private static func isRecognizedRecording(
        baseName: String,
        recordingsDirectory: URL
    ) -> Bool {
        if baseName.hasPrefix("gato-chismoso-") { return true }

        let healthURL = recordingsDirectory.appendingPathComponent(baseName + "-health.json")
        guard let data = try? Data(contentsOf: healthURL),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return payload["app"] as? String == "Gato Chismoso"
    }

    private static func restoreModificationDate(_ date: Date?, at url: URL) throws {
        guard let date else { return }
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private static func transcriptData(
        replacingTitleIn data: Data,
        with title: String
    ) throws -> Data {
        guard var text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1) else {
            throw ConversationRenameError.unreadableMetadata("El TXT no tiene una codificacion compatible.")
        }
        text = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = text.components(separatedBy: "\n")
        if let firstHeader = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("#")
        }) {
            lines[firstHeader] = "# \(title)"
        } else {
            lines.insert(contentsOf: ["# \(title)", ""], at: 0)
        }
        guard let updated = lines.joined(separator: "\n").data(using: .utf8) else {
            throw ConversationRenameError.unreadableMetadata("No pude volver a escribir el TXT.")
        }
        return updated
    }

    private static func healthData(
        updating data: Data,
        title: String,
        recordingIdentifier: String,
        baseName: String,
        recordingsDirectory: URL,
        transcriptsDirectory: URL,
        hasTranscript: Bool
    ) throws -> Data {
        guard var payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConversationRenameError.unreadableMetadata("El health JSON no es valido.")
        }
        for legacyKey in ["micAudio", "mixedAudioPath", "systemAudioPath", "transcriptPath"] {
            payload.removeValue(forKey: legacyKey)
        }
        payload["app"] = "Gato Chismoso"
        payload["schemaVersion"] = 2
        payload["title"] = title
        payload["recordingID"] = recordingIdentifier
        payload["baseName"] = baseName
        payload["mixedAudio"] = recordingsDirectory.appendingPathComponent(baseName + ".m4a").path
        payload["microphoneAudio"] = recordingsDirectory.appendingPathComponent(baseName + "-mic.m4a").path
        payload["systemAudio"] = recordingsDirectory.appendingPathComponent(baseName + "-system.m4a").path
        if hasTranscript {
            payload["transcript"] = transcriptsDirectory
                .appendingPathComponent(baseName + "-raw.txt").path
        } else {
            payload["transcript"] = NSNull()
        }
        do {
            return try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        } catch {
            throw ConversationRenameError.unreadableMetadata(error.localizedDescription)
        }
    }
}
