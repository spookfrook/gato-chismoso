import AppKit
import AVFoundation
import CoreGraphics
import SwiftUI

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

private extension Color {
    static let gatoCyan = Color(red: 0.02, green: 0.57, blue: 0.70)
    static let gatoYellow = Color(red: 0.96, green: 0.68, blue: 0.03)
    static let gatoRed = Color(red: 0.88, green: 0.16, blue: 0.12)
    static let gatoViolet = Color(red: 0.34, green: 0.20, blue: 0.55)
}

private enum BrandImage {
    static func load(_ name: String) -> NSImage {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url) else {
            return NSImage(size: NSSize(width: 1, height: 1))
        }
        return image
    }
}

struct HealthBadge: View {
    let level: HealthLevel
    let title: String

    private var color: Color {
        switch level {
        case .ready: return .green
        case .warning: return .gatoYellow
        case .blocked: return .gatoRed
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }
}

struct MainView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    let openSettings: () -> Void
    @State private var showHealth = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            recordingArea
            Divider()
            sourcesArea
            messageArea
            Spacer(minLength: 12)
            bottomBar
        }
        .frame(minWidth: 520, idealWidth: 560, maxWidth: 620, minHeight: 540, idealHeight: 590)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: BrandImage.load("gato-chismoso-icon"))
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("Gato Chismoso")
                    .font(.system(size: 20, weight: .bold))
                Text(model.statusText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                model.refreshConfiguration()
                showHealth.toggle()
            } label: {
                HealthBadge(level: model.overallHealth, title: model.healthTitle)
            }
            .buttonStyle(.plain)
            .help("Estado de configuracion")
            .popover(isPresented: $showHealth, arrowEdge: .bottom) {
                HealthPopover(checks: model.healthChecks, openSettings: openSettings)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 72)
    }

    private var recordingArea: some View {
        VStack(spacing: 10) {
            Text(model.phase.title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(model.phase == .recording ? Color.gatoRed : .primary)
            Text(formatDuration(model.elapsed))
                .font(.system(size: 36, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .frame(height: 44)

            Button(action: primaryAction) {
                ZStack {
                    Circle()
                        .fill(buttonColor)
                        .frame(width: 88, height: 88)
                        .shadow(color: buttonColor.opacity(0.24), radius: 10, y: 4)
                    if model.phase.isBusy {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                    } else {
                        Image(systemName: model.isRecording ? "stop.fill" : "record.circle.fill")
                            .font(.system(size: model.isRecording ? 30 : 38, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(model.phase.isBusy)
            .help(model.isRecording ? "Detener grabacion" : "Empezar grabacion")
            .keyboardShortcut(.space, modifiers: [])
        }
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity)
    }

    private var sourcesArea: some View {
        VStack(spacing: 0) {
            SourceMeter(
                icon: "mic.fill",
                title: "Tu microfono",
                device: model.microphoneName,
                level: model.microphoneLevel,
                isFlowing: model.phase == .recording ? model.microphoneFlowing : model.microphoneAuthorized,
                color: .gatoYellow
            )
            Divider().padding(.leading, 52)
            SourceMeter(
                icon: "desktopcomputer",
                title: "Audio de la Mac",
                device: model.systemOutputName,
                level: model.systemLevel,
                isFlowing: model.phase == .recording ? model.systemFlowing : model.systemAudioAuthorized,
                color: .gatoCyan
            )
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var messageArea: some View {
        if let error = model.lastError {
            MessageBand(icon: "exclamationmark.triangle.fill", text: error, color: .gatoRed)
                .padding(.horizontal, 20)
                .padding(.top, 10)
        } else if let warning = model.liveWarning {
            MessageBand(icon: "waveform.badge.exclamationmark", text: warning, color: .gatoYellow)
                .padding(.horizontal, 20)
                .padding(.top, 10)
        } else if let result = model.lastResult {
            HStack(spacing: 12) {
                Label("Guardado", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Spacer()
                Button("Ver audio") { NSWorkspace.shared.activateFileViewerSelecting([result.audioURL]) }
                if let transcript = result.transcriptURL {
                    Button("Ver transcript") { NSWorkspace.shared.activateFileViewerSelecting([transcript]) }
                }
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 20)
            .padding(.top, 10)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            Button {
                model.openRecordings()
            } label: {
                Image(systemName: "folder")
                    .frame(width: 26, height: 26)
            }
            .help("Abrir grabaciones")
            Button {
                model.openTranscripts()
            } label: {
                Image(systemName: "doc.text")
                    .frame(width: 26, height: 26)
            }
            .help("Abrir transcripts")
            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .frame(width: 26, height: 26)
            }
            .help("Configuracion")
            Spacer()
            Toggle("Mantener encima", isOn: $settings.alwaysOnTop)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12))
        }
        .padding(.horizontal, 18)
        .frame(height: 52)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
    }

    private var buttonColor: Color {
        if model.phase == .recording { return .gatoRed }
        if model.phase == .failed { return .gatoViolet }
        return .gatoRed
    }

    private func primaryAction() {
        if model.isRecording {
            model.stopRecording()
        } else {
            if model.phase == .complete || model.phase == .failed { model.reset() }
            model.startRecording()
        }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}

private struct SourceMeter: View {
    let icon: String
    let title: String
    let device: String
    let level: Float
    let isFlowing: Bool
    let color: Color

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    Text(device)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Circle()
                        .fill(isFlowing ? Color.green : Color.gatoRed)
                        .frame(width: 7, height: 7)
                }
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color(nsColor: .separatorColor).opacity(0.45))
                        Capsule()
                            .fill(color)
                            .frame(width: max(2, geometry.size.width * CGFloat(max(0, min(1, level)))))
                    }
                }
                .frame(height: 7)
            }
        }
        .frame(height: 64)
    }
}

private struct MessageBand: View {
    let icon: String
    let text: String
    let color: Color

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(color.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

private struct HealthPopover: View {
    let checks: [HealthCheck]
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Estado")
                .font(.system(size: 14, weight: .bold))
                .padding(.bottom, 8)
            ForEach(checks) { check in
                HStack(alignment: .top, spacing: 9) {
                    Circle()
                        .fill(color(check.level))
                        .frame(width: 8, height: 8)
                        .padding(.top, 4)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(check.title).font(.system(size: 12, weight: .semibold))
                        Text(check.detail)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(.vertical, 5)
            }
            Divider().padding(.vertical, 8)
            Button("Abrir configuracion", action: openSettings)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(14)
        .frame(width: 310)
    }

    private func color(_ level: HealthLevel) -> Color {
        switch level {
        case .ready: return .green
        case .warning: return .gatoYellow
        case .blocked: return .gatoRed
        }
    }
}

struct OnboardingView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    let onFinish: () -> Void

    @State private var step: Int
    @State private var apiKey = ""
    @State private var keyStatus: String?
    private let lastStep = 4

    init(model: AppModel, settings: SettingsStore, onFinish: @escaping () -> Void) {
        self.model = model
        self.settings = settings
        self.onFinish = onFinish
        _step = State(initialValue: settings.onboardingStep)
    }

    var body: some View {
        VStack(spacing: 0) {
            onboardingImage
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                Text(title)
                    .font(.system(size: 25, weight: .bold))
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                content
            }
            .padding(24)
            .frame(maxWidth: .infinity, minHeight: 245, maxHeight: 245, alignment: .topLeading)
            Divider()
            footer
        }
        .frame(width: 760, height: 630)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            model.refreshConfiguration()
            loadAPIKey()
        }
        .onChange(of: settings.provider) { _ in
            loadAPIKey()
            model.refreshConfiguration()
        }
        .onChange(of: step) { newStep in
            settings.onboardingStep = newStep
        }
    }

    private var onboardingImage: some View {
        ZStack {
            Color(nsColor: .controlBackgroundColor)
            Image(nsImage: BrandImage.load(imageName))
                .resizable()
                .scaledToFill()
                .frame(width: 760, height: 318)
                .clipped()
        }
        .frame(height: 318)
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case 0:
            HStack(spacing: 18) {
                Label("Tu voz", systemImage: "mic.fill")
                Label("Audio de la Mac", systemImage: "desktopcomputer")
                Label("Transcript automatico", systemImage: "doc.text.fill")
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.gatoViolet)
        case 1:
            VStack(spacing: 8) {
                PermissionRow(
                    title: "Microfono",
                    ready: model.microphoneAuthorized,
                    actionTitle: "Activar"
                ) {
                    Task { await model.requestMicrophonePermission() }
                }
                PermissionRow(
                    title: "Audio de la Mac",
                    ready: model.systemAudioAuthorized,
                    actionTitle: model.systemPermissionRequestStarted ? "Reabrir app" : "Activar"
                ) {
                    if model.systemPermissionRequestStarted {
                        model.relaunchApplication()
                    } else {
                        model.requestSystemAudioPermission()
                    }
                }
                if model.systemPermissionRequestStarted {
                    Text("Cuando termines en Ajustes, pulsa Reabrir app para aplicar el permiso.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        case 2:
            VStack(spacing: 9) {
                FolderRow(title: "Grabaciones", url: settings.recordingsDirectory) {
                    chooseFolder(current: settings.recordingsDirectory) { settings.recordingsDirectory = $0 }
                }
                FolderRow(title: "Transcripts", url: settings.transcriptsDirectory) {
                    chooseFolder(current: settings.transcriptsDirectory) { settings.transcriptsDirectory = $0 }
                }
            }
        case 3:
            VStack(alignment: .leading, spacing: 10) {
                Picker("Servicio", selection: $settings.provider) {
                    ForEach(TranscriptionProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .pickerStyle(.segmented)
                if settings.provider.requiresAPIKey {
                    HStack {
                        SecureField("API key", text: $apiKey)
                            .textFieldStyle(.roundedBorder)
                        Button("Guardar y verificar") { saveAndVerifyKey() }
                    }
                    if let keyStatus {
                        Text(keyStatus)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(keyStatus == "Clave verificada" ? Color.green : Color.gatoRed)
                    }
                }
            }
        default:
            HStack(spacing: 12) {
                HealthBadge(level: model.overallHealth, title: model.healthTitle)
                Text(model.overallHealth == .blocked
                    ? "Puedes terminar ahora y corregir lo pendiente desde Configuracion."
                    : "Gato Chismoso esta preparado para su primera grabacion.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            HStack(spacing: 6) {
                ForEach(0...lastStep, id: \.self) { index in
                    Circle()
                        .fill(index == step ? Color.gatoRed : Color(nsColor: .separatorColor))
                        .frame(width: 7, height: 7)
                }
            }
            Spacer()
            if step > 0 {
                Button("Atras") { step -= 1 }
            }
            Button(step == lastStep ? "Empezar" : "Siguiente") {
                advance()
            }
            .buttonStyle(.borderedProminent)
            .tint(.gatoRed)
        }
        .padding(.horizontal, 22)
        .frame(height: 64)
    }

    private var title: String {
        switch step {
        case 0: return "Hola, soy Gato Chismoso"
        case 1: return "Primero, necesito escuchar"
        case 2: return "Cada cosa en su lugar"
        case 3: return "Elige quien transcribe"
        default: return "Todo preparado"
        }
    }

    private var subtitle: String {
        switch step {
        case 0: return "Grabo ambos lados de tus llamadas y dejo el audio listo para encontrarlo despues."
        case 1: return "macOS pide dos permisos separados. Gato Chismoso nunca guarda video de tu pantalla."
        case 2: return "Ya elegi carpetas sensatas. Cambialas solo si prefieres guardar en otro lugar."
        case 3: return "Las claves se guardan de forma privada en esta Mac y nunca se incluyen en las grabaciones."
        default: return "Desde ahora puedes abrir la ventana o empezar a grabar desde el gato de la barra de menu."
        }
    }

    private var imageName: String {
        switch step {
        case 0: return "gato-chismoso-icon"
        case 1: return "onboarding-permissions"
        case 2, 3: return "onboarding-folders"
        default: return "onboarding-ready"
        }
    }

    private func advance() {
        if step == 3, settings.provider.requiresAPIKey, !apiKey.isEmpty {
            try? settings.saveAPIKey(apiKey, for: settings.provider)
        }
        model.refreshConfiguration()
        if step == lastStep {
            settings.onboardingCompleted = true
            settings.onboardingStep = 0
            onFinish()
        } else {
            step += 1
        }
    }

    private func loadAPIKey() {
        apiKey = settings.apiKey(for: settings.provider) ?? ""
        keyStatus = nil
    }

    private func saveAndVerifyKey() {
        do {
            try settings.saveAPIKey(apiKey, for: settings.provider)
            keyStatus = "Verificando..."
            Task {
                do {
                    try await TranscriptionService.verifyAPIKey(apiKey, provider: settings.provider)
                    keyStatus = "Clave verificada"
                } catch {
                    keyStatus = error.localizedDescription
                }
                model.refreshConfiguration()
            }
        } catch {
            keyStatus = error.localizedDescription
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let ready: Bool
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack {
            Image(systemName: ready ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ready ? Color.green : Color.gatoYellow)
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer()
            Text(ready ? "Listo" : "Pendiente")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            if !ready { Button(actionTitle, action: action) }
        }
        .frame(height: 34)
    }
}

private struct FolderRow: View {
    let title: String
    let url: URL
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill").foregroundStyle(Color.gatoYellow)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(url.path)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Cambiar", action: action)
        }
        .frame(height: 38)
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    let repeatTutorial: () -> Void

    @State private var apiKey = ""
    @State private var keyStatus: String?

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }
            transcriptionTab
                .tabItem { Label("Transcripcion", systemImage: "text.bubble") }
            healthTab
                .tabItem { Label("Estado", systemImage: "checkmark.circle") }
        }
        .padding(20)
        .frame(width: 620, height: 480)
        .onAppear {
            model.refreshConfiguration()
            loadAPIKey()
        }
        .onChange(of: settings.provider) { _ in
            loadAPIKey()
            model.refreshConfiguration()
        }
    }

    private var generalTab: some View {
        Form {
            Section("Carpetas") {
                FolderRow(title: "Grabaciones", url: settings.recordingsDirectory) {
                    chooseFolder(current: settings.recordingsDirectory) { settings.recordingsDirectory = $0 }
                    model.refreshConfiguration()
                }
                FolderRow(title: "Transcripts", url: settings.transcriptsDirectory) {
                    chooseFolder(current: settings.transcriptsDirectory) { settings.transcriptsDirectory = $0 }
                    model.refreshConfiguration()
                }
            }
            Section("Audio") {
                Picker("Microfono", selection: $settings.selectedMicrophoneID) {
                    Text("Automatico").tag(String?.none)
                    ForEach(model.microphones) { device in
                        Text(device.name).tag(String?.some(device.id))
                    }
                }
                Toggle("Mantener la ventana encima", isOn: $settings.alwaysOnTop)
            }
            Section {
                Button("Repetir tutorial", action: repeatTutorial)
            }
        }
        .formStyle(.grouped)
    }

    private var transcriptionTab: some View {
        Form {
            Picker("Servicio", selection: $settings.provider) {
                ForEach(TranscriptionProvider.allCases) { provider in
                    Text(provider.displayName).tag(provider)
                }
            }
            .pickerStyle(.segmented)
            if settings.provider.requiresAPIKey {
                SecureField("API key", text: $apiKey)
                HStack {
                    Button("Guardar") { saveKey() }
                    Button("Guardar y verificar") { saveAndVerifyKey() }
                    Spacer()
                    if let keyStatus {
                        Text(keyStatus)
                            .font(.system(size: 11))
                            .foregroundStyle(keyStatus == "Clave verificada" ? Color.green : Color.gatoRed)
                    }
                }
            }
            TextField("Idioma", text: $settings.language)
            Stepper("Speakers esperados: \(settings.expectedSpeakers)", value: $settings.expectedSpeakers, in: 1...16)
        }
        .formStyle(.grouped)
    }

    private var healthTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HealthBadge(level: model.overallHealth, title: model.healthTitle)
                Spacer()
                Button {
                    model.refreshConfiguration()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Volver a comprobar")
            }
            Divider()
            ForEach(model.healthChecks) { check in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: check.level == .ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(check.level == .ready ? Color.green : Color.gatoRed)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(check.title).font(.system(size: 13, weight: .semibold))
                        Text(check.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            HStack {
                Button("Ajustes de microfono") { model.openMicrophonePrivacy() }
                Button("Ajustes de pantalla") { model.openScreenPrivacy() }
            }
        }
        .padding(12)
    }

    private func loadAPIKey() {
        apiKey = settings.apiKey(for: settings.provider) ?? ""
        keyStatus = nil
    }

    private func saveKey() {
        do {
            try settings.saveAPIKey(apiKey, for: settings.provider)
            keyStatus = "Clave guardada"
            model.refreshConfiguration()
        } catch {
            keyStatus = error.localizedDescription
        }
    }

    private func saveAndVerifyKey() {
        saveKey()
        guard settings.provider.requiresAPIKey else { return }
        keyStatus = "Verificando..."
        Task {
            do {
                try await TranscriptionService.verifyAPIKey(apiKey, provider: settings.provider)
                keyStatus = "Clave verificada"
            } catch {
                keyStatus = error.localizedDescription
            }
            model.refreshConfiguration()
        }
    }
}

private func chooseFolder(current: URL, completion: (URL) -> Void) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.directoryURL = current
    panel.prompt = "Elegir"
    if panel.runModal() == .OK, let url = panel.url {
        completion(url)
    }
}
