import AppKit
import AVFoundation
import CoreGraphics
import SwiftUI

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

private extension HealthLevel {
    var ink: Color {
        switch self {
        case .ready: return GatoStyle.success
        case .warning: return GatoStyle.warning
        case .blocked: return GatoStyle.problem
        }
    }
}

struct HealthBadge: View {
    let level: HealthLevel
    let title: String

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(level.ink)
                .frame(width: 8, height: 8)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .foregroundStyle(level.ink)
        .background(level.ink.opacity(0.10))
        .clipShape(Capsule())
    }
}

struct MainView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    let openSettings: () -> Void
    let openTranscript: (URL) -> Void
    let openTranscriptLibrary: () -> Void
    let renamePreviousRecording: () -> Void
    @StateObject private var library = RecordingLibraryModel()
    @State private var section = "record"
    @State private var query = ""
    @State private var libraryFilter: LibraryFilter = .all
    @State private var showHealth = false
    @State private var audioSelection: SavedConversation?

    private enum LibraryFilter: String, CaseIterable {
        case all = "Todas", text = "Con texto", audio = "Solo audio"
        func includes(_ entry: SavedConversation) -> Bool {
            switch self {
            case .all: return true
            case .text: return entry.transcriptURL != nil
            case .audio: return entry.transcriptURL == nil
            }
        }
    }

    private var visibleConversations: [SavedConversation] {
        library.conversations.filter { $0.matches(query) && libraryFilter.includes($0) }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    if section == "record" { recordingWorkspace }
                    else { libraryWorkspace }
                }
                .padding(28)
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 800, minHeight: 580)
        .background(GatoStyle.canvas)
        .tint(GatoStyle.accent)
        .task { library.refresh(settings: settings) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            library.refresh(settings: settings)
        }
        .onReceive(NotificationCenter.default.publisher(for: .gatoLibraryChanged)) { _ in
            library.refresh(settings: settings)
        }
        .onChange(of: model.phase) { phase in
            if phase == .complete { library.refresh(settings: settings) }
            if phase == .recording || phase == .starting { section = "record" }
        }
        .onChange(of: model.transcriptionJobs.filter { !$0.isActive }.count) { _ in library.refresh(settings: settings) }
        .sheet(isPresented: namingSheetBinding) {
            ConversationNameSheet(
                start: { model.startRecording(named: $0) },
                cancel: { model.cancelRecordingNameRequest() }
            )
        }
        .sheet(item: $audioSelection) { entry in
            ConversationAudioSheet(entry: entry, blocked: model.isRecording || model.phase.isBusy,
                                   close: { audioSelection = nil })
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 9) {
                Image(nsImage: GatoStyle.icon).resizable().scaledToFit()
                    .frame(width: 31, height: 31).clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                Text("Gato Chismoso").font(.system(size: 17, weight: .bold, design: .rounded))
            }.padding(.horizontal, 9)
            VStack(spacing: 2) {
                navigationButton("Grabar", icon: "waveform", value: "record")
                navigationButton("Biblioteca", icon: "rectangle.stack", value: "library")
                Button(action: openTranscriptLibrary) {
                    HStack {
                        Label("Transcripciones", systemImage: "text.alignleft")
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.caption2)
                    }.padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Spacer()
            if model.isRecording || model.phase.isBusy {
                VStack(alignment: .leading, spacing: 8) {
                    Label(model.phase.title, systemImage: model.isRecording ? "record.circle" : "clock")
                        .foregroundStyle(model.isRecording ? GatoStyle.problem : GatoStyle.link)
                    Text(model.activeConversationTitle ?? "Conversación").lineLimit(2)
                    Text(GatoStyle.duration(model.elapsed)).monospacedDigit().foregroundStyle(.secondary)
                    if model.isRecording {
                        Button("Detener y guardar") { model.stopRecording() }.controlSize(.small)
                    }
                }.font(.system(size: 12, weight: .medium)).padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(GatoStyle.fill).clipShape(RoundedRectangle(cornerRadius: 12))
            }
            VStack(alignment: .leading, spacing: 14) {
                Button(action: openSettings) { Label("Ajustes", systemImage: "gearshape") }.buttonStyle(.plain)
                Toggle("Mantener encima", isOn: $settings.alwaysOnTop).toggleStyle(.switch).controlSize(.mini)
                Label("Audio guardado en tu Mac", systemImage: "internaldrive")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }.font(.system(size: 12)).padding(.horizontal, 10)
        }
        .padding(.horizontal, 10).padding(.vertical, 20).frame(width: 202)
        .background(GatoStyle.sidebar)
    }

    private func navigationButton(_ title: String, icon: String, value: String) -> some View {
        Button { section = value } label: {
            HStack {
                Label(title, systemImage: icon)
                Spacer()
                if value == "library" && !library.conversations.isEmpty {
                    Text("\(library.conversations.count)").font(.caption).monospacedDigit()
                }
            }
            .font(.system(size: 13, weight: section == value ? .semibold : .regular))
            .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
            .background(section == value ? GatoStyle.selection : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .foregroundStyle(section == value ? GatoStyle.link : .primary)
        .accessibilityAddTraits(section == value ? .isSelected : [])
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(section == "record" ? "Mesa de grabación" : "Biblioteca")
                    .font(GatoStyle.heading).accessibilityAddTraits(.isHeader)
                Text(section == "record"
                     ? (settings.provider == .none ? "Audio local · Transcripción desactivada" : "Transcripción con " + settings.provider.displayName)
                     : "Grabaciones y transcripciones guardadas en tu Mac.")
                    .font(.system(size: 15)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button {
                model.refreshConfiguration()
                showHealth.toggle()
            } label: { HealthBadge(level: model.overallHealth, title: model.isRecording ? "Configuración" : model.healthTitle) }
                .buttonStyle(.plain)
                .accessibilityLabel("Estado de configuración: \(model.healthTitle)")
                .popover(isPresented: $showHealth, arrowEdge: .bottom) {
                    HealthPopover(checks: model.healthChecks, openSettings: openSettings)
                }
            if section == "library" {
                Button { section = "record"; model.requestRecordingStart() } label: {
                    Label("Nueva grabación", systemImage: "plus")
                }.disabled(!model.canStartRecording)
            }
        }
    }

    private var recordingWorkspace: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let error = model.lastError { MessageBand(icon: "exclamationmark.triangle.fill", text: error, color: GatoStyle.problem) }
            if let warning = model.liveWarning { MessageBand(icon: "waveform.badge.exclamationmark", text: warning, color: GatoStyle.warning) }
            RecordingDesk(model: model)
            if model.isRecording || model.partialTranscriptURL != nil || model.partialStatus != nil {
                CallJournal(model: model, openTranscript: openTranscript, openSettings: openSettings)
            }

            messageArea

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Conversaciones recientes").font(GatoStyle.subheading).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Ver biblioteca") { section = "library" }.buttonStyle(.plain).foregroundStyle(GatoStyle.link)
                }
                if library.loading && library.conversations.isEmpty { ProgressView("Leyendo biblioteca…").padding() }
                else if library.conversations.isEmpty { libraryEmpty }
                else {
                    VStack(spacing: 0) {
                        ForEach(Array(library.conversations.prefix(4))) { entry in
                            conversationRow(entry)
                            if entry.id != library.conversations.prefix(4).last?.id { Divider().padding(.leading, 44) }
                        }
                    }.padding(.horizontal, 16).modifier(GatoSurface())
                }
            }
        }
    }

    private var libraryWorkspace: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Buscar una conversación", text: $query).textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                            .accessibilityLabel("Borrar búsqueda de conversaciones")
                    }
                }.padding(11).background(GatoStyle.surface).clipShape(RoundedRectangle(cornerRadius: 9))
                Picker("Mostrar", selection: $libraryFilter) {
                    ForEach(LibraryFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Button { library.refresh(settings: settings) } label: { Image(systemName: "arrow.clockwise") }
                    .help("Actualizar biblioteca").accessibilityLabel("Actualizar biblioteca")
            }
            if let error = library.error {
                MessageBand(icon: "exclamationmark.triangle", text: error, color: GatoStyle.problem)
            }
            if library.loading && library.conversations.isEmpty { ProgressView("Leyendo biblioteca…").padding() }
            else if library.conversations.isEmpty { libraryEmpty }
            else if visibleConversations.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.largeTitle).foregroundStyle(.secondary)
                    Text("No encontramos esa conversación").font(.headline)
                    Button("Limpiar filtros") { query = ""; libraryFilter = .all }
                }.frame(maxWidth: .infinity).padding(40)
            } else {
                Text(visibleConversations.count == 1 ? "1 conversación" : "\(visibleConversations.count) conversaciones").font(.caption).foregroundStyle(.secondary)
                ForEach(months, id: \.key) { month in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(month.key.formatted(.dateTime.month(.wide).year().locale(Locale(identifier: "es")))).font(GatoStyle.subheading)
                            .accessibilityAddTraits(.isHeader)
                        LazyVStack(spacing: 0) {
                            ForEach(month.value) { entry in
                                conversationRow(entry)
                                if entry.id != month.value.last?.id { Divider().padding(.leading, 44) }
                            }
                        }.padding(.horizontal, 16).modifier(GatoSurface())
                    }
                }
            }
            HStack {
                Button("Abrir carpeta de audio") { model.openRecordings() }
                Button("Todas las transcripciones", action: openTranscriptLibrary)
                Spacer()
                Button("Renombrar grabación", action: renamePreviousRecording)
                    .disabled(model.isRecording || model.phase.isBusy || model.hasActiveTranscriptions)
            }.font(.system(size: 11))
        }
    }

    private var months: [(key: Date, value: [SavedConversation])] {
        let calendar = Calendar.current
        return Dictionary(grouping: visibleConversations) { entry in
            calendar.dateInterval(of: .month, for: entry.date)?.start ?? entry.date
        }.sorted { $0.key > $1.key }
    }

    private var libraryEmpty: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(library.error == nil ? "Aquí empieza tu biblioteca" : "Biblioteca no disponible").font(.headline)
            Text(library.error ?? "Tus conversaciones aparecerán aquí cuando guardes la primera grabación.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).modifier(GatoCard())
    }

    private func conversationRow(_ entry: SavedConversation) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "waveform").font(.system(size: 15)).foregroundStyle(.secondary)
                .frame(width: 30, height: 30).background(GatoStyle.fill).clipShape(RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.title).font(.system(size: 14, weight: .semibold)).lineLimit(1).help(entry.title)
                HStack(spacing: 7) {
                    Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                    if let duration = entry.duration { Text("·"); Text(GatoStyle.duration(duration)).monospacedDigit() }
                    if entry.warningCount > 0 {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(GatoStyle.warning)
                            .help("La captura tiene advertencias. Consulta su informe de audio.")
                    }
                }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let transcript = entry.transcriptURL {
                Button("Leer") { openTranscript(transcript) }.controlSize(.small)
                    .accessibilityLabel("Leer \(entry.title)")
            } else { Text("Solo audio").font(.caption).foregroundStyle(.secondary) }
            if let audio = entry.audioURL {
                Button { audioSelection = entry } label: { Image(systemName: "play.circle") }
                    .buttonStyle(.borderless).foregroundStyle(GatoStyle.link)
                    .help("Escuchar audio").accessibilityLabel("Escuchar \(entry.title)")
                    .disabled(model.isRecording || model.phase.isBusy)
                Button { NSWorkspace.shared.activateFileViewerSelecting([audio]) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("Mostrar audio en Finder").accessibilityLabel("Mostrar audio de \(entry.title)")
            }
        }.padding(.vertical, 11)
        .contextMenu {
            if let transcript = entry.transcriptURL { Button("Leer transcripción") { openTranscript(transcript) } }
            if let audio = entry.audioURL { Button("Mostrar audio") { NSWorkspace.shared.activateFileViewerSelecting([audio]) } }
            Button("Ver informe de captura") { NSWorkspace.shared.activateFileViewerSelecting([entry.id]) }
        }
    }

    @ViewBuilder private var messageArea: some View {
        ForEach(model.visibleTranscriptionJobs) { job in
            TranscriptionProgressCard(job: job, cancel: { model.cancelTranscription(job.id) },
                                      dismiss: { model.dismissTranscriptionNotice(job.id) },
                                      retry: { model.retryTranscription(job.id) })
        }
        if let result = model.lastResult {
            HStack {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(GatoStyle.success)
                VStack(alignment: .leading, spacing: 3) {
                    Text(result.conversationTitle ?? "Conversación guardada").font(.system(size: 13, weight: .semibold))
                    Text("Audio guardado en tu Mac").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let transcript = result.transcriptURL { Button("Leer transcripción") { openTranscript(transcript) } }
                Button("Ver audio") { NSWorkspace.shared.activateFileViewerSelecting([result.audioURL]) }
            }.modifier(GatoCard())
        }
    }

    private var namingSheetBinding: Binding<Bool> {
        Binding(get: { model.isNamingConversation }, set: { if !$0 { model.cancelRecordingNameRequest() } })
    }
}

private struct ConversationNameSheet: View {
    let start: (String) -> Void
    let cancel: () -> Void

    @State private var title = ""
    @FocusState private var titleFocused: Bool

    private var normalizedTitle: String {
        ConversationName.normalizedTitle(title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Nueva conversación")
                    .font(.title2.weight(.semibold))
                Text("Ponle un nombre para encontrarla después. Grabarás tu micrófono y el audio de la Mac.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("Nombre de la conversación")
                    .font(.system(size: 12, weight: .medium))
                TextField("Ej. Revisión del sitio con el equipo", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .focused($titleFocused)
                    .onSubmit(submitIfPossible)
                    .accessibilityLabel("Nombre de la conversación")
                    .accessibilityHint("Este nombre identificara el audio y el transcript")
            }

            HStack {
                Spacer()
                Button("Cancelar", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Empezar a grabar", action: submitIfPossible)
                    .keyboardShortcut(.defaultAction)
                    .disabled(normalizedTitle.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 460)
        .background(GatoStyle.canvas)
        .tint(GatoStyle.accent)
        .interactiveDismissDisabled()
        .onAppear { titleFocused = true }
        .onExitCommand(perform: cancel)
    }

    private func submitIfPossible() {
        guard !normalizedTitle.isEmpty else { return }
        start(normalizedTitle)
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
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct TranscriptionProgressCard: View {
    let job: TranscriptionJobState
    let cancel: () -> Void
    let dismiss: () -> Void
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if job.canCancel {
                    Button("Cancelar", action: cancel)
                        .controlSize(.small)
                } else {
                    switch job.status {
                    case .failed, .cancelled:
                        Button("Reintentar", action: retry).controlSize(.small)
                    default:
                        EmptyView()
                    }
                    Button("Ocultar", action: dismiss)
                        .controlSize(.small)
                }
            }
            if let fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .accessibilityValue("\(Int(fraction * 100)) por ciento")
            } else if job.isActive {
                ProgressView()
                    .progressViewStyle(.linear)
                    .accessibilityLabel(title)
            }
        }
        .padding(10)
        .background(color.opacity(0.11))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        switch job.status {
        case .running(let progress):
            switch progress {
            case .preparing: return "Preparando transcripcion"
            case .uploading: return "Subiendo a \(job.provider.displayName)"
            case .waitingForServer: return "\(job.provider.displayName) esta transcribiendo"
            case .finalizing: return "Preparando transcript"
            case .completed: return "Transcript listo"
            }
        case .completed: return "Transcript listo"
        case .failed: return "La transcripcion fallo"
        case .cancelled: return "Transcripcion cancelada"
        }
    }

    private var detail: String {
        switch job.status {
        case .running(let progress):
            switch progress {
            case .preparing:
                return conversationName
            case .uploading(let fraction):
                return "\(conversationName) · \(Int(max(0, min(1, fraction)) * 100))% enviado"
            case .waitingForServer(let elapsed):
                return "\(conversationName) · Procesamiento remoto · \(formatElapsed(elapsed))"
            case .finalizing:
                return "\(conversationName) · Guardando texto y datos"
            case .completed:
                return conversationName
            }
        case .completed:
            return conversationName
        case .failed(let message):
            return "\(conversationName) · \(message)"
        case .cancelled:
            return "\(conversationName) · El audio permanece guardado."
        }
    }

    private var conversationName: String {
        job.result.conversationTitle ?? job.result.audioURL.lastPathComponent
    }

    private var fraction: Double? {
        guard case .running(let progress) = job.status else { return nil }
        switch progress {
        case .uploading(let fraction): return max(0, min(1, fraction))
        case .completed: return 1
        default: return nil
        }
    }

    private var icon: String {
        switch job.status {
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .running: return "text.bubble.fill"
        }
    }

    private var color: Color {
        switch job.status {
        case .failed: return GatoStyle.problem
        case .cancelled: return .secondary
        case .completed: return GatoStyle.success
        case .running: return GatoStyle.link
        }
    }

    private func formatElapsed(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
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
                        .fill(check.level.ink)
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
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 18) {
                    Image(nsImage: GatoStyle.icon).resizable().frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 18)).accessibilityHidden(true)
                    Text("Gato Chismoso").font(GatoStyle.subheading)
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(["Bienvenida", "Permisos", "Carpetas", "Transcripción", "Resumen"].enumerated()), id: \.offset) { index, label in
                            Label(label, systemImage: index < step ? "checkmark.circle.fill" : (index == step ? "circle.inset.filled" : "circle"))
                                .font(.system(size: 12, weight: index == step ? .bold : .regular))
                                .foregroundStyle(index == step ? GatoStyle.link : .secondary)
                        }
                    }
                    Spacer()
                }
                .padding(22).frame(width: 180, alignment: .leading).background(GatoStyle.sidebar)
                Divider()
                VStack(alignment: .leading, spacing: 16) {
                    Text(title).font(.system(size: 27, weight: .bold, design: .rounded))
                    Text(subtitle).font(.system(size: 14)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    content.frame(maxWidth: .infinity, alignment: .leading).modifier(GatoCard())
                    Spacer(minLength: 0)
                }.padding(22).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            Divider()
            footer
        }
        .frame(width: 700, height: 390)
        .background(GatoStyle.canvas)
        .tint(GatoStyle.accent)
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

    @ViewBuilder
    private var content: some View {
        switch step {
        case 0:
            VStack(alignment: .leading, spacing: 13) {
                Label("Tu voz por el micrófono", systemImage: "mic")
                Divider()
                Label("El otro lado de la llamada por la Mac", systemImage: "desktopcomputer")
            }.font(.system(size: 13, weight: .medium))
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
                    Toggle("Completar la transcripción al detener la grabación", isOn: $settings.transcribeOnStop)
                    HStack {
                        SecureField("API key", text: $apiKey)
                            .textFieldStyle(.roundedBorder)
                        Button("Guardar y verificar") { saveAndVerifyKey() }
                    }
                    if let keyStatus {
                        Text(keyStatus)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(keyStatus == "Clave verificada" ? GatoStyle.success : GatoStyle.problem)
                    }
                }
            }
        default:
            HStack(spacing: 12) {
                HealthBadge(level: model.overallHealth, title: model.healthTitle)
                Text(model.overallHealth == .blocked
                    ? "Vuelve atras y corrige lo obligatorio antes de empezar."
                    : "Gato Chismoso esta preparado para su primera grabacion.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    ForEach(0...lastStep, id: \.self) { index in
                        Circle()
                            .fill(index == step ? GatoStyle.accent : Color(nsColor: .separatorColor))
                            .frame(width: 7, height: 7)
                    }
                    .accessibilityHidden(true)
                }
                Text("Paso \(step + 1) de \(lastStep + 1)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if step > 0 {
                Button("Atras") { step -= 1 }
            }
            Button(step == lastStep ? "Empezar" : "Siguiente") {
                advance()
            }
            .buttonStyle(GatoPrimaryButton())
            .disabled(step == lastStep && model.overallHealth == .blocked)
        }
        .padding(.horizontal, 22)
        .frame(height: 64)
    }

    private var title: String {
        switch step {
        case 0: return "Prepara tu grabador"
        case 1: return "Permisos de captura"
        case 2: return "Carpetas de destino"
        case 3: return "Transcripción"
        default: return "Todo preparado"
        }
    }

    private var subtitle: String {
        switch step {
        case 0: return "Gato conserva las dos pistas de cada conversación y las reúne en un audio para escucharlo después."
        case 1: return "macOS pide dos permisos separados. Gato Chismoso nunca guarda video de tu pantalla."
        case 2: return "Elige dónde guardar el audio y las transcripciones."
        case 3: return "Las claves se guardan de forma privada en esta Mac y nunca se incluyen en las grabaciones."
        default: return "Desde ahora puedes abrir la ventana o empezar a grabar desde el gato de la barra de menu."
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
                .foregroundStyle(ready ? GatoStyle.success : GatoStyle.warning)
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
            Image(systemName: "folder").foregroundStyle(.secondary)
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

    private enum SectionTab: String, CaseIterable {
        case general = "General", transcription = "Transcripción", health = "Estado"
    }
    @State private var tab: SectionTab = .general

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(nsImage: GatoStyle.icon).resizable().frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityHidden(true)
                Text("Ajustes").font(.system(size: 25, weight: .bold, design: .rounded))
                Spacer()
            }
            Picker("Sección de ajustes", selection: $tab) {
                ForEach(SectionTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            Group {
                switch tab {
                case .general: generalTab
                case .transcription: transcriptionTab
                case .health: healthTab
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(20)
        .frame(width: 640, height: 560)
        .background(GatoStyle.canvas)
        .tint(GatoStyle.accent)
        .onAppear { model.refreshConfiguration() }
        .onChange(of: tab) { tab in
            if tab == .transcription { loadAPIKey() }
        }
        .onChange(of: settings.provider) { _ in
            if tab == .transcription { loadAPIKey() }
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
                .accessibilityLabel("Microfono")
                .disabled(model.isRecording || model.phase.isBusy)
                Toggle("Mantener la ventana encima", isOn: $settings.alwaysOnTop)
            }
            Section("Apariencia") {
                Picker("Tema", selection: $settings.appearancePreference) {
                    Text("Sistema").tag("system")
                    Text("Claro").tag("light")
                    Text("Oscuro").tag("dark")
                }.pickerStyle(.segmented)
            }
            Section {
                Button("Repetir tutorial", action: repeatTutorial)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
                Toggle("Completar la transcripción al detener la grabación", isOn: $settings.transcribeOnStop)
                SecureField("API key", text: $apiKey)
                HStack {
                    Button("Guardar") { saveKey() }
                    Button("Guardar y verificar") { saveAndVerifyKey() }
                    Spacer()
                    if let keyStatus {
                        Text(keyStatus)
                            .font(.system(size: 11))
                            .foregroundStyle(keyStatus == "Clave verificada" ? GatoStyle.success : GatoStyle.problem)
                    }
                }
            }
            TextField("Idioma", text: $settings.language)
            Picker("Cantidad de speakers", selection: $settings.expectedSpeakers) {
                Text("Automatica").tag(Int?.none)
                ForEach(1...16, id: \.self) { count in
                    Text("\(count)").tag(Int?.some(count))
                }
            }
            Text("Automatica funciona mejor cuando alguien se suma o sale durante la reunion.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
                        .foregroundStyle(check.level.ink)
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
        guard settings.provider.requiresAPIKey else { return }
        do {
            try settings.saveAPIKey(apiKey, for: settings.provider)
            keyStatus = "Verificando..."
        } catch {
            keyStatus = error.localizedDescription
            return
        }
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
