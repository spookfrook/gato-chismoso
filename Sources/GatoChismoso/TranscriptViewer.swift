import AppKit
import Combine
import SwiftUI

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

@MainActor
final class TranscriptViewerWindowController {
    private var window: NSWindow?
    private var model: TranscriptViewerModel?
    private var audioWindow: NSWindow?
    private let audioMoment = LinkedRecordingAudio()
    private var linkGeneration = UUID()

    func openMoment(_ url: URL, transcriptsDirectory: URL, recordingsDirectory: URL,
                    renameBlocked: Bool = false, onRename: ((ConversationRenameResult) -> Void)? = nil) {
        guard let moment = RecordingMoment(url: url) else { return }
        let generation = UUID()
        linkGeneration = generation
        Task {
            let target = await Task.detached(priority: .userInitiated) {
                moment.resolve(recordings: recordingsDirectory, transcripts: transcriptsDirectory)
            }.value
            guard generation == linkGeneration else { return }
            if let transcript = target.transcript {
                audioMoment.playback.pause()
                show(transcriptsDirectory: transcriptsDirectory, recordingsDirectory: recordingsDirectory,
                     selecting: transcript, renameBlocked: renameBlocked, onRename: onRename)
                model?.requestMoment(moment, transcript: transcript)
            } else if let audio = target.audio {
                model?.playback.pause()
                audioMoment.blocked = renameBlocked
                audioMoment.playback.load(audio)
                audioMoment.playback.pause()
                audioMoment.playback.seek(to: moment.seconds)
                let files = try? await RecordingLibrary.discover(recordings: recordingsDirectory, transcripts: transcriptsDirectory)
                guard generation == linkGeneration else { return }
                let title = files?.first(where: { $0.audioURL == audio })?.title ?? audio.deletingPathExtension().lastPathComponent
                let linkedAudio = LinkedRecordingAudioView(audio: audio, title: title, model: audioMoment)
                let window = audioWindow ?? NSWindow()
                window.styleMask = [.titled, .closable, .miniaturizable]
                window.isReleasedWhenClosed = false
                window.title = "Audio · Gato Chismoso"
                window.contentViewController = NSHostingController(rootView: linkedAudio)
                window.setContentSize(window.contentViewController!.view.fittingSize)
                if audioWindow == nil { window.center() }
                audioWindow = window
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            } else {
                let alert = NSAlert()
                alert.messageText = "No se encontró esta grabación"
                alert.informativeText = "Comprueba las carpetas de audio y transcripciones en los ajustes de Gato."
                alert.runModal()
            }
        }
    }

    var isRenamingFiles: Bool {
        model?.isSavingName == true || model?.isSavingSpeakerName == true
    }

    func setRenameBlocked(_ blocked: Bool) {
        audioMoment.blocked = blocked
        if blocked { audioMoment.playback.pause() }
        model?.renameBlocked = blocked
        if blocked { model?.playback.pause() }
    }

    func show(
        transcriptsDirectory: URL,
        recordingsDirectory: URL,
        selecting initialURL: URL? = nil,
        focusSearch: Bool = false,
        renameBlocked: Bool = false,
        onRename: ((ConversationRenameResult) -> Void)? = nil
    ) {
        if let window, let model {
            model.configure(
                directory: transcriptsDirectory,
                recordingsDirectory: recordingsDirectory,
                selecting: initialURL,
                refreshIfUnchanged: !focusSearch,
                renameBlocked: renameBlocked,
                onRename: onRename
            )
            if focusSearch { model.requestSearchFocus() }
            window.makeKeyAndOrderFront(nil)
        } else {
            let model = TranscriptViewerModel(
                directory: transcriptsDirectory,
                recordingsDirectory: recordingsDirectory,
                initialURL: initialURL,
                renameBlocked: renameBlocked,
                onRename: onRename
            )
            let view = TranscriptViewer(model: model)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "Transcripciones · Gato Chismoso"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 1100, height: 760))
            window.contentMinSize = NSSize(width: 830, height: 600)
            window.isReleasedWhenClosed = false
            window.center()
            self.model = model
            self.window = window
            if focusSearch { model.requestSearchFocus() }
            window.makeKeyAndOrderFront(nil)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

struct TranscriptViewer: View {
    @StateObject private var model: TranscriptViewerModel

    init(
        transcriptsDirectory: URL,
        recordingsDirectory: URL,
        selecting initialURL: URL? = nil,
        renameBlocked: Bool = false,
        onRename: ((ConversationRenameResult) -> Void)? = nil
    ) {
        _model = StateObject(
            wrappedValue: TranscriptViewerModel(
                directory: transcriptsDirectory,
                recordingsDirectory: recordingsDirectory,
                initialURL: initialURL,
                renameBlocked: renameBlocked,
                onRename: onRename
            )
        )
    }

    fileprivate init(model: TranscriptViewerModel) {
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 330)
        } detail: {
            detail
        }
        .frame(minWidth: 830, minHeight: 600)
        .tint(GatoStyle.accent)
        .onDisappear { model.playback.pause() }
        .task { model.startIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refresh()
        }
        .sheet(isPresented: renameSheetBinding) {
            RenameConversationSheet(
                title: $model.renameTitle,
                error: model.renameError,
                isSaving: model.isSavingName,
                save: { model.saveRename() },
                cancel: { model.cancelRename() }
            )
        }
        .sheet(isPresented: speakerRenameSheetBinding) {
            RenameSpeakerSheet(
                originalName: model.speakerRenameSource,
                name: $model.speakerRenameName,
                error: model.speakerRenameError,
                isSaving: model.isSavingSpeakerName,
                save: { model.saveSpeakerRename() },
                cancel: { model.cancelSpeakerRename() }
            )
        }
    }

    private var renameSheetBinding: Binding<Bool> {
        Binding(
            get: { model.isRenaming },
            set: { presented in
                if !presented { model.cancelRename() }
            }
        )
    }

    private var speakerRenameSheetBinding: Binding<Bool> {
        Binding(
            get: { model.isRenamingSpeaker },
            set: { presented in
                if !presented { model.cancelSpeakerRename() }
            }
        )
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Transcripciones")
                    .font(GatoStyle.subheading)
                Spacer()
                if model.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                }
                Button {
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Actualizar transcripts")
                .accessibilityLabel("Actualizar transcripts")
            }
            .padding(.horizontal, 12)
            .frame(height: 44)

            Divider()

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Buscar por nombre", text: $model.libraryQuery).textFieldStyle(.plain)
                    .accessibilityLabel("Buscar transcripciones por nombre")
                if !model.libraryQuery.isEmpty {
                    Button { model.libraryQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Borrar búsqueda de biblioteca")
                }
            }.padding(10).background(GatoStyle.canvas).clipShape(RoundedRectangle(cornerRadius: 8)).padding(10)

            if model.files.isEmpty && !model.isRefreshing {
                emptyLibrary
            } else if model.filteredFiles.isEmpty {
                Text("Sin resultados. Prueba otro nombre.").font(.caption).foregroundStyle(.secondary).padding(20)
                Spacer()
            } else {
                List(selection: $model.selectedURL) {
                    ForEach(model.filteredFiles) { file in
                        TranscriptFileRow(file: file)
                            .tag(file.url)
                    }
                }
                .listStyle(.sidebar)
            }
        }
        .background(GatoStyle.sidebar)
    }

    private var emptyLibrary: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: model.libraryError == nil ? "doc.text.magnifyingglass" : "exclamationmark.triangle")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text(model.libraryError == nil ? "No hay transcripts" : "No pude abrir la biblioteca")
                .font(.headline)
            Text(model.libraryError ?? "Los archivos nuevos apareceran aqui.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(24)
    }

    @ViewBuilder
    private var detail: some View {
        if model.isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text("Cargando transcript...")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let document = model.document {
            TranscriptDetail(document: document, model: model).id(document.sourceURL)
        } else if let error = model.documentError {
            unavailableDetail(error)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "doc.text")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text("Selecciona un transcript")
                    .font(.headline)
                Text("Puedes leerlo, buscar dentro del texto y copiarlo completo.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func unavailableDetail(_ error: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.badge.exclamationmark")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text("Transcript no disponible")
                .font(.headline)
            Text(error)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Actualizar lista") { model.refresh() }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct TranscriptFileRow: View {
    let file: TranscriptFile

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(file.displayName)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2)
            HStack(spacing: 5) {
                Text(file.modificationDate.formatted(date: .abbreviated, time: .omitted))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct TranscriptDetail: View {
    let document: TranscriptDocument
    @ObservedObject var model: TranscriptViewerModel
    @FocusState private var searchFocused: Bool
    @State private var speaker: String?
    @State private var selectedTurn: Int?

    var body: some View {
        let visible = document.turnIndices(matching: model.query, speaker: speaker)
        return VStack(spacing: 0) {
            header
            Divider()
            TranscriptAudioBar(playback: model.playback, blocked: model.renameBlocked)
            if let audio = model.selectedAudioURL {
                RecordingMarksView(audioURL: audio, playback: model.playback)
                    .disabled(model.renameBlocked)
            }
            if model.playback.available { Divider() }
            if document.hasTimedSegments { turnTools(visible); Divider() }
            if !document.hasTimedSegments && !model.query.isEmpty && model.matchCount == 0 {
                Text("Sin coincidencias en el texto.").font(.caption).foregroundStyle(.secondary).padding(8)
            }
            transcriptBody(visible)
        }
        .background(GatoStyle.canvas)
        .onReceive(model.$linkedTurn.compactMap { $0 }) { request in
            guard request.url == document.sourceURL else { return }
            speaker = nil
            selectedTurn = request.index
        }
        .onChange(of: speaker) { value in
            if value != nil || model.linkedTurn?.index != selectedTurn { selectedTurn = nil }
        }
        .onChange(of: model.query) { _ in selectedTurn = nil }
        .onChange(of: document.speakers) { updated in
            if let speaker, !updated.contains(speaker) { self.speaker = nil }
        }
        .onAppear {
            if model.searchFocusRequested {
                searchFocused = true
                model.consumeSearchFocusRequest()
            }
        }
        .onChange(of: model.searchFocusRequested) { requested in
            if requested {
                searchFocused = true
                model.consumeSearchFocusRequest()
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                highlightedText(document.title, query: model.query)
                    .font(.system(size: 29, weight: .bold, design: .rounded))
                    .lineLimit(2)
                HStack(spacing: 8) {
                    if let date = document.modificationDate {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                    }
                    if document.hasTimedSegments { Text("·"); Text(document.segments.count == 1 ? "1 turno" : "\(document.segments.count) turnos") }
                }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Buscar en esta transcripción", text: $model.query)
                        .textFieldStyle(.plain).focused($searchFocused)
                    if !model.query.isEmpty {
                        Text("\(model.matchCount)").font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel("\(model.matchCount) coincidencias")
                        Button { model.query = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain).accessibilityLabel("Borrar búsqueda en texto")
                    }
                }.padding(.horizontal, 11).frame(height: 34)
                    .background(GatoStyle.surface).clipShape(RoundedRectangle(cornerRadius: 8))
                Button { model.copyAll() } label: {
                    Label(model.copyConfirmation ? "Copiado" : "Copiar", systemImage: model.copyConfirmation ? "checkmark" : "doc.on.doc")
                }.disabled(document.rawText.isEmpty)
                Menu {
                    Button("Renombrar conversación") { model.beginRename() }
                        .disabled(model.renameBlocked || model.isSavingName)
                    Menu("Renombrar participante") {
                        ForEach(document.speakers, id: \.self) { speaker in
                            Button(speaker) { model.beginSpeakerRename(speaker) }
                        }
                    }.disabled(document.speakers.isEmpty || model.renameBlocked || model.isSavingSpeakerName)
                    Divider()
                    Button("Mostrar texto en Finder") { model.revealSelectedInFinder() }
                    if let audio = model.selectedAudioURL {
                        Button("Mostrar audio en Finder") { NSWorkspace.shared.activateFileViewerSelecting([audio]) }
                    }
                } label: { Image(systemName: "ellipsis").frame(width: 22) }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Opciones de la conversación")
            }
        }.padding(.horizontal, 22).padding(.vertical, 16).background(GatoStyle.canvas)
    }

    private func turnTools(_ visible: [Int]) -> some View {
        let current = selectedTurn.flatMap { visible.firstIndex(of: $0) }
        return HStack(spacing: 9) {
            Menu {
                Button("Todos los participantes") { speaker = nil }
                Divider()
                ForEach(document.speakers, id: \.self) { person in
                    Button(person) { speaker = person }
                }
            } label: {
                Label(speaker ?? "Todos los participantes", systemImage: "person.2").lineLimit(1)
            }
            .frame(maxWidth: 220, alignment: .leading).accessibilityLabel("Filtrar por participante")
            Spacer()
            Text(current.map { "Turno \($0 + 1) de \(visible.count)" } ?? (visible.count == 1 ? "1 turno" : "\(visible.count) turnos"))
                .font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
            Button {
                if let current, current > 0 { selectedTurn = visible[current - 1] }
            } label: { Image(systemName: "chevron.up") }
            .disabled((current ?? 0) <= 0)
            .accessibilityLabel("Turno anterior").help("Turno anterior")
            Button {
                let next = (current ?? -1) + 1
                if visible.indices.contains(next) { selectedTurn = visible[next] }
            } label: { Image(systemName: "chevron.down") }
            .disabled(visible.isEmpty || (current ?? -1) >= visible.count - 1)
            .accessibilityLabel("Turno siguiente").help("Turno siguiente")
        }
        .padding(.horizontal, 22).padding(.vertical, 9)
        .background(GatoStyle.surface)
    }

    private func transcriptBody(_ visible: [Int]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if document.headers.count > 1 {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(document.headers.dropFirst().enumerated()), id: \.offset) { _, header in
                                highlightedText(header, query: model.query).font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.bottom, 6)
                    }
                    if document.hasTimedSegments {
                        if !document.preamble.isEmpty {
                            highlightedText(document.preamble, query: model.query).padding(.bottom, 12)
                        }
                        if visible.isEmpty {
                            Text("Ningún turno coincide con los filtros.").font(.body)
                            Button("Mostrar todos los turnos") { model.query = ""; speaker = nil }
                                .padding(.top, 8)
                        }
                        ForEach(visible, id: \.self) { index in
                            let turn = document.segments[index]
                            TranscriptSegmentRow(segment: turn, query: model.query, selected: selectedTurn == index,
                                canPlay: model.playback.available && !model.renameBlocked,
                                play: { selectedTurn = index; model.playback.seek(to: turn.startTime, autoplay: true) },
                                draft: { quote in
                                    selectedTurn = index
                                    GatoTaskDraft.open(artifact: document.sourceURL, seconds: quote.seconds,
                                        title: quote.sourceTitle(document.title), speaker: turn.speaker, quote: quote.text)
                                })
                                .id(index)
                        }
                    } else {
                        if document.bodyText.isEmpty {
                            Text("Este archivo está vacío.").foregroundStyle(.secondary)
                        } else {
                            highlightedText(document.bodyText, query: model.query)
                                .font(.system(size: 15)).lineSpacing(6).textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: 850, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
            }
            .task(id: selectedTurn) {
                guard let index = selectedTurn else { return }
                proxy.scrollTo(index, anchor: .center)
            }
            .onChange(of: visible) { indices in
                if let first = indices.first { proxy.scrollTo(first, anchor: .top) }
            }
        }
    }

}

private struct RenameConversationSheet: View {
    @Binding var title: String
    let error: String?
    let isSaving: Bool
    let save: () -> Void
    let cancel: () -> Void

    @FocusState private var titleFocused: Bool

    private var normalizedTitle: String {
        ConversationName.normalizedTitle(title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Renombra esta conversacion")
                    .font(.title2.weight(.semibold))
                Text("Se actualizaran juntos el audio, las pistas y el transcript.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("Las rutas antiguas dejaran de funcionar.")
                    .font(.caption)
                    .foregroundStyle(GatoStyle.warning)
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("Nombre de la conversacion")
                    .font(.system(size: 12, weight: .medium))
                TextField("Ej. Demo con Alex", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .focused($titleFocused)
                    .disabled(isSaving)
                    .onSubmit(saveIfPossible)
                    .accessibilityLabel("Nombre de la conversacion")
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(GatoStyle.problem)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancelar", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Button(action: saveIfPossible) {
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("Guardar nombre")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(normalizedTitle.isEmpty || isSaving)
            }
        }
        .padding(24)
        .frame(width: 450)
        .interactiveDismissDisabled()
        .onAppear { titleFocused = true }
        .onExitCommand {
            if !isSaving { cancel() }
        }
    }

    private func saveIfPossible() {
        guard !normalizedTitle.isEmpty, !isSaving else { return }
        save()
    }
}

private struct RenameSpeakerSheet: View {
    let originalName: String
    @Binding var name: String
    let error: String?
    let isSaving: Bool
    let save: () -> Void
    let cancel: () -> Void

    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Identifica este speaker")
                    .font(.title2.weight(.semibold))
                Text("Todos los turnos de \(originalName) usaran el nuevo nombre.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("El JSON original del proveedor se conserva sin cambios.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextField("Ej. Alex", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .disabled(isSaving)
                .onSubmit(saveIfPossible)

            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(GatoStyle.problem)
            }

            HStack {
                Spacer()
                Button("Cancelar", role: .cancel, action: cancel)
                    .disabled(isSaving)
                Button(action: saveIfPossible) {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Guardar nombre")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
            }
        }
        .padding(24)
        .frame(width: 440)
        .interactiveDismissDisabled()
        .onAppear { nameFocused = true }
        .onExitCommand {
            if !isSaving { cancel() }
        }
    }

    private func saveIfPossible() {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isSaving else { return }
        save()
    }
}

private struct TranscriptSegmentRow: View {
    let segment: TranscriptSegment
    let query: String
    let selected: Bool
    let canPlay: Bool
    let play: () -> Void
    let draft: (TranscriptQuote) -> Void
    @StateObject private var turnSelection = TurnSelection()
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top, spacing: 13) {
            Button(action: play) {
                HStack(spacing: 5) {
                    Image(systemName: "play.fill").font(.system(size: 9))
                    Text(segment.timestamp).font(.system(size: 11, weight: .medium, design: .monospaced))
                }.padding(.horizontal, 8).frame(height: 26)
                    .background(canPlay ? GatoStyle.selection : GatoStyle.fill)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain).disabled(!canPlay)
            .foregroundStyle(canPlay ? GatoStyle.link : .secondary)
            .accessibilityLabel("Escuchar desde \(segment.timestamp)")
            VStack(alignment: .leading, spacing: 6) {
                highlightedText(segment.speaker, query: query)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                QuotedTurnText(text: segment.text, query: query, selection: turnSelection, draft: { draft(segment.quote(for: $0)) })
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button { draft(segment.quote(for: turnSelection.field?.selectedRange())) } label: { Image(systemName: "checklist") }
                .buttonStyle(.borderless).foregroundStyle(GatoStyle.link)
                .help("Crear tarea en Llama con esta cita")
                .accessibilityLabel("Crear tarea en Llama con la cita de \(segment.speaker) en \(segment.timestamp)")
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(segment.formattedText, forType: .string)
                copied = true
            } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
            .buttonStyle(.borderless)
            .foregroundStyle(copied ? GatoStyle.success : .secondary)
            .help("Copiar cita con participante y hora")
            .accessibilityLabel("Copiar cita de \(segment.speaker) en \(segment.timestamp)")
            .task(id: copied) {
                guard copied else { return }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled { copied = false }
            }
        }
        .padding(13)
        .background(selected ? GatoStyle.selection : GatoStyle.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.vertical, 3)
    }
}

@MainActor
final class TranscriptViewerModel: ObservableObject {
    struct LinkedTurn { let url: URL; let index: Int }
    @Published private(set) var linkedTurn: LinkedTurn?
    private var pendingMoment: (moment: RecordingMoment, url: URL)?
    let playback = TranscriptPlayback()

    func requestMoment(_ moment: RecordingMoment, transcript: URL) {
        let target = transcript.standardizedFileURL
        pendingMoment = (moment, target)
        libraryQuery = ""
        query = ""
        playback.pause()
        refresh(selecting: target)
    }

    private func applyPendingMoment(to document: TranscriptDocument) {
        guard let pending = pendingMoment, pending.url == document.sourceURL else { return }
        pendingMoment = nil
        playback.pause()
        playback.seek(to: pending.moment.seconds)
        let selected = document.segments.indices.last { document.segments[$0].startTime <= pending.moment.seconds }
        linkedTurn = selected.map { LinkedTurn(url: document.sourceURL, index: $0) }
    }

    var selectedAudioURL: URL? {
        selectedURL.flatMap { RecordingLibrary.audioURL(for: $0, recordings: recordingsDirectory) }
    }
    @Published var libraryQuery = ""
    var filteredFiles: [TranscriptFile] {
        let query = libraryQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? files : files.filter {
            $0.displayName.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
    @Published private(set) var files: [TranscriptFile] = []
    @Published var selectedURL: URL? {
        didSet {
            guard normalized(oldValue) != normalized(selectedURL) else { return }
            linkedTurn = nil
            query = ""
            playback.load(nil)
            loadSelection()
        }
    }
    @Published private(set) var document: TranscriptDocument?
    @Published private(set) var isRefreshing = false
    @Published private(set) var isLoading = false
    @Published private(set) var libraryError: String?
    @Published private(set) var documentError: String?
    @Published var query = ""
    @Published private(set) var copyConfirmation = false
    @Published private(set) var searchFocusRequested = false
    @Published var isRenaming = false
    @Published var renameTitle = ""
    @Published private(set) var renameError: String?
    @Published private(set) var isSavingName = false
    @Published var isRenamingSpeaker = false
    @Published var speakerRenameSource = ""
    @Published var speakerRenameName = ""
    @Published private(set) var speakerRenameError: String?
    @Published private(set) var isSavingSpeakerName = false
    @Published var renameBlocked: Bool

    var matchCount: Int {
        document?.occurrenceCount(of: query) ?? 0
    }

    private var directory: URL
    private var recordingsDirectory: URL
    private var initialURL: URL?
    private var onRename: ((ConversationRenameResult) -> Void)?
    private var hasStarted = false
    private var refreshGeneration = UUID()
    private var loadGeneration = UUID()
    private var copyGeneration = UUID()

    init(
        directory: URL,
        recordingsDirectory: URL,
        initialURL: URL? = nil,
        renameBlocked: Bool = false,
        onRename: ((ConversationRenameResult) -> Void)? = nil
    ) {
        self.directory = directory.standardizedFileURL
        self.recordingsDirectory = recordingsDirectory.standardizedFileURL
        self.initialURL = initialURL?.standardizedFileURL
        self.renameBlocked = renameBlocked
        self.onRename = onRename
    }

    func startIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true
        let initialURL = self.initialURL
        self.initialURL = nil
        refresh(selecting: initialURL)
    }

    func configure(
        directory: URL,
        recordingsDirectory: URL,
        selecting initialURL: URL?,
        refreshIfUnchanged: Bool = true,
        renameBlocked: Bool = false,
        onRename: ((ConversationRenameResult) -> Void)? = nil
    ) {
        let directory = directory.standardizedFileURL
        let recordingsDirectory = recordingsDirectory.standardizedFileURL
        let changedDirectory = self.directory != directory
            || self.recordingsDirectory != recordingsDirectory
        if !changedDirectory, initialURL == nil, !refreshIfUnchanged {
            return
        }
        self.directory = directory
        self.recordingsDirectory = recordingsDirectory
        self.renameBlocked = renameBlocked
        self.onRename = onRename
        if changedDirectory {
            files = []
            selectedURL = nil
            document = nil
            query = ""
            cancelRename()
            cancelSpeakerRename()
        }
        hasStarted = true
        refresh(selecting: initialURL)
    }

    func refresh() {
        refresh(selecting: nil)
    }

    func copyAll() {
        guard let document else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(document.rawText, forType: .string)
        copyConfirmation = true

        let generation = UUID()
        copyGeneration = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard self?.copyGeneration == generation else { return }
            self?.copyConfirmation = false
        }
    }

    func beginRename() {
        guard let document,
              selectedURL != nil,
              !isSavingName,
              !renameBlocked else { return }
        let currentTitle = document.title
        renameTitle = currentTitle.hasPrefix("gato-chismoso-")
            && ConversationName.recordingIdentifier(in: currentTitle) != nil
            ? ""
            : currentTitle
        renameError = nil
        isRenaming = true
    }

    func cancelRename() {
        guard !isSavingName else { return }
        isRenaming = false
        renameError = nil
        renameTitle = ""
    }

    func saveRename() {
        guard let transcriptURL = selectedURL, !isSavingName else { return }
        guard !renameBlocked else {
            renameError = "Espera a que termine la grabacion o transcripcion actual."
            return
        }
        let title = ConversationName.normalizedTitle(renameTitle)
        guard !title.isEmpty else {
            renameError = ConversationRenameError.emptyTitle.localizedDescription
            return
        }

        let recordingsDirectory = self.recordingsDirectory
        isSavingName = true
        renameError = nil
        Task { @MainActor [weak self] in
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try ConversationLibrary.rename(
                        transcriptURL: transcriptURL,
                        recordingsDirectory: recordingsDirectory,
                        to: title
                    )
                }.value
                guard let self else { return }
                self.isSavingName = false
                self.isRenaming = false
                self.renameTitle = ""
                self.onRename?(result)
                self.refresh(selecting: result.transcriptURL)
            } catch {
                guard let self else { return }
                self.isSavingName = false
                self.renameError = error.localizedDescription
            }
        }
    }

    func beginSpeakerRename(_ speaker: String) {
        guard document?.speakers.contains(speaker) == true,
              !renameBlocked,
              !isSavingSpeakerName else { return }
        speakerRenameSource = speaker
        speakerRenameName = speaker.hasPrefix("Speaker ") ? "" : speaker
        speakerRenameError = nil
        isRenamingSpeaker = true
    }

    func cancelSpeakerRename() {
        guard !isSavingSpeakerName else { return }
        isRenamingSpeaker = false
        speakerRenameSource = ""
        speakerRenameName = ""
        speakerRenameError = nil
    }

    func saveSpeakerRename() {
        guard let transcriptURL = selectedURL,
              !isSavingSpeakerName,
              !speakerRenameSource.isEmpty else { return }
        guard !renameBlocked else {
            speakerRenameError = "Espera a que termine la grabacion o transcripcion actual."
            return
        }
        let source = speakerRenameSource
        let replacement = speakerRenameName
        isSavingSpeakerName = true
        speakerRenameError = nil

        Task { @MainActor [weak self] in
            do {
                let document = try await Task.detached(priority: .userInitiated) {
                    try TranscriptSpeakerEditor.rename(source, to: replacement, in: transcriptURL)
                }.value
                guard let self else { return }
                self.isSavingSpeakerName = false
                guard self.normalized(self.selectedURL) == self.normalized(transcriptURL) else {
                    self.isRenamingSpeaker = false
                    self.speakerRenameSource = ""
                    self.speakerRenameName = ""
                    return
                }
                self.document = document
                self.isRenamingSpeaker = false
                self.speakerRenameSource = ""
                self.speakerRenameName = ""
                self.refresh(selecting: transcriptURL)
            } catch {
                guard let self else { return }
                self.isSavingSpeakerName = false
                self.speakerRenameError = error.localizedDescription
            }
        }
    }

    func requestSearchFocus() {
        searchFocusRequested = true
    }

    func consumeSearchFocusRequest() {
        searchFocusRequested = false
    }

    func revealSelectedInFinder() {
        guard let url = selectedURL else { return }
        Task { @MainActor [weak self] in
            guard await TranscriptLibrary.isAvailable(url) else {
                self?.removeUnavailableFile(url)
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func refresh(selecting preferredURL: URL?) {
        let generation = UUID()
        refreshGeneration = generation
        let directory = self.directory
        let previousSelection = selectedURL
        isRefreshing = true
        libraryError = nil

        Task { @MainActor [weak self] in
            do {
                let discovered = try await TranscriptLibrary.discover(in: directory)
                guard let self,
                      self.refreshGeneration == generation,
                      self.directory == directory else { return }

                self.files = discovered
                self.isRefreshing = false
                let preferred = self.matchingURL(self.pendingMoment?.url ?? preferredURL, in: discovered)
                let previous = self.matchingURL(previousSelection, in: discovered)
                let nextSelection = preferred ?? previous ?? discovered.first?.url

                if self.normalized(self.selectedURL) == self.normalized(nextSelection) {
                    self.loadSelection()
                } else {
                    self.selectedURL = nextSelection
                }
                if nextSelection == nil {
                    self.document = nil
                    self.documentError = nil
                    self.isLoading = false
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.refreshGeneration == generation else { return }
                self.files = []
                self.isRefreshing = false
                self.isLoading = false
                self.document = nil
                self.libraryError = error.localizedDescription
                self.playback.load(nil)
            }
        }
    }

    private func loadSelection() {
        let generation = UUID()
        loadGeneration = generation
        documentError = nil

        guard let url = selectedURL else {
            document = nil
            isLoading = false
            return
        }

        if document?.sourceURL != url {
            document = nil
            isLoading = true
        }
        Task { @MainActor [weak self] in
            do {
                let document = try await TranscriptLibrary.load(url)
                guard let self,
                      self.loadGeneration == generation,
                      self.normalized(self.selectedURL) == self.normalized(url) else { return }
                if self.document != document {
                    self.document = document
                }
                self.playback.load(RecordingLibrary.audioURL(for: url, recordings: self.recordingsDirectory))
                self.applyPendingMoment(to: document)
                self.documentError = nil
                self.isLoading = false
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.loadGeneration == generation else { return }
                self.document = nil
                self.isLoading = false
                self.documentError = error.localizedDescription
                self.playback.load(nil)
                if case TranscriptLibraryError.fileUnavailable = error {
                    self.removeUnavailableFile(url)
                }
            }
        }
    }

    private func removeUnavailableFile(_ url: URL) {
        files.removeAll { normalized($0.url) == normalized(url) }
        document = nil
        isLoading = false
        if normalized(selectedURL) == normalized(url) {
            selectedURL = files.first?.url
        }
        if selectedURL == nil {
            documentError = "Este transcript fue movido o eliminado."
        }
    }

    private func matchingURL(_ candidate: URL?, in files: [TranscriptFile]) -> URL? {
        guard let candidate else { return nil }
        let standardizedCandidate = candidate.standardizedFileURL
        return files.first(where: { $0.url.standardizedFileURL == standardizedCandidate })?.url
    }

    private func normalized(_ url: URL?) -> URL? {
        url?.standardizedFileURL
    }
}

private func highlightedText(_ value: String, query: String) -> Text {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return Text(value) }

    var attributed = AttributedString(value)
    var searchStart = value.startIndex
    let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    while searchStart < value.endIndex,
          let match = value.range(
            of: query,
            options: options,
            range: searchStart..<value.endIndex,
            locale: .current
          ) {
        if let attributedRange = Range(match, in: attributed) {
            attributed[attributedRange].backgroundColor = GatoStyle.selection
        }
        searchStart = match.upperBound
    }
    return Text(attributed)
}
