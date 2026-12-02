import SwiftUI

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

enum DeskSignal: Equatable {
    case permission, missingDevice, idle, connecting, interrupted, silent, audible

    init(authorized: Bool, hasDevice: Bool, recording: Bool, flowing: Bool, elapsed: TimeInterval, level: Float) {
        if !authorized { self = .permission }
        else if !hasDevice { self = .missingDevice }
        else if !recording { self = .idle }
        else if !flowing { self = elapsed <= 4 ? .connecting : .interrupted }
        else { self = level.isFinite && level > 0 ? .audible : .silent }
    }

    var label: String {
        switch self {
        case .permission: return "Falta permiso"
        case .missingDevice: return "Sin dispositivo"
        case .idle: return "En espera"
        case .connecting: return "Conectando"
        case .interrupted: return "Sin conexión"
        case .silent: return "Silencio"
        case .audible: return "Con señal"
        }
    }

    var icon: String {
        switch self {
        case .permission: return "lock"
        case .missingDevice, .interrupted: return "exclamationmark.triangle"
        case .idle: return "pause.circle"
        case .connecting: return "clock"
        case .silent: return "speaker.slash"
        case .audible: return "waveform"
        }
    }

    var ink: Color {
        switch self {
        case .permission, .connecting: return GatoStyle.warning
        case .missingDevice, .interrupted: return GatoStyle.problem
        case .audible: return GatoStyle.success
        case .idle, .silent: return .secondary
        }
    }
}

struct RecordingDesk: View {
    @ObservedObject var model: AppModel

    private var clockValue: String {
        GatoStyle.duration(model.isRecording || model.phase.isBusy ? model.elapsed : 0)
    }

    private var transportStatus: String {
        if model.phase == .idle || model.phase == .complete { return model.canStartRecording ? "En espera" : "Grabador en reposo" }
        return model.phase.title
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 7) {
                        Image(systemName: model.isRecording ? "record.circle.fill" : (model.phase.isBusy ? "clock" : "pause.circle"))
                        Text(transportStatus)
                        if let title = model.activeConversationTitle, model.isRecording || model.phase.isBusy {
                            Text("·").accessibilityHidden(true)
                            Text(title).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.84))
                    Text(clockValue).font(.system(size: 46, weight: .medium, design: .rounded))
                        .monospacedDigit().tracking(-1.5).minimumScaleFactor(0.7).lineLimit(1)
                        .accessibilityLabel("Duración").accessibilityValue(clockValue)
                }
                Spacer(minLength: 2)
                VStack(alignment: .trailing, spacing: 7) {
                    Button {
                        if model.isRecording { model.stopRecording() } else { model.requestRecordingStart() }
                    } label: {
                        Label(model.isRecording ? "Detener y guardar" : (model.phase.isBusy ? model.phase.title : "Nueva grabación"),
                              systemImage: model.isRecording ? "stop.fill" : (model.phase.isBusy ? "clock" : "record.circle"))
                    }
                    .buttonStyle(DeskTransportButton(recording: model.isRecording))
                    .disabled(model.phase.isBusy || (!model.isRecording && !model.canStartRecording))
                    if !model.phase.isBusy {
                        Text(model.isRecording ? "⌘S" : "⌘R").font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.75))
                    }
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 22).padding(.vertical, 18)
            .background(Color(red: 0.15, green: 0.14, blue: 0.29))

            if model.isRecording {
                HStack(spacing: 12) {
                    Button(action: { model.transcribeSoFar() }) {
                        Label("Transcribir hasta aquí", systemImage: "text.alignleft")
                    }
                    .disabled(!model.canTranscribeSoFar)
                    .help("Obtener el texto del audio grabado hasta este instante")
                    Button(action: { model.markMoment() }) {
                        Label("Marca esto", systemImage: "bookmark")
                    }
                    .help("Guardar una marca cinco segundos antes · ⌃⌥⌘G")
                    Spacer()
                }
                .controlSize(.regular)
                .padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
            }

            HStack(alignment: .top, spacing: 0) {
                channel("Micrófono", code: "MIC", icon: "mic", device: model.microphoneName,
                        authorized: model.microphoneAuthorized,
                        hasDevice: !model.healthChecks.contains { $0.id == "microphone-permission" && $0.level == .blocked && model.microphoneAuthorized },
                        flowing: model.microphoneFlowing, level: model.microphoneLevel,
                        permissionAction: { Task { await model.requestMicrophonePermission() } })
                Divider()
                channel("Audio de la Mac", code: "MAC", icon: "desktopcomputer", device: model.systemOutputName,
                        authorized: model.systemAudioAuthorized, hasDevice: true, flowing: model.systemFlowing, level: model.systemLevel,
                        permissionAction: {
                            if model.systemPermissionRequestStarted { model.relaunchApplication() }
                            else { model.requestSystemAudioPermission() }
                        })
            }
        }.modifier(GatoSurface())
    }

    private func channel(_ title: String, code: String, icon: String, device: String, authorized: Bool,
                         hasDevice: Bool, flowing: Bool, level: Float, permissionAction: @escaping () -> Void) -> some View {
        let state = DeskSignal(authorized: authorized, hasDevice: hasDevice, recording: model.isRecording,
                               flowing: flowing, elapsed: model.elapsed, level: level)
        // TrackStats converts RMS in [-60, 0] dBFS to [0, 1]. A stale sample must never light the meter.
        let normalized = state == .audible ? min(1, max(0, level)) : 0
        let db = Int((normalized * 60 - 60).rounded())
        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 7) {
                Image(systemName: icon).foregroundStyle(GatoStyle.link)
                Text(title).font(.system(size: 15, weight: .bold, design: .rounded))
                Spacer(minLength: 0)
                Text(code).font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            Text(device).font(.system(size: 12)).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            VStack(spacing: 4) {
                GeometryReader { proxy in
                    Canvas { ctx, size in
                        let count = 24
                        let gap: CGFloat = 2
                        let width = max(1, (size.width - CGFloat(count - 1) * gap) / CGFloat(count))
                        let lit = Int(ceil(Double(normalized) * Double(count)))
                        for i in 0..<count {
                            let rect = CGRect(x: CGFloat(i) * (width + gap), y: 0, width: width, height: size.height)
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5),
                                     with: .color(i < lit ? (i >= 22 ? GatoStyle.warning : GatoStyle.accent) : GatoStyle.fill))
                        }
                    }.frame(width: proxy.size.width)
                }.frame(height: 11)
                HStack { Text("−60"); Spacer(); Text("−30"); Spacer(); Text("0 dBFS") }
                    .font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary)
            }.accessibilityHidden(true)
            HStack(spacing: 4) {
                Label(state.label, systemImage: state.icon).foregroundStyle(state.ink)
                Spacer(minLength: 0)
                if state == .permission && !model.isRecording && !model.phase.isBusy {
                    Button(code == "MAC" && model.systemPermissionRequestStarted ? "Reabrir app" : "Activar", action: permissionAction)
                        .controlSize(.small)
                        .accessibilityLabel("Configurar permiso de " + title)
                }
                if state == .audible { Text("\(db) dBFS").font(.system(size: 10, design: .monospaced)) }
            }.font(.system(size: 11, weight: .medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .accessibilityElement(children: .contain)
    }
}

private struct DeskTransportButton: ButtonStyle {
    let recording: Bool
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 14).frame(minHeight: 40)
            .foregroundStyle(recording ? .white : Color(red: 0.18, green: 0.16, blue: 0.43))
            .background(recording ? GatoStyle.recordingButton : .white)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1) : 0.5)
    }
}
