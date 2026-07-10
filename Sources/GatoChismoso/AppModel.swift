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
    @Published var microphones: [AudioDevice] = []

    private var recorder: GatoRecorder?
    private var meterTimer: Timer?
    private var warnedAboutMicrophone = false
    private var warnedAboutSystem = false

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
        healthChecks = checks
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

    func startRecording() {
        guard phase == .idle || phase == .complete || phase == .failed else { return }
        lastError = nil
        liveWarning = nil
        lastResult = nil
        warnedAboutMicrophone = false
        warnedAboutSystem = false
        phase = .starting
        statusText = "Preparando fuentes..."

        Task {
            do {
                let recorder = try GatoRecorder(configuration: settings.makeRecordingConfiguration())
                self.recorder = recorder
                try await recorder.start { [weak self] status in
                    DispatchQueue.main.async { self?.statusText = status }
                }
                phase = .recording
                statusText = "Grabando"
                startMeterTimer()
            } catch {
                recorder = nil
                phase = .failed
                statusText = "No pude empezar"
                lastError = error.localizedDescription
                refreshConfiguration()
            }
        }
    }

    func stopRecording() {
        guard phase == .recording, let recorder else { return }
        phase = .processing
        statusText = "Cerrando grabacion..."
        stopMeterTimer()

        Task {
            do {
                let result = try await recorder.stop { [weak self] status in
                    DispatchQueue.main.async { self?.statusText = status }
                }
                self.recorder = nil
                lastResult = result
                liveWarning = result.warnings.isEmpty ? nil : result.warnings.joined(separator: "\n")
                phase = .complete
                statusText = result.transcriptURL == nil ? "Audio guardado" : "Audio y transcript guardados"
                notifyCompletion(result)
            } catch {
                self.recorder = nil
                phase = .failed
                statusText = "La grabacion termino con un problema"
                lastError = error.localizedDescription
            }
            refreshConfiguration()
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
    }

    func openRecordings() {
        NSWorkspace.shared.open(settings.recordingsDirectory)
    }

    func openTranscripts() {
        NSWorkspace.shared.open(settings.transcriptsDirectory)
    }

    private func startMeterTimer() {
        stopMeterTimer()
        updateMeters()
        meterTimer = Timer.scheduledTimer(
            timeInterval: 0.12,
            target: self,
            selector: #selector(meterTimerDidFire),
            userInfo: nil,
            repeats: true
        )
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
        if !microphoneFlowing, !warnedAboutMicrophone {
            warnedAboutMicrophone = true
            liveWarning = "El microfono dejo de enviar audio. La grabacion de la Mac sigue activa."
            urgentWarning = liveWarning
        }
        if !systemFlowing, !warnedAboutSystem {
            warnedAboutSystem = true
            liveWarning = "El audio de la Mac se desconecto. Tu microfono sigue grabandose."
            urgentWarning = liveWarning
        }
    }

    private func directoryCheck(id: String, title: String, url: URL) -> HealthCheck {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return HealthCheck(id: id, title: title, detail: url.path, level: .ready)
        } catch {
            return HealthCheck(id: id, title: title, detail: "No puedo escribir en esta carpeta", level: .blocked)
        }
    }

    private func openPrivacyPane(_ anchor: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }

    private func notifyCompletion(_ result: RecordingResult) {
        let content = UNMutableNotificationContent()
        content.title = "Gato Chismoso termino"
        content.body = result.transcriptURL == nil
            ? result.audioURL.lastPathComponent
            : "Audio y transcript guardados"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        )
    }
}
