import AppKit
import SwiftUI

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

enum GatoStyle {
    // The workspace follows Confiable's light and dark surfaces and semantic inks.
    private static func adaptive(_ light: Int, _ dark: Int, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let value = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat((value >> 16) & 255) / 255,
                green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255,
                alpha: isDark ? darkAlpha : lightAlpha
            )
        })
    }

    static let canvas = adaptive(0xF2F2F7, 0x000000)
    static let surface = adaptive(0xFFFFFF, 0x1C1C1E)
    static let sidebar = adaptive(0xF2F2F7, 0x1C1C1E, lightAlpha: 0.78, darkAlpha: 0.75)
    static let border = adaptive(0x000000, 0xFFFFFF, lightAlpha: 0.06, darkAlpha: 0.10)
    static let fill = adaptive(0x767680, 0x767680, lightAlpha: 0.12, darkAlpha: 0.24)
    static let accent = adaptive(0x5856D6, 0x5E5CE6)
    static let link = adaptive(0x3634A3, 0x8F8DFF)
    static let selection = adaptive(0x5856D6, 0x5E5CE6, lightAlpha: 0.13, darkAlpha: 0.26)
    static let warning = adaptive(0xA74900, 0xFFB340)
    static let problem = adaptive(0xD70015, 0xFF6961)
    static let success = adaptive(0x248A3D, 0x30DB5B)
    static let recordingButton = adaptive(0xC82C21, 0xB82B22)
    static let heading = Font.system(size: 34, weight: .bold, design: .rounded)
    static let subheading = Font.system(size: 17, weight: .bold, design: .rounded)

    static let icon: NSImage = {
        guard let url = Bundle.main.url(forResource: "gato-chismoso-icon", withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return NSImage(size: NSSize(width: 1, height: 1)) }
        return image
    }()

    static func duration(_ value: TimeInterval) -> String {
        let total = max(0, Int(value))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

struct GatoSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return content
            .background(GatoStyle.surface)
            .clipShape(shape)
            .overlay(shape.strokeBorder(GatoStyle.border, lineWidth: 0.5).allowsHitTesting(false))
    }
}

struct GatoCard: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(16).modifier(GatoSurface())
    }
}

struct GatoPrimaryButton: ButtonStyle {
    var recording = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .padding(.horizontal, 16).frame(minHeight: 40)
            .foregroundStyle(.white)
            .background((recording ? GatoStyle.recordingButton : GatoStyle.accent).opacity(configuration.isPressed ? 0.75 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(isEnabled ? 1 : 0.48)
    }
}

extension Notification.Name {
    /// Files were added to the recordings folder outside a normal stop (for example a recovery).
    static let gatoLibraryChanged = Notification.Name("io.gatochismoso.library-changed")
}

@MainActor
final class RecordingLibraryModel: ObservableObject {
    @Published private(set) var conversations: [SavedConversation] = []
    @Published private(set) var error: String?
    @Published private(set) var loading = false
    private var generation = UUID()

    func refresh(settings: SettingsStore) {
        let generation = UUID()
        self.generation = generation
        loading = true
        error = nil
        let recordings = settings.recordingsDirectory
        let transcripts = settings.transcriptsDirectory
        Task { [weak self] in
            do {
                let entries = try await RecordingLibrary.discover(recordings: recordings, transcripts: transcripts)
                guard let self, self.generation == generation else { return }
                self.conversations = entries
                self.loading = false
            } catch {
                guard let self, self.generation == generation else { return }
                self.error = "No pude leer las grabaciones. Revisa la carpeta en Ajustes."
                self.loading = false
            }
        }
    }
}
