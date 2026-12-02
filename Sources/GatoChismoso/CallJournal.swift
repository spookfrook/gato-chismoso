import AppKit
import SwiftUI
#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

struct CallJournal: View {
    @ObservedObject var model: AppModel
    let openTranscript: (URL) -> Void
    let openSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.isRecording, let reason = model.partialUnavailableReason {
                HStack {
                    Text(reason).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Ajustes", action: openSettings)
                }
            }
            if let status = model.partialStatus {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if model.partialBusy { ProgressView().controlSize(.small) }
                    Text(status).font(.callout)
                }
            }
            if let url = model.partialTranscriptURL {
                PartialText(url: url, through: model.partialThrough) { openTranscript(url) }.id(url)
            }
            if model.isRecording, let latest = model.recordingMarks.last {
                Label("Marca guardada en " + GatoStyle.duration(latest), systemImage: "bookmark.fill")
                    .font(.callout).monospacedDigit().foregroundStyle(GatoStyle.link)
                    .accessibilityValue(String(model.recordingMarks.count) + " marcas")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PartialText: View {
    let url: URL
    let through: TimeInterval
    let open: () -> Void
    @State private var document: TranscriptDocument?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Transcrito hasta " + GatoStyle.duration(through), systemImage: "text.alignleft")
                    .font(GatoStyle.subheading).monospacedDigit()
                Spacer()
                Button("Copiar") {
                    guard let document else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(document.bodyText, forType: .string)
                }.disabled(document == nil).accessibilityLabel("Copiar transcripción parcial")
                Button("Abrir", action: open).accessibilityLabel("Abrir transcripción parcial")
            }
            if let document {
                let tail = document.segments.suffix(2).map(\.formattedText).joined(separator: "\n")
                Text(tail.isEmpty ? String(document.bodyText.suffix(500)) : tail)
                    .font(.callout).lineLimit(6).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if failed {
                Text("No pude leer el archivo de transcripción.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .modifier(GatoCard())
        .task(id: through) {
            failed = false
            do {
                let updated = try await TranscriptLibrary.load(url)
                if !Task.isCancelled { document = updated }
            } catch {
                if !Task.isCancelled { document = nil; failed = true }
            }
        }
    }
}
