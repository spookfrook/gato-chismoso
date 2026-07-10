import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

final class PCMTrackWriter {
    let url: URL
    let stats: TrackStats
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var writeError: Error?
    private var closed = false
    private var firstSampleTime: CMTime?

    init(url: URL, stats: TrackStats) {
        self.url = url
        self.stats = stats
    }

    var firstPresentationTime: CMTime? {
        lock.lock()
        defer { lock.unlock() }
        return firstSampleTime
    }

    var failureDescription: String? {
        lock.lock()
        defer { lock.unlock() }
        return writeError?.localizedDescription
    }

    func write(_ buffer: AVAudioPCMBuffer, presentationTime: CMTime) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, writeError == nil else { return }

        do {
            if file == nil {
                var settings = buffer.format.settings
                settings[AVLinearPCMIsNonInterleaved] = false
                file = try AVAudioFile(forWriting: url, settings: settings)
            }
            if firstSampleTime == nil, presentationTime.isNumeric {
                firstSampleTime = presentationTime
            }
            try file?.write(from: buffer)
            stats.record(buffer: buffer)
        } catch {
            writeError = error
            fputs("Gato Chismoso no pudo escribir \(url.lastPathComponent): \(error.localizedDescription)\n", stderr)
        }
    }

    func close() {
        lock.lock()
        closed = true
        file = nil
        lock.unlock()
    }
}

private func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
    guard sampleBuffer.isValid,
          CMSampleBufferDataIsReady(sampleBuffer),
          let description = CMSampleBufferGetFormatDescription(sampleBuffer),
          let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
        return nil
    }

    var asbd = streamDescription.pointee
    guard let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
    let sampleCount = CMSampleBufferGetNumSamples(sampleBuffer)
    guard sampleCount > 0,
          let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(sampleCount)
          ) else {
        return nil
    }
    buffer.frameLength = AVAudioFrameCount(sampleCount)

    let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
        sampleBuffer,
        at: 0,
        frameCount: Int32(sampleCount),
        into: buffer.mutableAudioBufferList
    )
    return status == noErr ? buffer : nil
}

private final class MicrophoneOutput: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let writer: PCMTrackWriter

    init(writer: PCMTrackWriter) {
        self.writer = writer
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let buffer = pcmBuffer(from: sampleBuffer) else { return }
        writer.write(buffer, presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}

private final class SystemAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private let writer: PCMTrackWriter
    private let lock = NSLock()
    private var capturedError: Error?

    init(writer: PCMTrackWriter) {
        self.writer = writer
    }

    var streamError: Error? {
        lock.lock()
        defer { lock.unlock() }
        return capturedError
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        capturedError = error
        lock.unlock()
        fputs("Gato Chismoso perdio el audio del sistema: \(error.localizedDescription)\n", stderr)
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .audio, let buffer = pcmBuffer(from: sampleBuffer) else { return }
        writer.write(buffer, presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }
}

public final class GatoRecorder {
    public typealias StatusHandler = (String) -> Void

    private let configuration: RecordingConfiguration
    private let paths: RecordingPaths
    private let microphoneStats = TrackStats(name: "microphone")
    private let systemStats = TrackStats(name: "system")
    private lazy var microphoneWriter = PCMTrackWriter(
        url: paths.temporaryMicrophoneCAF,
        stats: microphoneStats
    )
    private lazy var systemWriter = PCMTrackWriter(
        url: paths.temporarySystemCAF,
        stats: systemStats
    )
    private lazy var microphoneOutput = MicrophoneOutput(writer: microphoneWriter)
    private lazy var systemOutput = SystemAudioOutput(writer: systemWriter)
    private var microphoneSession: AVCaptureSession?
    private var systemStream: SCStream?
    private var startedAt: Date?
    private var running = false
    private var microphoneName = "Microfono"
    private var systemOutputName = "Audio de la Mac"

    public init(configuration: RecordingConfiguration) throws {
        self.configuration = configuration
        paths = try RecordingPaths(configuration: configuration)
    }

    public func start(statusHandler: StatusHandler? = nil) async throws {
        guard !running else { throw GatoChismosoError.alreadyRecording }
        statusHandler?("Preparando microfono...")
        try await requestMicrophoneAccess()

        do {
            try startMicrophone()
            try await waitForMicrophoneFrames()
            statusHandler?("Conectando audio de la Mac...")
            try await startSystemAudio()
        } catch {
            await stopSystemAudio()
            stopMicrophone()
            throw error
        }

        running = true
        startedAt = Date()
        statusHandler?("Grabando")
    }

    public func stop(statusHandler: StatusHandler? = nil) async throws -> RecordingResult {
        guard running else { throw GatoChismosoError.notRecording }
        running = false
        statusHandler?("Cerrando fuentes...")

        await stopSystemAudio()
        stopMicrophone()
        microphoneWriter.close()
        systemWriter.close()

        var warnings: [String] = []
        var microphoneURL: URL?
        var systemURL: URL?

        if let failure = microphoneWriter.failureDescription {
            warnings.append("El microfono dejo de escribirse correctamente: \(failure)")
        }
        if let failure = systemWriter.failureDescription {
            warnings.append("El audio de la Mac dejo de escribirse correctamente: \(failure)")
        }

        statusHandler?("Guardando pistas...")
        if microphoneStats.hasFrames(), FileManager.default.fileExists(atPath: paths.temporaryMicrophoneCAF.path) {
            do {
                try await AudioProcessor.exportM4A(
                    source: paths.temporaryMicrophoneCAF,
                    destination: paths.microphoneM4A
                )
                microphoneURL = paths.microphoneM4A
            } catch {
                warnings.append("La pista del microfono no pudo exportarse: \(error.localizedDescription)")
            }
        } else {
            warnings.append("El microfono dejo de entregar audio durante la grabacion.")
        }

        if systemStats.hasFrames(), FileManager.default.fileExists(atPath: paths.temporarySystemCAF.path) {
            do {
                try await AudioProcessor.exportM4A(
                    source: paths.temporarySystemCAF,
                    destination: paths.systemM4A
                )
                systemURL = paths.systemM4A
            } catch {
                warnings.append("La pista de la Mac no pudo exportarse: \(error.localizedDescription)")
            }
        } else {
            warnings.append("El audio de la Mac dejo de entregar datos durante la grabacion.")
        }

        if systemURL != nil, !systemStats.hasAudibleFrames() {
            warnings.append("La pista de la Mac estuvo en silencio durante toda la grabacion.")
        }

        let availableTracks: [(url: URL, firstTime: CMTime?)] = [
            microphoneURL.map { ($0, microphoneWriter.firstPresentationTime) },
            systemURL.map { ($0, systemWriter.firstPresentationTime) }
        ].compactMap { $0 }
        guard !availableTracks.isEmpty else {
            try? writeHealthFile(warnings: warnings, transcriptURL: nil)
            throw GatoChismosoError.noAudioCaptured
        }

        let origin = availableTracks.compactMap(\.firstTime).min { CMTimeCompare($0, $1) < 0 }
        let mixOffsets = availableTracks.map { mixOffset(for: $0.firstTime, relativeTo: origin) }

        statusHandler?("Creando audio final...")
        try await AudioProcessor.mix(
            sources: availableTracks.map(\.url),
            startOffsets: mixOffsets,
            destination: paths.mixedM4A
        )

        if !configuration.keepTemporaryFiles {
            try? FileManager.default.removeItem(at: paths.temporaryDirectory)
        }

        var transcriptURL: URL?
        if configuration.provider != .none {
            if let key = configuration.apiKey, !key.isEmpty {
                statusHandler?("Transcribiendo con \(configuration.provider.displayName)...")
                do {
                    transcriptURL = try await TranscriptionService.transcribe(
                        audioURL: paths.mixedM4A,
                        paths: paths,
                        provider: configuration.provider,
                        apiKey: key,
                        language: configuration.language,
                        expectedSpeakers: configuration.expectedSpeakers
                    )
                } catch {
                    warnings.append(error.localizedDescription)
                }
            } else {
                warnings.append(GatoChismosoError.missingAPIKey(configuration.provider.displayName).localizedDescription)
            }
        }

        try writeHealthFile(warnings: warnings, transcriptURL: transcriptURL)
        statusHandler?(transcriptURL == nil ? "Audio guardado" : "Audio y transcript guardados")

        return RecordingResult(
            audioURL: paths.mixedM4A,
            microphoneURL: microphoneURL,
            systemAudioURL: systemURL,
            transcriptURL: transcriptURL,
            healthURL: paths.healthJSON,
            warnings: warnings
        )
    }

    public func snapshot(now: Date = Date()) -> RecorderSnapshot {
        RecorderSnapshot(
            elapsed: startedAt.map { now.timeIntervalSince($0) } ?? 0,
            microphone: microphoneStats.snapshot(),
            systemAudio: systemStats.snapshot(),
            microphoneName: microphoneName,
            systemOutputName: systemOutputName,
            systemStreamError: systemOutput.streamError?.localizedDescription
        )
    }

    private func requestMicrophoneAccess() async throws {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { return }
        let granted = await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { continuation.resume(returning: $0) }
        }
        guard granted else { throw GatoChismosoError.microphoneDenied }
    }

    private func startMicrophone() throws {
        guard let device = AudioDeviceService.microphone(id: configuration.microphoneID) else {
            throw GatoChismosoError.microphoneUnavailable("No encontre un dispositivo de entrada.")
        }
        microphoneName = device.localizedName

        let session = AVCaptureSession()
        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw GatoChismosoError.microphoneUnavailable("El dispositivo seleccionado no puede abrirse.")
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(
            microphoneOutput,
            queue: DispatchQueue(label: "io.gatochismoso.microphone", qos: .userInitiated)
        )
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw GatoChismosoError.microphoneUnavailable("La sesion no acepto la salida de audio.")
        }
        session.addOutput(output)
        session.commitConfiguration()
        session.startRunning()
        microphoneSession = session
    }

    private func waitForMicrophoneFrames() async throws {
        for _ in 0..<25 {
            if microphoneStats.hasFrames() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw GatoChismosoError.microphoneUnavailable(
            "La sesion abrio, pero no recibio audio. Revisa el microfono elegido."
        )
    }

    private func stopMicrophone() {
        microphoneSession?.stopRunning()
        microphoneSession = nil
    }

    private func startSystemAudio() async throws {
        let content: SCShareableContent
        do {
            content = try await loadShareableContent()
        } catch {
            throw GatoChismosoError.systemAudioUnavailable(
                "Activa Grabacion de pantalla en Privacidad y seguridad y vuelve a abrir la app."
            )
        }
        guard let display = content.displays.first else { throw GatoChismosoError.noDisplays }

        systemOutputName = AudioDeviceService.defaultOutputName()
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let streamConfiguration = SCStreamConfiguration()
        streamConfiguration.width = 2
        streamConfiguration.height = 2
        streamConfiguration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        streamConfiguration.queueDepth = 3
        streamConfiguration.showsCursor = false
        streamConfiguration.capturesAudio = true
        streamConfiguration.sampleRate = 48_000
        streamConfiguration.channelCount = 2
        streamConfiguration.excludesCurrentProcessAudio = true

        let stream = SCStream(filter: filter, configuration: streamConfiguration, delegate: systemOutput)
        try stream.addStreamOutput(
            systemOutput,
            type: .audio,
            sampleHandlerQueue: DispatchQueue(label: "io.gatochismoso.system-audio", qos: .userInitiated)
        )
        systemStream = stream
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stream.startCapture { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    private func stopSystemAudio() async {
        guard let systemStream else { return }
        await withCheckedContinuation { continuation in
            systemStream.stopCapture { _ in continuation.resume() }
        }
        self.systemStream = nil
    }

    private func writeHealthFile(warnings: [String], transcriptURL: URL?) throws {
        let firstTimes = [microphoneWriter.firstPresentationTime, systemWriter.firstPresentationTime].compactMap { $0 }
        let origin = firstTimes.min { CMTimeCompare($0, $1) < 0 }
        let payload: [String: Any] = [
            "app": "Gato Chismoso",
            "baseName": paths.baseName,
            "startedAt": (startedAt?.ISO8601Format() as Any?) ?? NSNull(),
            "stoppedAt": Date().ISO8601Format(),
            "microphoneDevice": microphoneName,
            "systemOutputDevice": systemOutputName,
            "mixedAudio": paths.mixedM4A.path,
            "microphoneAudio": paths.microphoneM4A.path,
            "systemAudio": paths.systemM4A.path,
            "transcript": (transcriptURL?.path as Any?) ?? NSNull(),
            "provider": configuration.provider.rawValue,
            "warnings": warnings,
            "mixOffsetsSeconds": [
                "microphone": mixOffset(for: microphoneWriter.firstPresentationTime, relativeTo: origin),
                "system": mixOffset(for: systemWriter.firstPresentationTime, relativeTo: origin)
            ],
            "tracks": [
                microphoneStats.healthDictionary(),
                systemStats.healthDictionary()
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: paths.healthJSON, options: .atomic)
    }

    private func mixOffset(for time: CMTime?, relativeTo origin: CMTime?) -> TimeInterval {
        guard let time, let origin, time.isNumeric, origin.isNumeric else { return 0 }
        let seconds = CMTimeGetSeconds(CMTimeSubtract(time, origin))
        guard seconds.isFinite, seconds >= 0, seconds <= 15 else { return 0 }
        return seconds
    }

    private func loadShareableContent() async throws -> SCShareableContent {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ContinuationGate(continuation)
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
                if let content {
                    gate.resume(returning: content)
                } else {
                    gate.resume(throwing: error ?? GatoChismosoError.systemAudioUnavailable(
                        "macOS no devolvio las fuentes disponibles."
                    ))
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 10) {
                gate.resume(throwing: GatoChismosoError.systemAudioUnavailable(
                    "macOS tardo demasiado en responder. Reabre la app y vuelve a intentarlo."
                ))
            }
        }
    }
}

private final class ContinuationGate<Value> {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: Value) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<Value, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let value = continuation
        continuation = nil
        return value
    }
}
