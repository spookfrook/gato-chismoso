import Combine
import Foundation

@MainActor
public final class SettingsStore: ObservableObject {
    private enum Key {
        static let recordingsDirectory = "recordingsDirectory"
        static let transcriptsDirectory = "transcriptsDirectory"
        static let microphoneID = "microphoneID"
        static let provider = "transcriptionProvider"
        static let language = "transcriptionLanguage"
        static let expectedSpeakers = "expectedSpeakers"
        static let alwaysOnTop = "alwaysOnTop"
        static let transcribeOnStop = "transcribeOnStop"
        static let onboardingCompleted = "onboardingCompleted"
        static let onboardingStep = "onboardingStep"
        static let appearance = "appearancePreference"
    }

    private let defaults: UserDefaults

    @Published public var appearancePreference: String {
        didSet { defaults.set(appearancePreference, forKey: Key.appearance) }
    }

    @Published public var recordingsDirectory: URL {
        didSet {
            defaults.set(recordingsDirectory.path, forKey: Key.recordingsDirectory)
            Self.secureOutputDirectory(recordingsDirectory)
        }
    }
    @Published public var transcriptsDirectory: URL {
        didSet {
            defaults.set(transcriptsDirectory.path, forKey: Key.transcriptsDirectory)
            Self.secureOutputDirectory(transcriptsDirectory)
        }
    }
    @Published public var selectedMicrophoneID: String? {
        didSet { defaults.set(selectedMicrophoneID, forKey: Key.microphoneID) }
    }
    @Published public var provider: TranscriptionProvider {
        didSet { defaults.set(provider.rawValue, forKey: Key.provider) }
    }
    @Published public var language: String {
        didSet { defaults.set(language, forKey: Key.language) }
    }
    @Published public var expectedSpeakers: Int? {
        didSet {
            if let expectedSpeakers {
                defaults.set(expectedSpeakers, forKey: Key.expectedSpeakers)
            } else {
                defaults.removeObject(forKey: Key.expectedSpeakers)
            }
        }
    }
    @Published public var alwaysOnTop: Bool {
        didSet { defaults.set(alwaysOnTop, forKey: Key.alwaysOnTop) }
    }
    @Published public var transcribeOnStop: Bool {
        didSet { defaults.set(transcribeOnStop, forKey: Key.transcribeOnStop) }
    }
    @Published public var onboardingCompleted: Bool {
        didSet { defaults.set(onboardingCompleted, forKey: Key.onboardingCompleted) }
    }
    @Published public var onboardingStep: Int {
        didSet { defaults.set(onboardingStep, forKey: Key.onboardingStep) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        appearancePreference = defaults.string(forKey: Key.appearance) ?? "system"
        let home = FileManager.default.homeDirectoryForCurrentUser
        let defaultRecordings = home.appendingPathComponent("files/m4a", isDirectory: true)
        let defaultTranscripts = home.appendingPathComponent("files/transcripts", isDirectory: true)

        recordingsDirectory = defaults.string(forKey: Key.recordingsDirectory).map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? defaultRecordings
        transcriptsDirectory = defaults.string(forKey: Key.transcriptsDirectory).map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? defaultTranscripts
        selectedMicrophoneID = defaults.string(forKey: Key.microphoneID)
        provider = defaults.string(forKey: Key.provider).flatMap(TranscriptionProvider.init(rawValue:)) ?? .none
        language = defaults.string(forKey: Key.language) ?? "es"
        let storedSpeakers = defaults.integer(forKey: Key.expectedSpeakers)
        expectedSpeakers = defaults.object(forKey: Key.expectedSpeakers) != nil && storedSpeakers > 0
            ? storedSpeakers
            : nil
        alwaysOnTop = defaults.bool(forKey: Key.alwaysOnTop)
        transcribeOnStop = defaults.object(forKey: Key.transcribeOnStop) as? Bool ?? true
        onboardingCompleted = defaults.bool(forKey: Key.onboardingCompleted)
        onboardingStep = min(max(defaults.integer(forKey: Key.onboardingStep), 0), 4)

        Self.secureOutputDirectory(recordingsDirectory)
        Self.secureOutputDirectory(transcriptsDirectory)

        if defaults.string(forKey: Key.provider) == nil, hasAPIKey(for: .elevenLabs) {
            provider = .elevenLabs
        }
    }

    public func apiKey(for provider: TranscriptionProvider) -> String? {
        guard provider.requiresAPIKey else { return nil }
        return KeychainStore.value(for: provider.rawValue)
    }

    public func hasAPIKey(for provider: TranscriptionProvider) -> Bool {
        guard provider.requiresAPIKey else { return true }
        return !(apiKey(for: provider) ?? "").isEmpty
    }

    public func saveAPIKey(_ value: String, for provider: TranscriptionProvider) throws {
        try KeychainStore.set(value, for: provider.rawValue)
        objectWillChange.send()
    }

    public func makeRecordingConfiguration(
        baseName: String = RecordingConfiguration.defaultBaseName(),
        conversationTitle: String? = nil,
        recordingIdentifier: String? = nil
    ) -> RecordingConfiguration {
        RecordingConfiguration(
            baseName: baseName,
            conversationTitle: conversationTitle,
            recordingIdentifier: recordingIdentifier,
            recordingsDirectory: recordingsDirectory,
            transcriptsDirectory: transcriptsDirectory,
            microphoneID: selectedMicrophoneID,
            provider: provider,
            apiKey: apiKey(for: provider),
            language: language.isEmpty ? nil : language,
            expectedSpeakers: expectedSpeakers,
            keepTemporaryFiles: false
        )
    }

    private static func secureOutputDirectory(_ directory: URL) {
        do {
            try FileProtection.secureOutputDirectory(at: directory)
        } catch {
            // AppModel convierte cualquier problema de acceso en un health check bloqueante.
        }
    }

}
