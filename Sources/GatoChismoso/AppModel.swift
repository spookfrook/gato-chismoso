import AppKit
import AVFoundation
import Combine
import CoreGraphics
import Foundation
import UserNotifications

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

enum RecordingPhase: Equatable {
    case idle
    case starting
    case recording
    case processing
    case complete
    case failed

    var title: String {
        switch self {
        case .idle: return "Listo para grabar"
        case .starting: return "Preparando"
        case .recording: return "Grabando"
        case .processing: return "Guardando"
        case .complete: return "Grabacion lista"
        case .failed: return "Necesita atencion"
        }
    }

    var isBusy: Bool { self == .starting || self == .processing }
}

struct TranscriptionJobState: Identifiable {
    enum Status {
        case running(TranscriptionProgress)
        case completed(URL)
        case failed(String)
        case cancelled
    }

    let id: UUID
    let provider: TranscriptionProvider
    var result: RecordingResult
    let startedAt: Date
    var status: Status
    var isPartial = false

    var isActive: Bool {
        if case .running = status { return true }
        return false
    }

    var canCancel: Bool { isActive }
}

@MainActor
final class AppModel: ObservableObject {
    let settings: SettingsStore

    @Published var phase: RecordingPhase = .idle
    @Published var statusText = "Listo"
    @Published var elapsed: TimeInterval = 0
    @Published var microphoneLevel: Float = 0
    @Published var systemLevel: Float = 0
    @Published var microphoneName = "Buscando microfono..."
    @Published var systemOutputName = "Buscando salida..."
    @Published var microphoneFlowing = false
    @Published var systemFlowing = false
    @Published var microphoneAuthorized = false
    @Published var systemAudioAuthorized = false
    @Published var systemPermissionRequestStarted = false
    @Published var healthChecks: [HealthCheck] = []
    @Published var lastResult: RecordingResult?
    @Published var lastError: String?
    @Published var liveWarning: String?
    @Published var urgentWarning: String?
    @Published var captureOutage = false
    @Published var microphones: [AudioDevice] = []
    @Published var isNamingConversation = false
    @Published private(set) var activeConversationTitle: String?
    @Published private(set) var transcriptionJobs: [TranscriptionJobState] = []
    @Published private(set) var recordingMarks: [TimeInterval] = []
    @Published private(set) var partialTranscriptURL: URL?
    @Published private(set) var partialThrough: TimeInterval = 0
    @Published private(set) var partialStatus: String?
    @Published private(set) var partialBusy = false
    @Published private(set) var partialUnavailableReason: String?

    private var recorder: GatoRecorder?
    private var recordingConfiguration: RecordingConfiguration?
    private var pinnedProvider: TranscriptionProvider?
    private var partialJobID: UUID?
    private let recordingPresence = RecordingPresence()
    private var jobConfigurations: [UUID: RecordingConfiguration] = [:]
    private var meterTimer: Timer?
    private var microphoneOutageActive = false
    private var systemOutageActive = false
    private var transcriptionTasks: [UUID: Task<Void, Never>] = [:]
    private var suppressTranscriptionAfterCurrentStop = false
    private var keepAwake: NSObjectProtocol?
    private var writeFailureReported = false
    private var lowDiskReported = false
    private var autoStopReason: String?

    /// A recording with no audible sound on either track for this long was left open by mistake
    /// (the call ended, the Mac slept). Gato saves it instead of running all night.
    static let forgottenRecordingLimit: TimeInterval = 20 * 60

    init(settings: SettingsStore) {
        self.settings = settings
        refreshConfiguration()
    }

    var overallHealth: HealthLevel {
        healthChecks.map(\.level).max() ?? .blocked
    }

    var healthTitle: String {
        switch overallHealth {
        case .ready: return "Todo listo"
        case .warning: return "Revisa una opcion"
        case .blocked: return "Falta configurar"
        }
    }

    var isRecording: Bool { phase == .recording }

    var canStartRecording: Bool {
        settings.onboardingCompleted
            && overallHealth != .blocked
            && !phase.isBusy
            && !isRecording
            && !isNamingConversation
    }

    var hasActiveTranscriptions: Bool {
        transcriptionJobs.contains(where: \.isActive)
    }

    var visibleTranscriptionJobs: [TranscriptionJobState] {
        let finalJobs = transcriptionJobs.filter { !$0.isPartial }
        let active = finalJobs.filter(\.isActive)
        if !active.isEmpty { return active }
        guard let latest = finalJobs.last else { return [] }
        switch latest.status {
        case .failed, .cancelled:
            return [latest]
        case .running, .completed:
            return []
        }
    }

    func refreshConfiguration() {
        microphones = AudioDeviceService.microphones()
        let selected = AudioDeviceService.microphone(id: settings.selectedMicrophoneID)
        microphoneName = selected?.localizedName ?? "Sin microfono"
        systemOutputName = AudioDeviceService.defaultOutputName()

        var checks: [HealthCheck] = []
        let microphoneAuthorization = AVCaptureDevice.authorizationStatus(for: .audio)
        microphoneAuthorized = microphoneAuthorization == .authorized
        switch microphoneAuthorization {
        case .authorized:
            checks.append(HealthCheck(
                id: "microphone-permission",
                title: "Microfono",
                detail: microphoneName,
                level: selected == nil ? .blocked : .ready
            ))
        case .notDetermined:
            checks.append(HealthCheck(
                id: "microphone-permission",
                title: "Microfono",
                detail: "Permiso pendiente",
                level: .warning
            ))
        default:
            checks.append(HealthCheck(
                id: "microphone-permission",
                title: "Microfono",
                detail: "Permiso desactivado",
                level: .blocked
            ))
        }

        let screenReady = CGPreflightScreenCaptureAccess()
        systemAudioAuthorized = screenReady
        if screenReady {
            systemPermissionRequestStarted = false
        }
        checks.append(HealthCheck(
            id: "system-permission",
            title: "Audio de la Mac",
            detail: screenReady ? systemOutputName : "Falta el permiso de grabacion de pantalla",
            level: screenReady ? .ready : .blocked
        ))

        checks.append(directoryCheck(
            id: "recordings-directory",
            title: "Grabaciones",
            url: settings.recordingsDirectory
        ))
        checks.append(directoryCheck(
            id: "transcripts-directory",
            title: "Transcripts",
            url: settings.transcriptsDirectory
        ))

        let providerReady = settings.hasAPIKey(for: settings.provider)
        checks.append(HealthCheck(
            id: "transcription",
            title: "Transcripcion",
            detail: settings.provider == .none
                ? "Desactivada"
                : (providerReady ? settings.provider.displayName : "Falta la API key de \(settings.provider.displayName)"),
            level: providerReady ? .ready : .warning
        ))
        updatePartialAvailability(selectedReady: providerReady)
        healthChecks = checks
    }

    private func updatePartialAvailability(selectedReady: Bool? = nil) {
        let manualProvider = pinnedProvider ?? settings.provider
        let manualReady = (manualProvider == settings.provider ? selectedReady : nil) ?? settings.hasAPIKey(for: manualProvider)
        partialUnavailableReason = manualProvider == .none ? "Elige un proveedor en Ajustes para transcribir."
            : (manualReady ? nil : "Guarda la clave de \(manualProvider.displayName) en Ajustes.")
    }

    func requestMicrophonePermission() async {
        _ = await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { continuation.resume(returning: $0) }
        }
        refreshConfiguration()
    }

    func requestSystemAudioPermission() {
        let granted = CGRequestScreenCaptureAccess()
        systemPermissionRequestStarted = !granted
        refreshConfiguration()
    }

    func relaunchApplication() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL,
            configuration: configuration
        ) { _, error in
            DispatchQueue.main.async {
                if let error {
                    self.lastError = "No pude reabrir Gato Chismoso: \(error.localizedDescription)"
                    return
                }
                NSApplication.shared.terminate(nil)
            }
        }
    }

    func openMicrophonePrivacy() {
        openPrivacyPane("Privacy_Microphone")
    }

    func openScreenPrivacy() {
        openPrivacyPane("Privacy_ScreenCapture")
    }

    func requestRecordingStart() {
        guard phase == .idle || phase == .complete || phase == .failed else { return }
        guard !isNamingConversation else { return }
        refreshConfiguration()
        guard settings.onboardingCompleted else {
            lastError = "Termina la configuracion inicial antes de grabar."
            return
        }
        guard overallHealth != .blocked else {
            lastError = "Corrige lo pendiente en Estado antes de grabar."
            return
        }
        isNamingConversation = true
    }

    func cancelRecordingNameRequest() {
        isNamingConversation = false
    }

    func startRecording(named rawTitle: String) {
        guard phase == .idle || phase == .complete || phase == .failed else { return }
        let title = ConversationName.normalizedTitle(rawTitle)
        guard !title.isEmpty else {
            lastError = ConversationRenameError.emptyTitle.localizedDescription
            return
        }

        let recordingIdentifier = ConversationName.recordingIdentifier()
        let baseName = ConversationName.baseName(
            for: title,
            recordingIdentifier: recordingIdentifier
        )
        guard !recordingArtifactsExist(baseName: baseName) else {
            lastError = "Ya existe una grabacion con ese identificador. Vuelve a intentarlo."
            return
        }

        isNamingConversation = false
        transcriptionJobs.removeAll { job in
            if case .completed = job.status { return true }
            return job.isPartial && !job.isActive
        }
        lastError = nil
        liveWarning = nil
        lastResult = nil
        activeConversationTitle = title
        recordingMarks = []
        partialTranscriptURL = nil
        partialThrough = 0
        partialStatus = nil
        partialBusy = false
        partialJobID = nil
        pinnedProvider = nil
        updatePartialAvailability()
        microphoneOutageActive = false
        systemOutageActive = false
        captureOutage = false
        writeFailureReported = false
        lowDiskReported = false
        autoStopReason = nil
        elapsed = 0
        microphoneLevel = 0
        systemLevel = 0
        microphoneFlowing = false
        systemFlowing = false
        phase = .starting
        statusText = "Preparando fuentes..."

        Task {
            do {
                let configuration = settings.makeRecordingConfiguration(
                    baseName: baseName,
                    conversationTitle: title,
                    recordingIdentifier: recordingIdentifier
                )
                let recorder = try GatoRecorder(configuration: configuration)
                self.recorder = recorder
                recordingConfiguration = configuration
                try await recorder.start { [weak self] status in
                    DispatchQueue.main.async { self?.statusText = status }
                }
                recordingPresence.begin()
                keepAwake = ProcessInfo.processInfo.beginActivity(
                    options: [.idleSystemSleepDisabled, .userInitiated],
                    reason: "Gato Chismoso está grabando una llamada"
                )
                phase = .recording
                statusText = "Grabando"
                startMeterTimer()
            } catch {
                recorder = nil
                recordingConfiguration = nil
                phase = .failed
                statusText = "No pude empezar"
                lastError = error.localizedDescription
                refreshConfiguration()
            }
        }
    }

    func stopRecording(
        transcribeAfterStop: Bool = true,
        completion: (() -> Void)? = nil
    ) {
        guard phase == .recording, let recorder else { return }
        let configuration = recordingConfiguration.map { configured($0, provider: pinnedProvider ?? settings.provider) }
        let pendingCut = partialJobID.flatMap { transcriptionTasks[$0] }
        let automatic = settings.transcribeOnStop
        phase = .processing
        statusText = "Cerrando grabacion..."
        stopMeterTimer()
        endKeepAwake()
        microphoneOutageActive = false
        systemOutageActive = false
        captureOutage = false

        Task {
            do {
                let audio = try await recorder.stop(transcribe: false, sourcesStopped: recordingPresence.end) { [weak self] status in
                    DispatchQueue.main.async { self?.statusText = status }
                }
                self.recorder = nil
                recordingConfiguration = nil
                var result = audio.withTranscript(partialTranscriptURL)
                if let reason = autoStopReason { result = result.withTranscript(result.transcriptURL, warnings: [reason] + result.warnings) }
                autoStopReason = nil
                lastResult = result
                if partialTranscriptURL != nil || result.warnings.count != audio.warnings.count {
                    updateHealthFile(for: result, transcriptURL: result.transcriptURL, warnings: result.warnings,
                                     provider: partialTranscriptURL == nil ? nil : configuration?.provider)
                }
                liveWarning = result.warnings.isEmpty ? nil : result.warnings.joined(separator: "\n")
                phase = .complete
                statusText = "Audio guardado"
                notifyAudioCompletion(result)
                let shouldTranscribe = automatic && transcribeAfterStop && !suppressTranscriptionAfterCurrentStop
                suppressTranscriptionAfterCurrentStop = false
                if shouldTranscribe, let configuration {
                    beginTranscription(for: result, configuration: configuration, after: pendingCut)
                }
            } catch {
                recordingPresence.end()
                self.recorder = nil
                recordingConfiguration = nil
                suppressTranscriptionAfterCurrentStop = false
                phase = .failed
                statusText = "La grabacion termino con un problema"
                lastError = error.localizedDescription
            }
            refreshConfiguration()
            completion?()
        }
    }

    func cancelTranscription(_ id: UUID) {
        transcriptionTasks[id]?.cancel()
    }

    func suppressPendingTranscriptionForTermination() {
        suppressTranscriptionAfterCurrentStop = true
        if let partialJobID { transcriptionTasks[partialJobID]?.cancel() }
    }

    func dismissTranscriptionNotice(_ id: UUID) {
        transcriptionJobs.removeAll { $0.id == id && !$0.isActive }
        if !transcriptionJobs.contains(where: { $0.id == id }) { jobConfigurations[id] = nil }
    }

    func cancelAllTranscriptions() {
        for task in transcriptionTasks.values {
            task.cancel()
        }
    }

    func reset() {
        guard !isRecording && !phase.isBusy else { return }
        phase = .idle
        statusText = "Listo"
        elapsed = 0
        microphoneLevel = 0
        systemLevel = 0
        lastError = nil
        liveWarning = nil
        microphoneOutageActive = false
        systemOutageActive = false
        captureOutage = false
    }

    func openRecordings() {
        NSWorkspace.shared.open(settings.recordingsDirectory)
    }

    func openTranscripts() {
        NSWorkspace.shared.open(settings.transcriptsDirectory)
    }

    func applyConversationRename(_ rename: ConversationRenameResult) {
        if let current = lastResult,
           current.recordingIdentifier == rename.recordingIdentifier {
            lastResult = renamedResult(current, using: rename)
            if partialTranscriptURL != nil { partialTranscriptURL = rename.transcriptURL }
            activeConversationTitle = rename.title
        }

        for index in transcriptionJobs.indices
        where transcriptionJobs[index].result.recordingIdentifier == rename.recordingIdentifier {
            let updated = renamedResult(transcriptionJobs[index].result, using: rename)
            transcriptionJobs[index].result = updated
            if case .completed = transcriptionJobs[index].status,
               let transcriptURL = updated.transcriptURL {
                transcriptionJobs[index].status = .completed(transcriptURL)
            }
        }
    }

    private func startMeterTimer() {
        stopMeterTimer()
        updateMeters()
        let timer = Timer(
            timeInterval: 0.12,
            target: self,
            selector: #selector(meterTimerDidFire),
            userInfo: nil,
            repeats: true
        )
        meterTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = nil
    }

    @objc private func meterTimerDidFire() {
        updateMeters()
    }

    private func updateMeters() {
        guard let recorder else { return }
        let snapshot = recorder.snapshot()
        elapsed = snapshot.elapsed
        microphoneLevel = snapshot.microphone.level
        systemLevel = snapshot.systemAudio.level
        microphoneName = snapshot.microphoneName
        systemOutputName = snapshot.systemOutputName
        microphoneFlowing = snapshot.microphone.hasRecentBuffers()
        systemFlowing = snapshot.systemAudio.hasRecentBuffers() && snapshot.systemStreamError == nil

        guard snapshot.elapsed > 4 else { return }
        if let failure = snapshot.writeFailure, !writeFailureReported {
            writeFailureReported = true
            liveWarning = "Gato no puede seguir guardando audio: \(failure). Detén la grabación para conservar lo capturado."
            urgentWarning = liveWarning
        }
        if let free = snapshot.freeDiskBytes {
            if free < DiskSpace.stopBelow {
                autoStop("Gato detuvo la grabación porque el disco se quedó sin espacio (\(DiskSpace.describe(free)) libres).")
                return
            }
            if free < DiskSpace.warnBelow, !lowDiskReported {
                lowDiskReported = true
                liveWarning = "Queda poco espacio en el disco: unos \(DiskSpace.minutesLeft(free)) minutos de grabación. Gato se detendrá solo antes de llenarlo."
                urgentWarning = liveWarning
            }
        }
        let lastHeard = [snapshot.microphone.lastAudibleAt, snapshot.systemAudio.lastAudibleAt].compactMap { $0 }.max()
        let quietFor = lastHeard.map { Date().timeIntervalSince($0) } ?? snapshot.elapsed
        if quietFor > Self.forgottenRecordingLimit {
            autoStop("Gato detuvo la grabación porque no hubo sonido en ninguna pista durante \(Int(Self.forgottenRecordingLimit / 60)) minutos.")
            return
        }

        if !microphoneFlowing, !microphoneOutageActive {
            microphoneOutageActive = true
            liveWarning = "El micrófono dejó de enviar audio. Reconectando automáticamente; el audio de la Mac sigue grabándose."
            urgentWarning = liveWarning
        } else if microphoneFlowing, microphoneOutageActive {
            microphoneOutageActive = false
            liveWarning = "El micrófono se reconectó (\(snapshot.microphoneName)). El hueco quedó en silencio."
            urgentWarning = liveWarning
        }

        if !systemFlowing, !systemOutageActive {
            systemOutageActive = true
            liveWarning = "El audio de la Mac se cayo. Reconectando automaticamente; tu microfono sigue grabando."
            urgentWarning = liveWarning
        } else if systemFlowing, systemOutageActive {
            systemOutageActive = false
            let restarts = max(1, snapshot.systemRestartCount)
            liveWarning = "El audio de la Mac se reconecto (caida #\(restarts)). El hueco quedo en silencio."
            urgentWarning = liveWarning
        }

        let outage = microphoneOutageActive || systemOutageActive
        if captureOutage != outage {
            captureOutage = outage
        }
    }

    private func autoStop(_ reason: String) {
        guard phase == .recording, autoStopReason == nil else { return }
        autoStopReason = reason
        liveWarning = reason
        urgentWarning = reason
        stopRecording()
    }

    private func endKeepAwake() {
        if let keepAwake { ProcessInfo.processInfo.endActivity(keepAwake) }
        keepAwake = nil
    }

    private func directoryCheck(id: String, title: String, url: URL) -> HealthCheck {
        do {
            try FileProtection.ensurePrivateDirectory(at: url)
            return HealthCheck(id: id, title: title, detail: url.path, level: .ready)
        } catch {
            return HealthCheck(id: id, title: title, detail: "No puedo escribir en esta carpeta", level: .blocked)
        }
    }

    private func openPrivacyPane(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    var canTranscribeSoFar: Bool { isRecording && !partialBusy && partialUnavailableReason == nil }

    func markMoment() {
        guard isRecording, let configuration = recordingConfiguration, let recorder else { return }
        do {
            recordingMarks = try RecordingMarks.add(at: recorder.snapshot().elapsed,
                identifier: configuration.recordingIdentifier, directory: configuration.recordingsDirectory)
        } catch { lastError = error.localizedDescription }
    }

    private func configured(_ recording: RecordingConfiguration, provider: TranscriptionProvider) -> RecordingConfiguration {
        RecordingConfiguration(baseName: recording.baseName, conversationTitle: recording.conversationTitle,
            recordingIdentifier: recording.recordingIdentifier, recordingsDirectory: recording.recordingsDirectory,
            transcriptsDirectory: recording.transcriptsDirectory, microphoneID: recording.microphoneID,
            provider: provider, apiKey: settings.apiKey(for: provider),
            language: settings.language.isEmpty ? nil : settings.language, expectedSpeakers: settings.expectedSpeakers)
    }

    func transcribeSoFar() {
        guard canTranscribeSoFar, let recorder, let recordingConfiguration else { return }
        let configuration = configured(recordingConfiguration, provider: pinnedProvider ?? settings.provider)
        do {
            guard let key = configuration.apiKey, !key.isEmpty else {
                refreshConfiguration()
                partialStatus = partialUnavailableReason
                return
            }
            let paths = try RecordingPaths(configuration: configuration)
            let audio = try recorder.freezeAudio(after: partialThrough)
            let id = UUID()
            let result = RecordingResult(audioURL: paths.mixedM4A, microphoneURL: nil, systemAudioURL: nil,
                transcriptURL: partialTranscriptURL, healthURL: paths.healthJSON, warnings: [],
                conversationTitle: configuration.conversationTitle, recordingIdentifier: configuration.recordingIdentifier)
            partialJobID = id
            partialBusy = true
            pinnedProvider = configuration.provider
            partialStatus = "Transcribiendo hasta " + TranscriptFormatter.timestamp(audio.end) + "…"
            transcriptionJobs.append(TranscriptionJobState(id: id, provider: configuration.provider, result: result,
                                        startedAt: Date(), status: .running(.preparing), isPartial: true))
            transcriptionTasks[id] = Task {
                do {
                    let url = try await audio.render()
                    let transcript = try await IncrementalTranscript.append(audioURL: url, from: audio.start, through: audio.end,
                        final: false, paths: paths, configuration: configuration, committed: { [weak self] through in
                            Task { @MainActor [weak self] in
                                guard let self, self.partialJobID == id else { return }
                                self.partialThrough = max(self.partialThrough, through)
                                self.partialTranscriptURL = paths.transcriptTXT
                            }
                        })
                    updateTranscription(id, status: .completed(transcript))
                    if partialJobID == id {
                        partialTranscriptURL = transcript
                        partialThrough = audio.end
                        partialStatus = nil
                    }
                } catch {
                    updateTranscription(id, status: error is CancellationError ? .cancelled : .failed(error.localizedDescription))
                    if partialJobID == id {
                        partialStatus = error is CancellationError ? "Tramo cancelado. Puedes volver a pedirlo." : error.localizedDescription
                        if let saved = try? IncrementalTranscript.checkpoint(paths) {
                            partialThrough = saved.end
                            partialTranscriptURL = paths.transcriptTXT
                        } else {
                            pinnedProvider = nil
                            updatePartialAvailability()
                        }
                    }
                }
                if FileManager.default.fileExists(atPath: paths.transcriptTXT.path),
                   FileManager.default.fileExists(atPath: result.healthURL.path) {
                    if let current = lastResult, current.audioURL == result.audioURL { lastResult = current.withTranscript(paths.transcriptTXT) }
                    updateHealthFile(for: result, transcriptURL: paths.transcriptTXT, warnings: nil, provider: configuration.provider)
                }
                if partialJobID == id { partialBusy = false; partialJobID = nil }
                transcriptionTasks[id] = nil
            }
        } catch { partialStatus = error.localizedDescription }
    }

    func retryTranscription(_ id: UUID) {
        guard let job = transcriptionJobs.first(where: { $0.id == id }), !job.isActive, !job.isPartial,
              let previous = jobConfigurations[id] else { return }
        switch job.status {
        case .failed, .cancelled: break
        case .running, .completed: return
        }
        let config = configured(previous, provider: previous.provider)
        dismissTranscriptionNotice(id)
        beginTranscription(for: job.result, configuration: config)
    }

    private func beginTranscription(
        for result: RecordingResult,
        configuration: RecordingConfiguration,
        after pendingCut: Task<Void, Never>? = nil
    ) {
        guard configuration.provider != .none else { return }
        let id = UUID()
        transcriptionJobs.append(TranscriptionJobState(
            id: id,
            provider: configuration.provider,
            result: result,
            startedAt: Date(),
            status: .running(.preparing)
        ))

        let baseName = result.audioURL.deletingPathExtension().lastPathComponent
        jobConfigurations[id] = configuration
        let task = Task { [weak self] in
            do {
                await pendingCut?.value
                try Task.checkCancellation()
                let paths = try RecordingPaths(recordingsDirectory: result.audioURL.deletingLastPathComponent(),
                    transcriptsDirectory: configuration.transcriptsDirectory, baseName: baseName,
                    conversationTitle: result.conversationTitle, recordingIdentifier: result.recordingIdentifier)
                let transcriptURL = try await IncrementalTranscript.finish(
                    audioURL: result.audioURL, paths: paths, configuration: configuration
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in self?.updateTranscription(id, status: .running(progress)) }
                }
                guard let transcriptURL else {
                    throw GatoChismosoError.transcriptionFailed("El proveedor no devolvio un transcript.")
                }
                self?.completeTranscription(id, transcriptURL: transcriptURL)
            } catch is CancellationError {
                self?.updateTranscription(id, status: .cancelled)
                self?.retainCheckpoint(for: result, configuration: configuration)
            } catch {
                self?.failTranscription(id, error: error)
            }
            self?.transcriptionTasks[id] = nil
        }
        transcriptionTasks[id] = task
    }

    private func retainCheckpoint(for result: RecordingResult, configuration: RecordingConfiguration) {
        let base = result.audioURL.deletingPathExtension().lastPathComponent
        guard let paths = try? RecordingPaths(recordingsDirectory: result.audioURL.deletingLastPathComponent(),
                                               transcriptsDirectory: configuration.transcriptsDirectory, baseName: base),
              let saved = try? IncrementalTranscript.checkpoint(paths) else { return }
        if let current = lastResult, current.audioURL == result.audioURL {
            lastResult = current.withTranscript(paths.transcriptTXT)
            partialTranscriptURL = paths.transcriptTXT
            partialThrough = saved.end
        }
        updateHealthFile(for: result, transcriptURL: paths.transcriptTXT, warnings: nil, provider: configuration.provider)
    }

    private func updateTranscription(_ id: UUID, status: TranscriptionJobState.Status) {
        guard let index = transcriptionJobs.firstIndex(where: { $0.id == id }) else { return }
        switch transcriptionJobs[index].status {
        case .completed, .failed, .cancelled:
            return
        case .running:
            break
        }
        transcriptionJobs[index].status = status
    }

    private func completeTranscription(_ id: UUID, transcriptURL: URL) {
        guard let index = transcriptionJobs.firstIndex(where: { $0.id == id }) else { return }
        let result = transcriptionJobs[index].result.withTranscript(transcriptURL)
        transcriptionJobs[index].status = .completed(transcriptURL)
        jobConfigurations[id] = nil
        if lastResult?.audioURL == result.audioURL {
            lastResult = result
            statusText = "Audio y transcript guardados"
            partialTranscriptURL = nil
            partialStatus = nil
            partialThrough = 0
        }
        updateHealthFile(for: result, transcriptURL: transcriptURL, warnings: result.warnings, provider: transcriptionJobs[index].provider)
        notifyTranscriptionCompletion(
            transcriptURL,
            conversationTitle: result.conversationTitle
        )
    }

    private func failTranscription(_ id: UUID, error: Error) {
        guard let index = transcriptionJobs.firstIndex(where: { $0.id == id }) else { return }
        let message = error.localizedDescription
        let original = transcriptionJobs[index].result
        let warnings = original.warnings + [message]
        transcriptionJobs[index].status = .failed(message)
        let expected = jobConfigurations[id]?.transcriptsDirectory
            .appendingPathComponent(original.audioURL.deletingPathExtension().lastPathComponent + "-raw.txt")
        let surviving = expected.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? original.transcriptURL
        if lastResult?.audioURL == original.audioURL {
            lastResult = original.withTranscript(surviving, warnings: warnings)
            if let surviving { partialTranscriptURL = surviving }
            liveWarning = warnings.joined(separator: "\n")
        }
        if let configuration = jobConfigurations[id] { retainCheckpoint(for: original, configuration: configuration) }
        updateHealthFile(for: original, transcriptURL: surviving, warnings: warnings)
    }

    private func updateHealthFile(
        for result: RecordingResult,
        transcriptURL: URL?,
        warnings: [String]?,
        provider: TranscriptionProvider? = nil
    ) {
        do {
            let data = try Data(contentsOf: result.healthURL)
            guard var payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            payload["transcript"] = (transcriptURL?.path as Any?) ?? NSNull()
            if let warnings { payload["warnings"] = warnings }
            if let provider { payload["provider"] = provider.rawValue }
            let updated = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try FileProtection.write(updated, to: result.healthURL)
        } catch {
            liveWarning = [liveWarning, "No pude actualizar el archivo de salud: \(error.localizedDescription)"]
                .compactMap { $0 }
                .joined(separator: "\n")
        }
    }

    private func notifyAudioCompletion(_ result: RecordingResult) {
        let content = UNMutableNotificationContent()
        let name = result.conversationTitle ?? result.audioURL.lastPathComponent
        if let warning = result.warnings.first {
            // A one-sided recording must not look like a normal one when the window is closed.
            content.title = "Audio guardado con avisos"
            content.body = "\(name): \(warning)"
            if #available(macOS 12.0, *) { content.interruptionLevel = .timeSensitive }
        } else {
            content.title = "Audio guardado"
            content.body = name
        }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    private func notifyTranscriptionCompletion(
        _ transcriptURL: URL,
        conversationTitle: String?
    ) {
        let content = UNMutableNotificationContent()
        content.title = "Transcript listo"
        content.body = conversationTitle ?? transcriptURL.lastPathComponent
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }

    private func recordingArtifactsExist(baseName: String) -> Bool {
        let candidates = [
            settings.recordingsDirectory.appendingPathComponent(baseName + ".m4a"),
            settings.recordingsDirectory.appendingPathComponent(baseName + "-health.json"),
            settings.transcriptsDirectory.appendingPathComponent(baseName + "-raw.txt"),
            settings.transcriptsDirectory.appendingPathComponent(baseName + "-transcription.json")
        ]
        return candidates.contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func renamedResult(
        _ original: RecordingResult,
        using rename: ConversationRenameResult
    ) -> RecordingResult {
        let baseName = rename.baseName
        let directory = (rename.audioURL ?? original.healthURL).deletingLastPathComponent()
        let microphoneURL = directory
            .appendingPathComponent(baseName + "-mic.m4a")
        let systemAudioURL = directory
            .appendingPathComponent(baseName + "-system.m4a")
        let healthURL = directory
            .appendingPathComponent(baseName + "-health.json")
        return RecordingResult(
            audioURL: rename.audioURL ?? original.audioURL,
            microphoneURL: FileManager.default.fileExists(atPath: microphoneURL.path) ? microphoneURL : nil,
            systemAudioURL: FileManager.default.fileExists(atPath: systemAudioURL.path) ? systemAudioURL : nil,
            transcriptURL: rename.transcriptURL,
            healthURL: FileManager.default.fileExists(atPath: healthURL.path) ? healthURL : original.healthURL,
            warnings: original.warnings,
            conversationTitle: rename.title,
            recordingIdentifier: rename.recordingIdentifier
        )
    }
}
