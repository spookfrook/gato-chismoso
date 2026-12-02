import AppKit
import AVFoundation
import CoreGraphics
import Foundation

#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

private struct CLIOptions {
    var name: String?
    var duration: TimeInterval?
    var shouldTranscribe = true
    var provider: TranscriptionProvider?
    var language: String? = "es"
    var speakers: Int?
    var recordingsDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("files/m4a", isDirectory: true)
    var transcriptsDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("files/transcripts", isDirectory: true)

    static func parse(_ args: [String]) -> CLIOptions {
        var options = CLIOptions()
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--name":
                index += 1
                options.name = args[safe: index]
            case "--duration":
                index += 1
                options.duration = args[safe: index].flatMap(TimeInterval.init)
            case "--no-transcribe":
                options.shouldTranscribe = false
            case "--provider":
                index += 1
                options.provider = args[safe: index].flatMap(TranscriptionProvider.init(rawValue:))
            case "--lang":
                index += 1
                options.language = args[safe: index]
            case "--speakers":
                index += 1
                options.speakers = args[safe: index].flatMap(Int.init)
            case "--recordings-dir":
                index += 1
                if let path = args[safe: index] {
                    options.recordingsDirectory = URL(fileURLWithPath: path, isDirectory: true)
                }
            case "--transcripts-dir":
                index += 1
                if let path = args[safe: index] {
                    options.transcriptsDirectory = URL(fileURLWithPath: path, isDirectory: true)
                }
            case "--allow-silent-system-audio":
                break
            case "--help", "-h":
                printUsageAndExit()
            default:
                break
            }
            index += 1
        }
        return options
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private func printUsageAndExit() -> Never {
    print("""
    Gato Chismoso

    App:
      open "dist/Gato Chismoso.app"

    CLI:
      gato-chismoso record [--name NAME] [--duration SECONDS] [--no-transcribe]
          [--provider elevenlabs|openai|none] [--lang es] [--speakers COUNT]
      gato-chismoso doctor
      gato-chismoso recover CARPETA_DE_SESION CARPETA_NUEVA
    """)
    exit(0)
}

private func runDoctor() -> Int32 {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let recordings = home.appendingPathComponent("files/m4a", isDirectory: true)
    let transcripts = home.appendingPathComponent("files/transcripts", isDirectory: true)
    let checks: [(String, Bool, String)] = [
        ("microphone device", !AudioDeviceService.microphones().isEmpty, AudioDeviceService.microphones().first?.name ?? "none"),
        ("microphone permission", AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, "Privacy > Microphone"),
        ("system audio permission", CGPreflightScreenCaptureAccess(), "Privacy > Screen Recording"),
        ("recordings directory", ensureDirectory(recordings), recordings.path),
        ("transcripts directory", ensureDirectory(transcripts), transcripts.path),
        ("ElevenLabs key", KeychainStore.value(for: TranscriptionProvider.elevenLabs.rawValue) != nil, "credenciales locales")
    ]
    var healthy = true
    for check in checks {
        print("\(check.1 ? "OK" : "FAIL") \(check.0): \(check.2)")
        healthy = healthy && check.1
    }
    return healthy ? 0 : 1
}

private func ensureDirectory(_ url: URL) -> Bool {
    do {
        try FileProtection.ensurePrivateDirectory(at: url)
        return true
    } catch {
        return false
    }
}

private func runCLI(args: [String]) {
    guard let command = args.first else { printUsageAndExit() }
    if command == "doctor" { exit(runDoctor()) }
    if command == "recover" {
        guard args.count == 3 else { fputs("Uso: gato-chismoso recover CARPETA_DE_SESION CARPETA_NUEVA\n", stderr); exit(2) }
        Task {
            do {
                let result = try await CaptureRecovery.export(from: URL(fileURLWithPath: args[1], isDirectory: true),
                                                              into: URL(fileURLWithPath: args[2], isDirectory: true))
                for warning in result.warnings { fputs("Aviso: \(warning)\n", stderr) }
                print(result.url.path)
                exit(0)
            } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
        }
        dispatchMain()
    }
    guard command == "record" else { printUsageAndExit() }

    let options = CLIOptions.parse(Array(args.dropFirst()))
    let defaultProvider: TranscriptionProvider = KeychainStore.value(
        for: TranscriptionProvider.elevenLabs.rawValue
    ) == nil ? .none : .elevenLabs
    let provider = options.shouldTranscribe ? (options.provider ?? defaultProvider) : .none
    let conversationTitle = options.name
        .map(ConversationName.normalizedTitle)
        .flatMap { $0.isEmpty ? nil : $0 }
    let recordingIdentifier = ConversationName.recordingIdentifier()
    let baseName = conversationTitle.map {
        ConversationName.baseName(for: $0, recordingIdentifier: recordingIdentifier)
    } ?? "gato-chismoso-\(recordingIdentifier)"
    let configuration = RecordingConfiguration(
        baseName: baseName,
        conversationTitle: conversationTitle,
        recordingIdentifier: recordingIdentifier,
        recordingsDirectory: options.recordingsDirectory,
        transcriptsDirectory: options.transcriptsDirectory,
        provider: provider,
        apiKey: KeychainStore.value(for: provider.rawValue),
        language: options.language,
        expectedSpeakers: options.speakers
    )

    Task {
        do {
            let recorder = try GatoRecorder(configuration: configuration)
            let presence = RecordingPresence()
            try await recorder.start { print($0) }
            presence.begin()

            let semaphore = DispatchSemaphore(value: 0)
            signal(SIGINT, SIG_IGN)
            let signalSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
            signalSource.setEventHandler { semaphore.signal() }
            signalSource.resume()
            if let duration = options.duration {
                DispatchQueue.global().asyncAfter(deadline: .now() + duration) { semaphore.signal() }
            }
            print("Grabando. Presiona Ctrl-C para detener.")
            DispatchQueue.global().async {
                semaphore.wait()
                Task {
                    defer { presence.end() }
                    do {
                        let result = try await recorder.stop(sourcesStopped: presence.end) { print($0) }
                        print("Guardado: \(result.audioURL.path)")
                        for warning in result.warnings { fputs("WARN: \(warning)\n", stderr) }
                        exit(0)
                    } catch {
                        fputs("\(error.localizedDescription)\n", stderr)
                        exit(1)
                    }
                }
            }
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    dispatchMain()
}

@main
private struct GatoChismosoEntryPoint {
    private static var retainedDelegate: GatoChismosoAppDelegate?

    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.isEmpty || arguments.contains("--preview-directory") {
            let app = NSApplication.shared
            let delegate = GatoChismosoAppDelegate()
            retainedDelegate = delegate
            app.delegate = delegate
            app.setActivationPolicy(.regular)
            app.run()
        } else {
            runCLI(args: arguments)
        }
    }
}
