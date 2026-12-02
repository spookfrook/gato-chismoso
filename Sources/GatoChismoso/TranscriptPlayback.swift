import AVFoundation
import Combine
import SwiftUI

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

@MainActor
final class TranscriptPlayback: ObservableObject {
    private static weak var activePlayer: TranscriptPlayback?
    @Published private(set) var available = false
    @Published private(set) var playing = false
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var error: String?
    @Published var rate: Float = 1 { didSet { player?.rate = rate } }
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var url: URL?

    func load(_ url: URL?) {
        guard self.url != url else { return }
        pause()
        self.url = url
        player = nil
        available = false
        duration = 0
        position = 0
        error = nil
        guard let url else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.enableRate = true
            player.rate = rate
            self.player = player
            duration = player.duration
            available = duration.isFinite && duration > 0
        } catch {
            self.error = "No pude abrir el audio. Puedes encontrar el archivo en Finder."
        }
    }

    func toggle() {
        if playing { pause() } else { play() }
    }

    func seek(to value: TimeInterval, autoplay: Bool = false) {
        guard value.isFinite, let player else { return }
        player.currentTime = max(0, min(duration, value))
        position = player.currentTime
        if autoplay { play() }
    }

    func pause() {
        player?.pause()
        if Self.activePlayer === self { Self.activePlayer = nil }
        playing = false
        timer?.invalidate()
        timer = nil
    }

    private func play() {
        guard let player, available else { return }
        if Self.activePlayer !== self { Self.activePlayer?.pause() }
        if player.currentTime >= duration - 0.05 { player.currentTime = 0 }
        guard player.play() else {
            error = "No pude reproducir el audio. Inténtalo de nuevo."
            return
        }
        error = nil
        Self.activePlayer = self
        playing = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                self.position = player.currentTime
                if !player.isPlaying { self.pause() }
            }
        }
    }

    deinit { timer?.invalidate() }
}

struct TranscriptAudioBar: View {
    @ObservedObject var playback: TranscriptPlayback
    let blocked: Bool
    var timestampHint = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if playback.available {
                HStack(spacing: 12) {
                    Button { playback.toggle() } label: {
                        Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                            .frame(width: 30, height: 30)
                    }.buttonStyle(.borderless).foregroundStyle(GatoStyle.link)
                        .accessibilityLabel(playback.playing ? "Pausar audio" : "Reproducir audio")
                    Text(GatoStyle.duration(playback.position)).font(.system(size: 11)).monospacedDigit()
                    Slider(value: Binding(get: { playback.position }, set: { playback.seek(to: $0) }), in: 0...max(1, playback.duration))
                        .accessibilityLabel("Posición del audio")
                    Text(GatoStyle.duration(playback.duration)).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                    Menu {
                        ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { value in
                            Button("\(value.formatted())×") { playback.rate = value }
                        }
                    } label: { Text("\(playback.rate.formatted())×").font(.system(size: 12, weight: .semibold)) }
                    .fixedSize().accessibilityLabel("Velocidad de reproducción")
                }.disabled(blocked)
                Text(blocked ? "Reproducción disponible cuando termine la tarea actual." : (timestampHint ? "Pulsa una marca de tiempo para escuchar ese momento." : "Audio local · Ajusta la velocidad a tu ritmo."))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            } else if let error = playback.error {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, playback.available || playback.error != nil ? 12 : 0)
        .background(GatoStyle.surface)
        .onChange(of: blocked) { if $0 { playback.pause() } }
        .onDisappear { playback.pause() }
    }
}

struct ConversationAudioSheet: View {
    let entry: SavedConversation
    let blocked: Bool
    let close: () -> Void
    @StateObject private var playback = TranscriptPlayback()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(entry.title).font(.system(size: 22, weight: .bold, design: .rounded))
                    Text(entry.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cerrar", action: close).keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 24).padding(.top, 24)
            TranscriptAudioBar(playback: playback, blocked: blocked, timestampHint: false)
            if let audio = entry.audioURL {
                RecordingMarksView(audioURL: audio, playback: playback).disabled(blocked)
                AudioDraftButton(audio: audio, title: entry.title, playback: playback).padding(.horizontal, 24)
            }
            HStack {
                Text(entry.transcriptURL == nil ? "Esta conversación solo tiene audio." : "También puedes leerla desde la biblioteca.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let audio = entry.audioURL {
                    Button("Mostrar archivo") { NSWorkspace.shared.activateFileViewerSelecting([audio]) }
                }
            }.padding(.horizontal, 24).padding(.bottom, 24)
        }.frame(width: 620).background(GatoStyle.canvas).tint(GatoStyle.accent)
            .onAppear { playback.load(entry.audioURL) }
            .onDisappear { playback.pause() }
    }
}

@MainActor
enum GatoTaskDraft {
    static func open(artifact: URL, seconds: TimeInterval, title: String, speaker: String? = nil, quote: String? = nil) {
        guard let moment = RecordingMoment(artifact: artifact, seconds: seconds),
              let draft = moment.draftURL(title: title, speaker: speaker, quote: quote) else { return }
        func showFailure() {
            let alert = NSAlert()
            alert.messageText = "No pude abrir el borrador en Llama Encargada"
            alert.informativeText = "Comprueba que Llama Encargada esté instalada en este Mac."
            alert.runModal()
        }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.yusef.llama-encargada") else {
            showFailure()
            return
        }
        NSWorkspace.shared.open([draft], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if error != nil { Task { @MainActor in showFailure() } }
        }
    }
}

@MainActor
final class LinkedRecordingAudio: ObservableObject {
    let playback = TranscriptPlayback()
    @Published var blocked = false
}

struct LinkedRecordingAudioView: View {
    let audio: URL
    let title: String
    @ObservedObject var model: LinkedRecordingAudio

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 22, weight: .bold, design: .rounded))
                .padding(.horizontal, 24).padding(.top, 22)
            TranscriptAudioBar(playback: model.playback, blocked: model.blocked, timestampHint: false)
            RecordingMarksView(audioURL: audio, playback: model.playback).disabled(model.blocked)
            AudioDraftButton(audio: audio, title: title, playback: model.playback)
                .padding(.horizontal, 24).padding(.bottom, 20)
        }.frame(width: 620).background(GatoStyle.canvas).tint(GatoStyle.accent)
            .onDisappear { model.playback.pause() }
    }
}

private struct AudioDraftButton: View {
    let audio: URL
    let title: String
    @ObservedObject var playback: TranscriptPlayback

    var body: some View {
        Button {
            playback.pause()
            GatoTaskDraft.open(artifact: audio, seconds: playback.position, title: title)
        } label: {
            Label("Crear tarea desde \(GatoStyle.duration(playback.position))", systemImage: "checklist")
        }.disabled(!playback.available)
    }
}
