import Foundation

public enum TranscriptionProvider: String, CaseIterable, Codable, Identifiable {
    case elevenLabs = "elevenlabs"
    case openAI = "openai"
    case none

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .elevenLabs: return "ElevenLabs"
        case .openAI: return "OpenAI"
        case .none: return "Sin transcripcion"
        }
    }

    public var requiresAPIKey: Bool { self != .none }
}

public struct RecordingConfiguration {
    public let baseName: String
    public let conversationTitle: String?
    public let recordingIdentifier: String
    public let recordingsDirectory: URL
    public let transcriptsDirectory: URL
    public let microphoneID: String?
    public let provider: TranscriptionProvider
    public let apiKey: String?
    public let language: String?
    public let expectedSpeakers: Int?
    public let keepTemporaryFiles: Bool

    public init(
        baseName: String = RecordingConfiguration.defaultBaseName(),
        conversationTitle: String? = nil,
        recordingIdentifier: String? = nil,
        recordingsDirectory: URL,
        transcriptsDirectory: URL,
        microphoneID: String? = nil,
        provider: TranscriptionProvider = .none,
        apiKey: String? = nil,
        language: String? = "es",
        expectedSpeakers: Int? = nil,
        keepTemporaryFiles: Bool = false
    ) {
        self.baseName = baseName
        self.conversationTitle = conversationTitle.map(ConversationName.normalizedTitle)
        self.recordingIdentifier = recordingIdentifier
            ?? ConversationName.recordingIdentifier(in: baseName)
            ?? baseName
        self.recordingsDirectory = recordingsDirectory
        self.transcriptsDirectory = transcriptsDirectory
        self.microphoneID = microphoneID
        self.provider = provider
        self.apiKey = apiKey
        self.language = language
        self.expectedSpeakers = expectedSpeakers
        self.keepTemporaryFiles = keepTemporaryFiles
    }

    public static func defaultBaseName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return "gato-chismoso-\(formatter.string(from: date))"
    }
}

public struct RecordingPaths {
    public let recordingsDirectory: URL
    public let transcriptsDirectory: URL
    public let temporaryDirectory: URL
    public let baseName: String
    public let conversationTitle: String?
    public let recordingIdentifier: String

    public var temporaryMicrophoneCAF: URL { temporaryDirectory.appendingPathComponent("\(baseName)-mic.caf") }
    public var temporarySystemCAF: URL { temporaryDirectory.appendingPathComponent("\(baseName)-system.caf") }
    public var microphoneM4A: URL { recordingsDirectory.appendingPathComponent("\(baseName)-mic.m4a") }
    public var systemM4A: URL { recordingsDirectory.appendingPathComponent("\(baseName)-system.m4a") }
    public var mixedM4A: URL { recordingsDirectory.appendingPathComponent("\(baseName).m4a") }
    public var healthJSON: URL { recordingsDirectory.appendingPathComponent("\(baseName)-health.json") }
    public var transcriptTXT: URL { transcriptsDirectory.appendingPathComponent("\(baseName)-raw.txt") }
    public var transcriptJSON: URL { transcriptsDirectory.appendingPathComponent("\(baseName)-transcription.json") }

    public init(configuration: RecordingConfiguration, temporaryRoot: URL? = nil) throws {
        try self.init(
            recordingsDirectory: configuration.recordingsDirectory,
            transcriptsDirectory: configuration.transcriptsDirectory,
            baseName: configuration.baseName,
            conversationTitle: configuration.conversationTitle,
            recordingIdentifier: configuration.recordingIdentifier,
            temporaryRoot: temporaryRoot
        )
    }

    public init(
        recordingsDirectory: URL,
        transcriptsDirectory: URL,
        baseName: String,
        conversationTitle: String? = nil,
        recordingIdentifier: String? = nil,
        temporaryRoot: URL? = nil
    ) throws {
        guard ConversationName.isSafeStorageComponent(baseName) else {
            throw GatoChismosoError.invalidRecordingName
        }
        self.recordingsDirectory = recordingsDirectory
        self.transcriptsDirectory = transcriptsDirectory
        self.baseName = baseName
        self.conversationTitle = conversationTitle.map(ConversationName.normalizedTitle)
        self.recordingIdentifier = recordingIdentifier
            ?? ConversationName.recordingIdentifier(in: baseName)
            ?? baseName
        let root = temporaryRoot ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let privateTemporaryRoot = root.appendingPathComponent("gato-chismoso", isDirectory: true)
        temporaryDirectory = privateTemporaryRoot.appendingPathComponent(baseName, isDirectory: true)

        try FileProtection.ensurePrivateDirectory(at: recordingsDirectory)
        try FileProtection.ensurePrivateDirectory(at: transcriptsDirectory)
        try FileProtection.ensurePrivateDirectory(at: privateTemporaryRoot)
        try FileProtection.ensurePrivateDirectory(at: temporaryDirectory)
    }

    public init(
        audioURL: URL,
        transcriptsDirectory: URL,
        temporaryRoot: URL? = nil
    ) throws {
        try self.init(
            recordingsDirectory: audioURL.deletingLastPathComponent(),
            transcriptsDirectory: transcriptsDirectory,
            baseName: audioURL.deletingPathExtension().lastPathComponent,
            temporaryRoot: temporaryRoot
        )
    }
}

public enum GatoChismosoError: LocalizedError {
    case microphoneDenied
    case microphoneUnavailable(String)
    case noDisplays
    case systemAudioUnavailable(String)
    case noAudioCaptured
    case alreadyRecording
    case notRecording
    case audioExportFailed(String)
    case missingAPIKey(String)
    case uploadTooLarge(String)
    case transcriptionFailed(String)
    case invalidRecordingName

    public var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Gato Chismoso no tiene acceso al microfono. Activalo en Privacidad y seguridad > Microfono."
        case .microphoneUnavailable(let detail):
            return "No pude usar el microfono. \(detail)"
        case .noDisplays:
            return "No encontre una pantalla para capturar el audio de la Mac."
        case .systemAudioUnavailable(let detail):
            return "No pude escuchar el audio de la Mac. \(detail)"
        case .noAudioCaptured:
            return "La grabacion no recibio audio del microfono ni de la Mac."
        case .alreadyRecording:
            return "Gato Chismoso ya esta grabando."
        case .notRecording:
            return "No hay una grabacion activa."
        case .audioExportFailed(let detail):
            return "No pude guardar el audio final. \(detail)"
        case .missingAPIKey(let provider):
            return "Falta la clave de \(provider) para transcribir."
        case .uploadTooLarge(let detail):
            return detail
        case .transcriptionFailed(let detail):
            return "No se pudo transcribir el audio. \(detail)"
        case .invalidRecordingName:
            return "El nombre interno de la grabacion no es valido."
        }
    }
}

public struct MeterSnapshot: Equatable {
    public let frames: Int64
    public let buffers: Int
    public let peak: Float
    public let level: Float
    public let lastBufferAt: Date?
    public let lastAudibleAt: Date?

    public init(
        frames: Int64,
        buffers: Int,
        peak: Float,
        level: Float,
        lastBufferAt: Date?,
        lastAudibleAt: Date?
    ) {
        self.frames = frames
        self.buffers = buffers
        self.peak = peak
        self.level = level
        self.lastBufferAt = lastBufferAt
        self.lastAudibleAt = lastAudibleAt
    }

    public func hasRecentBuffers(now: Date = Date(), within seconds: TimeInterval = 3) -> Bool {
        guard let lastBufferAt else { return false }
        return now.timeIntervalSince(lastBufferAt) <= seconds
    }
}

public struct RecorderSnapshot {
    public let elapsed: TimeInterval
    public let microphone: MeterSnapshot
    public let systemAudio: MeterSnapshot
    public let microphoneName: String
    public let systemOutputName: String
    public let systemStreamError: String?
    public let systemRecovering: Bool
    public let systemRestartCount: Int
    public let microphoneRestartCount: Int
    /// First write error on either track; capture keeps running but that track no longer grows.
    public let writeFailure: String?
    /// Free bytes on the volume that holds the uncompressed capture, refreshed by the watchdog.
    public let freeDiskBytes: Int64?

    public init(
        elapsed: TimeInterval,
        microphone: MeterSnapshot,
        systemAudio: MeterSnapshot,
        microphoneName: String,
        systemOutputName: String,
        systemStreamError: String?,
        systemRecovering: Bool = false,
        systemRestartCount: Int = 0,
        microphoneRestartCount: Int = 0,
        writeFailure: String? = nil,
        freeDiskBytes: Int64? = nil
    ) {
        self.elapsed = elapsed
        self.microphone = microphone
        self.systemAudio = systemAudio
        self.microphoneName = microphoneName
        self.systemOutputName = systemOutputName
        self.systemStreamError = systemStreamError
        self.systemRecovering = systemRecovering
        self.systemRestartCount = systemRestartCount
        self.microphoneRestartCount = microphoneRestartCount
        self.writeFailure = writeFailure
        self.freeDiskBytes = freeDiskBytes
    }
}

public struct RecordingResult {
    public let audioURL: URL
    public let microphoneURL: URL?
    public let systemAudioURL: URL?
    public let transcriptURL: URL?
    public let healthURL: URL
    public let warnings: [String]
    public let conversationTitle: String?
    public let recordingIdentifier: String

    public init(
        audioURL: URL,
        microphoneURL: URL?,
        systemAudioURL: URL?,
        transcriptURL: URL?,
        healthURL: URL,
        warnings: [String],
        conversationTitle: String? = nil,
        recordingIdentifier: String? = nil
    ) {
        self.audioURL = audioURL
        self.microphoneURL = microphoneURL
        self.systemAudioURL = systemAudioURL
        self.transcriptURL = transcriptURL
        self.healthURL = healthURL
        self.warnings = warnings
        self.conversationTitle = conversationTitle
        self.recordingIdentifier = recordingIdentifier
            ?? ConversationName.recordingIdentifier(in: audioURL.deletingPathExtension().lastPathComponent)
            ?? audioURL.deletingPathExtension().lastPathComponent
    }

    public func withTranscript(_ transcriptURL: URL?, warnings: [String]? = nil) -> RecordingResult {
        RecordingResult(
            audioURL: audioURL,
            microphoneURL: microphoneURL,
            systemAudioURL: systemAudioURL,
            transcriptURL: transcriptURL,
            healthURL: healthURL,
            warnings: warnings ?? self.warnings,
            conversationTitle: conversationTitle,
            recordingIdentifier: recordingIdentifier
        )
    }
}

public enum HealthLevel: Int, Comparable {
    case ready = 0
    case warning = 1
    case blocked = 2

    public static func < (lhs: HealthLevel, rhs: HealthLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct HealthCheck: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let detail: String
    public let level: HealthLevel

    public init(id: String, title: String, detail: String, level: HealthLevel) {
        self.id = id
        self.title = title
        self.detail = detail
        self.level = level
    }
}
