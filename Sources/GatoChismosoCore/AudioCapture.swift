import AVFoundation
import CoreMedia
import Foundation
import os
import ScreenCaptureKit

final class PCMTrackWriter {
    let url: URL
    let stats: TrackStats
    private let fillsTimelineGaps: Bool
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var writeError: Error?
    private var closed = false
    private var firstSampleTime: CMTime?
    private var pieces: [AudioPiece] = []
    private let recoverySource: String?
    private var sequence = 0
    private var pieceStart: TimeInterval = 0
    private var pieceURL: URL?
    private var framesWritten: AVAudioFramePosition = 0
    private var gapFramesInserted: AVAudioFramePosition = 0
    private var fileSampleRate: Double = 0
    private var silenceTemplate: AVAudioPCMBuffer?

    init(url: URL, stats: TrackStats, fillsTimelineGaps: Bool = false, recoverySource: String? = nil) {
        self.recoverySource = recoverySource
        self.url = url
        self.stats = stats
        self.fillsTimelineGaps = fillsTimelineGaps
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

    var insertedGapSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        guard gapFramesInserted > 0, fileSampleRate > 0 else { return 0 }
        return Double(gapFramesInserted) / fileSampleRate
    }

    func write(_ buffer: AVAudioPCMBuffer, presentationTime: CMTime) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, writeError == nil else { return }

        do {
            if file == nil {
                var settings = buffer.format.settings
                settings[AVLinearPCMIsNonInterleaved] = false
                sequence += 1
                let nextURL: URL
                if let recoverySource {
                    let name = String(format: "%@-%06d.caf", recoverySource, sequence)
                    nextURL = url.deletingLastPathComponent().appendingPathComponent(name)
                    let origin = firstSampleTime ?? (presentationTime.isNumeric ? presentationTime : nil)
                    let info = CaptureRecovery.PieceInfo(source: recoverySource, sequence: sequence,
                        startInSource: pieceStart, sourceOrigin: origin?.seconds)
                    try CaptureRecovery.preparePiece(at: nextURL, info: info)
                } else {
                    nextURL = sequence == 1 ? url : url.deletingPathExtension()
                        .appendingPathExtension(String(format: "%06d.caf", sequence))
                }
                let audioFile = try AVAudioFile(forWriting: nextURL, settings: settings)
                try FileProtection.protectFile(at: nextURL)
                pieceURL = nextURL
                file = audioFile
                fileSampleRate = audioFile.processingFormat.sampleRate
            }
            if firstSampleTime == nil, presentationTime.isNumeric {
                firstSampleTime = presentationTime
            } else if fillsTimelineGaps, let audioFile = file {
                try backfillTimelineGap(before: presentationTime, into: audioFile)
            }
            try file?.write(from: buffer)
            framesWritten += AVAudioFramePosition(buffer.frameLength)
            stats.record(buffer: buffer)
        } catch {
            writeError = error
            fputs("Gato Chismoso no pudo escribir \(url.lastPathComponent): \(error.localizedDescription)\n", stderr)
        }
    }

    func close() {
        lock.lock()
        closed = true
        sealPiece()
        lock.unlock()
    }

    /// The next buffer opens a new CAF; sealed files are immutable and safe to read while capturing.
    func seal() -> [AudioPiece] {
        lock.lock()
        defer { lock.unlock() }
        sealPiece()
        return pieces
    }

    private func sealPiece() {
        guard let current = file, let pieceURL else { return }
        let duration = Double(current.length) / current.fileFormat.sampleRate
        file = nil
        if duration > 0 {
            pieces.append(AudioPiece(url: pieceURL, start: pieceStart, duration: duration))
            pieceStart += duration
        }
    }

    /// El microfono y el audio del sistema comparten el reloj del host en sus presentation times.
    /// Si la fuente estuvo muerta un rato (p. ej. el SCStream murio y se reconecto), el archivo
    /// quedaria mas corto que la linea de tiempo real y el mix se desfasaria: rellenamos el hueco
    /// con silencio antes de escribir el primer buffer posterior a la caida.
    private func backfillTimelineGap(before presentationTime: CMTime, into audioFile: AVAudioFile) throws {
        guard presentationTime.isNumeric,
              let first = firstSampleTime,
              fileSampleRate > 0 else { return }
        let elapsed = CMTimeGetSeconds(CMTimeSubtract(presentationTime, first))
        guard elapsed.isFinite, elapsed > 0 else { return }
        let expectedFrames = AVAudioFramePosition((elapsed * fileSampleRate).rounded())
        let deficit = expectedFrames - framesWritten
        let threshold = AVAudioFramePosition(fileSampleRate / 2)
        let cap = AVAudioFramePosition(fileSampleRate * 6 * 3600)
        guard deficit > threshold else { return }
        try writeSilence(frames: min(deficit, cap), into: audioFile)
    }

    private func writeSilence(frames: AVAudioFramePosition, into audioFile: AVAudioFile) throws {
        let format = audioFile.processingFormat
        let chunkCapacity = AVAudioFrameCount(max(1, format.sampleRate))
        if silenceTemplate == nil || silenceTemplate?.format != format {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else { return }
            buffer.frameLength = chunkCapacity
            if let channels = buffer.floatChannelData {
                for channel in 0..<Int(format.channelCount) {
                    memset(channels[channel], 0, Int(chunkCapacity) * MemoryLayout<Float>.size)
                }
            }
            silenceTemplate = buffer
        }
        guard let template = silenceTemplate else { return }
        var remaining = frames
        while remaining > 0 {
            let chunk = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), remaining))
            template.frameLength = chunk
            try audioFile.write(from: template)
            framesWritten += AVAudioFramePosition(chunk)
            gapFramesInserted += AVAudioFramePosition(chunk)
            remaining -= AVAudioFramePosition(chunk)
        }
        template.frameLength = chunkCapacity
    }
}

/// AVAudioFormat rejects more than two channels without a layout. The MacBook Air mic array
/// started arriving as 3 channels with no layout (19 nov 2026) and every buffer was dropped.
private func discreteFormat(for asbd: inout AudioStreamBasicDescription) -> AVAudioFormat? {
    guard asbd.mChannelsPerFrame > 2,
          let layout = AVAudioChannelLayout(
            layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | asbd.mChannelsPerFrame
          ) else { return nil }
    return AVAudioFormat(streamDescription: &asbd, channelLayout: layout)
}

private func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
    guard sampleBuffer.isValid,
          CMSampleBufferDataIsReady(sampleBuffer),
          let description = CMSampleBufferGetFormatDescription(sampleBuffer),
          let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
        return nil
    }

    var asbd = streamDescription.pointee
    guard let format = AVAudioFormat(streamDescription: &asbd) ?? discreteFormat(for: &asbd) else { return nil }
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

    /// Se asigna una sola vez antes de arrancar la captura; se invoca en la queue del delegate.
    var onStreamStopped: ((Error) -> Void)?

    init(writer: PCMTrackWriter) {
        self.writer = writer
    }

    var streamError: Error? {
        lock.lock()
        defer { lock.unlock() }
        return capturedError
    }

    func clearError() {
        lock.lock()
        capturedError = nil
        lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        capturedError = error
        lock.unlock()
        fputs("Gato Chismoso perdio el audio del sistema: \(error.localizedDescription)\n", stderr)
        onStreamStopped?(error)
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
    private let recovery: CaptureRecovery
    private let microphoneStats = TrackStats(name: "microphone")
    private let systemStats = TrackStats(name: "system")
    private lazy var microphoneWriter = PCMTrackWriter(
        url: recovery.directory.appendingPathComponent("microfono-000001.caf"),
        stats: microphoneStats, fillsTimelineGaps: true, recoverySource: "microfono"
    )
    private lazy var systemWriter = PCMTrackWriter(
        url: recovery.directory.appendingPathComponent("sistema-000001.caf"),
        stats: systemStats, fillsTimelineGaps: true, recoverySource: "sistema"
    )
    private lazy var microphoneOutput = MicrophoneOutput(
        writer: microphoneWriter
    )
    private lazy var systemOutput = SystemAudioOutput(
        writer: systemWriter
    )
    private var microphoneSession: AVCaptureSession?
    private var systemStream: SCStream?
    private var startedAt: Date?
    private var running = false
    private var microphoneName = "Microfono"
    private var systemOutputName = "Audio de la Mac"

    private let stateLock = NSLock()
    private let recoveryQueue = DispatchQueue(label: "io.gatochismoso.system-recovery", qos: .utility)
    private let logger = Logger(subsystem: "com.spookfrook.gatochismoso", category: "capture")
    private var watchdogTimer: DispatchSourceTimer?
    private var systemRecoveryActive = false
    private var systemRestartCount = 0
    private var systemLastError: String?
    private var systemStreamStartedAt: Date?
    // Microphone recovery state. Only touched on recoveryQueue except for the counters read by snapshot().
    private var microphoneOutage = false
    private var microphoneRestartCount = 0
    private var microphoneLastError: String?
    private var microphoneAttempts = 0
    private var microphoneNextAttemptAt = Date.distantPast
    private var freeDiskBytes: Int64?
    private var watchdogTicks = 0

    public init(configuration: RecordingConfiguration) throws {
        self.configuration = configuration
        paths = try RecordingPaths(configuration: configuration)
        recovery = try CaptureRecovery(paths: paths)
    }

    private var isRunning: Bool {
        withState { running }
    }

    /// Seccion critica sincrona sobre stateLock, segura de llamar desde contextos async.
    private func withState<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    public func start(statusHandler: StatusHandler? = nil) async throws {
        guard !isRunning else { throw GatoChismosoError.alreadyRecording }
        let free = [recovery.directory, paths.recordingsDirectory].compactMap(DiskSpace.availableBytes(at:)).min()
        if let free, free < DiskSpace.minimumToStart {
            try? FileManager.default.removeItem(at: recovery.directory)
            recovery.unlock()
            throw GatoChismosoError.audioExportFailed(
                "Queda poco espacio en el disco (\(DiskSpace.describe(free)) libres). Libera al menos 1 GB antes de grabar."
            )
        }
        withState { freeDiskBytes = free }
        statusHandler?("Preparando microfono...")
        let startedPreparingAudio = Date()

        do {
            try await requestMicrophoneAccess()
            try startMicrophone()
            try await waitForMicrophoneFrames()
            statusHandler?("Conectando audio de la Mac...")
            systemOutput.onStreamStopped = { [weak self] error in
                self?.beginSystemRecovery(reason: error.localizedDescription)
            }
            try await startSystemAudio()
        } catch {
            await stopSystemAudio()
            stopMicrophone()
            microphoneWriter.close()
            systemWriter.close()
            defer { recovery.unlock() }
            if microphoneStats.hasFrames() || systemStats.hasFrames() ||
                microphoneWriter.failureDescription != nil || systemWriter.failureDescription != nil {
                throw GatoChismosoError.audioExportFailed("\(error.localizedDescription) \(recovery.hint)")
            }
            try? FileManager.default.removeItem(at: recovery.directory)
            throw error
        }

        let now = Date()
        let origin = [microphoneWriter.firstPresentationTime, systemWriter.firstPresentationTime].compactMap { $0?.seconds }.min()
        // The microphone may already contain audio while ScreenCaptureKit is connecting. The
        // transport and manual marks use the same origin that the final mix uses.
        if let origin {
            let lead = CMClockGetTime(CMClockGetHostTimeClock()).seconds - origin
            let start = lead >= 0 && lead <= now.timeIntervalSince(startedPreparingAudio) + 0.5
                ? now.addingTimeInterval(-lead) : startedPreparingAudio
            withState { startedAt = start }
        } else { withState { startedAt = now } }
        withState { running = true }
        startWatchdog()
        statusHandler?("Grabando")
    }

    public func stop(
        transcribe: Bool = true,
        sourcesStopped: (() -> Void)? = nil,
        statusHandler: StatusHandler? = nil
    ) async throws -> RecordingResult {
        let wasRunning = withState { () -> Bool in
            guard running else { return false }
            running = false
            return true
        }
        guard wasRunning else { throw GatoChismosoError.notRecording }
        stopWatchdog()
        // A microphone restart may be in flight on recoveryQueue; let it finish before closing.
        recoveryQueue.sync {}
        defer { recovery.unlock() }
        statusHandler?("Cerrando fuentes...")

        await stopSystemAudio()
        stopMicrophone()
        microphoneWriter.close()
        systemWriter.close()
        sourcesStopped?()

        var warnings: [String] = []
        var microphoneURL: URL?
        var systemURL: URL?

        if let failure = microphoneWriter.failureDescription {
            warnings.append("El microfono dejo de escribirse correctamente: \(failure)")
        }
        if let failure = systemWriter.failureDescription {
            warnings.append("El audio de la Mac dejo de escribirse correctamente: \(failure)")
        }
        warnings.append(contentsOf: microphoneRecoveryWarnings())
        warnings.append(contentsOf: systemRecoveryWarnings())

        statusHandler?("Guardando pistas...")
        let micPieces = microphoneWriter.seal()
        let systemPieces = systemWriter.seal()
        if !micPieces.isEmpty {
            do {
                try await AudioProcessor.render(
                    tracks: [micPieces],
                    destination: paths.microphoneM4A
                )
                microphoneURL = paths.microphoneM4A
            } catch {
                warnings.append("La pista del microfono no pudo exportarse: \(error.localizedDescription)")
            }
        } else {
            warnings.append("El microfono dejo de entregar audio durante la grabacion.")
        }

        if !systemPieces.isEmpty {
            do {
                try await AudioProcessor.render(
                    tracks: [systemPieces],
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

        let captured = [(pieces: micPieces, stem: microphoneURL, first: microphoneWriter.firstPresentationTime),
                        (pieces: systemPieces, stem: systemURL, first: systemWriter.firstPresentationTime)]
            .filter { !$0.pieces.isEmpty }
        let origin = captured.compactMap(\.first).min { CMTimeCompare($0, $1) < 0 }
        let rawTracks = captured.map { track -> [AudioPiece] in
            let offset = mixOffset(for: track.first, relativeTo: origin)
            return track.pieces.map { AudioPiece(url: $0.url, start: $0.start + offset, duration: $0.duration) }
        }

        var capturedAudioSeconds = rawTracks.flatMap { $0.map(\.end) }.max()
        var retainSources = configuration.keepTemporaryFiles || microphoneWriter.failureDescription != nil ||
            systemWriter.failureDescription != nil || captured.contains { $0.stem == nil }
        statusHandler?("Creando audio final...")
        do {
            // Render from the same timeline as FrozenAudio; already-exported AAC stems add codec padding.
            try await AudioProcessor.render(tracks: rawTracks, destination: paths.mixedM4A, mixVolumes: rawTracks.count > 1)
        } catch {
            retainSources = true
            let available = captured.filter { $0.stem != nil }
            do {
                guard !available.isEmpty else { throw error }
                try await AudioProcessor.mix(sources: available.compactMap(\.stem),
                    startOffsets: available.map { mixOffset(for: $0.first, relativeTo: origin) }, destination: paths.mixedM4A)
                capturedAudioSeconds = available.compactMap { track in
                    track.pieces.last.map { $0.end + mixOffset(for: track.first, relativeTo: origin) }
                }.max()
                warnings.append("La mezcla se recuperó de las pistas exportadas. \(error.localizedDescription)")
            } catch {
                warnings.append(error.localizedDescription)
                warnings.append(recovery.hint)
                try? writeHealthFile(warnings: warnings, transcriptURL: nil)
                throw GatoChismosoError.audioExportFailed(warnings.joined(separator: " "))
            }
        }
        if retainSources { warnings.append(recovery.hint) }

        var transcriptURL: URL?
        if transcribe, configuration.provider != .none {
            // The CLI may split a large upload here. Publish the PCM boundary before any request.
            try? writeHealthFile(warnings: warnings, transcriptURL: nil, capturedAudioSeconds: capturedAudioSeconds)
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
                    if FileManager.default.fileExists(atPath: paths.transcriptTXT.path) {
                        transcriptURL = paths.transcriptTXT
                    }
                }
            } else {
                warnings.append(GatoChismosoError.missingAPIKey(configuration.provider.displayName).localizedDescription)
            }
        }

        do {
            try writeHealthFile(warnings: warnings, transcriptURL: transcriptURL, capturedAudioSeconds: capturedAudioSeconds)
        } catch {
            // The mix is already saved; losing the report must not turn the recording into a failure.
            warnings.append("No pude guardar el informe de captura: \(error.localizedDescription)")
        }
        if !retainSources {
            do { try FileManager.default.removeItem(at: recovery.directory) }
            catch { warnings.append(recovery.hint) }
        }
        // Older builds put their recoverable CAFs here; rmdir only accepts an empty directory.
        _ = rmdir(paths.temporaryDirectory.path)
        statusHandler?(transcriptURL == nil ? "Audio guardado" : "Audio y transcript guardados")

        return RecordingResult(
            audioURL: paths.mixedM4A,
            microphoneURL: microphoneURL,
            systemAudioURL: systemURL,
            transcriptURL: transcriptURL,
            healthURL: paths.healthJSON,
            warnings: warnings,
            conversationTitle: configuration.conversationTitle,
            recordingIdentifier: configuration.recordingIdentifier
        )
    }

    /// Cuts both writers at a buffer boundary. The private links live until this export finishes,
    /// even when Stop is pressed and the recorder cleans up its working directory.
    public func freezeAudio(after lower: TimeInterval) throws -> FrozenAudio {
        guard isRunning else { throw GatoChismosoError.notRecording }
        return try FrozenAudio(writers: [microphoneWriter, systemWriter], after: lower)
    }

    public func snapshot(now: Date = Date()) -> RecorderSnapshot {
        stateLock.lock()
        let recovering = systemRecoveryActive
        let restarts = systemRestartCount
        let micRestarts = microphoneRestartCount
        let started = startedAt
        let micName = microphoneName
        let outputName = systemOutputName
        let free = freeDiskBytes
        stateLock.unlock()
        return RecorderSnapshot(
            elapsed: started.map { now.timeIntervalSince($0) } ?? 0,
            microphone: microphoneStats.snapshot(),
            systemAudio: systemStats.snapshot(),
            microphoneName: micName,
            systemOutputName: outputName,
            systemStreamError: systemOutput.streamError?.localizedDescription,
            systemRecovering: recovering,
            systemRestartCount: restarts,
            microphoneRestartCount: micRestarts,
            writeFailure: microphoneWriter.failureDescription ?? systemWriter.failureDescription,
            freeDiskBytes: free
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
        withState { microphoneName = device.localizedName }

        let session = AVCaptureSession()
        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw GatoChismosoError.microphoneUnavailable("El dispositivo seleccionado no puede abrirse.")
        }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        // Pin the mic to mono 48 kHz Float32 so a device that changes its channel count
        // (the built-in mic array went to 3 channels) still produces the same track format.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false
        ]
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
        withState { microphoneSession = session }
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
        let session = withState { () -> AVCaptureSession? in
            let current = microphoneSession
            microphoneSession = nil
            return current
        }
        session?.stopRunning()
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

        let outputName = AudioDeviceService.defaultOutputName()
        withState { systemOutputName = outputName }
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
        systemOutput.clearError()
        withState {
            systemStream = stream
            systemStreamStartedAt = Date()
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            stream.startCapture { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    private func stopSystemAudio() async {
        let stream = withState { () -> SCStream? in
            let current = systemStream
            systemStream = nil
            return current
        }
        guard let stream else { return }
        await withCheckedContinuation { continuation in
            stream.stopCapture { _ in continuation.resume() }
        }
    }

    // MARK: - Recuperacion del audio del sistema

    /// El SCStream de audio muere en caliente (p. ej. al iniciar un screen share en el navegador,
    /// al bloquear la pantalla o al cambiar la configuracion de displays) y macOS no lo revive.
    /// El delegate avisa a veces; otras veces el stream simplemente deja de entregar buffers,
    /// por eso ademas del callback hay un watchdog que mide el flujo real.
    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: recoveryQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.watchdogTick() }
        timer.resume()
        stateLock.lock()
        watchdogTimer = timer
        stateLock.unlock()
    }

    private func stopWatchdog() {
        stateLock.lock()
        let timer = watchdogTimer
        watchdogTimer = nil
        stateLock.unlock()
        timer?.cancel()
    }

    private func watchdogTick() {
        guard isRunning else { return }
        watchdogTicks += 1
        if watchdogTicks % 5 == 1 {
            let free = DiskSpace.availableBytes(at: recovery.directory)
            withState { freeDiskBytes = free }
        }
        checkMicrophone()

        stateLock.lock()
        let recovering = systemRecoveryActive
        let streamStarted = systemStreamStartedAt
        stateLock.unlock()
        // A failed writer drops every buffer, so the stats look like a dead stream. Restarting
        // ScreenCaptureKit cannot fix a full disk; the failure is reported instead.
        guard !recovering, systemWriter.failureDescription == nil else { return }

        let lastBuffer = systemStats.snapshot().lastBufferAt
        let reference = lastBuffer ?? streamStarted
        guard let reference else { return }
        let staleAfter: TimeInterval = lastBuffer == nil ? 10 : 8
        let silentFor = Date().timeIntervalSince(reference)
        if silentFor > staleAfter {
            beginSystemRecovery(reason: "sin buffers del sistema hace \(Int(silentFor))s")
        }
    }

    private func beginSystemRecovery(reason: String) {
        stateLock.lock()
        let shouldStart = running && !systemRecoveryActive
        if shouldStart {
            systemRecoveryActive = true
            systemLastError = reason
        }
        stateLock.unlock()
        guard shouldStart else { return }
        logger.error("Audio del sistema caido (\(reason, privacy: .public)); reconectando")
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runSystemRecovery()
        }
    }

    private func runSystemRecovery() async {
        var attempt = 0
        while isRunning {
            attempt += 1
            await stopSystemAudio()
            do {
                try await startSystemAudio()
                let count = withState { () -> Int in
                    systemRestartCount += 1
                    return systemRestartCount
                }
                logger.notice("Audio del sistema reconectado (reintento #\(count))")
                if !isRunning { await stopSystemAudio() }
                break
            } catch {
                withState { systemLastError = error.localizedDescription }
                logger.error("Reintento \(attempt) fallo: \(error.localizedDescription, privacy: .public)")
                let backoff = min(15.0, 0.5 * pow(2, Double(min(attempt, 5))))
                try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
        withState { systemRecoveryActive = false }
    }

    // MARK: - Recuperacion del microfono

    /// AirPods that disconnect, a default input that changes or a sleep/wake cycle leave the
    /// AVCaptureSession running with no buffers. The session is rebuilt with the chosen device,
    /// or the system default when that device is gone. The writer fills the gap with silence
    /// when buffers resume, so the mix stays aligned.
    /// Runs on recoveryQueue.
    private func checkMicrophone(now: Date = Date()) {
        guard isRunning, microphoneWriter.failureDescription == nil else { return }
        let lastBuffer = microphoneStats.snapshot().lastBufferAt
        let stale = lastBuffer.map { now.timeIntervalSince($0) > 5 } ?? true

        if !stale {
            if microphoneOutage {
                microphoneOutage = false
                microphoneAttempts = 0
                let count = withState { () -> Int in
                    microphoneRestartCount += 1
                    return microphoneRestartCount
                }
                logger.notice("Microfono reconectado (#\(count))")
            }
            return
        }
        if !microphoneOutage {
            microphoneOutage = true
            logger.error("Microfono sin buffers; reconectando")
        }
        guard now >= microphoneNextAttemptAt else { return }
        microphoneAttempts += 1
        microphoneNextAttemptAt = now.addingTimeInterval(min(30, 2 * pow(2, Double(min(microphoneAttempts, 4)))))
        stopMicrophone()
        do {
            try startMicrophone()
        } catch {
            withState { microphoneLastError = error.localizedDescription }
            logger.error("Reintento de microfono \(self.microphoneAttempts) fallo: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func microphoneRecoveryWarnings(now: Date = Date()) -> [String] {
        stateLock.lock()
        let restarts = microphoneRestartCount
        let lastError = microphoneLastError
        let started = startedAt
        stateLock.unlock()

        var warnings: [String] = []
        let gapSeconds = Int(microphoneWriter.insertedGapSeconds.rounded())
        if restarts > 0 {
            let times = restarts == 1 ? "1 vez" : "\(restarts) veces"
            warnings.append(
                "El micrófono se cortó y se reconectó automáticamente \(times)"
                    + (gapSeconds > 0 ? " (~\(gapSeconds)s quedaron en silencio)." : ".")
            )
        }
        if let lastBuffer = microphoneStats.snapshot().lastBufferAt,
           let started,
           now.timeIntervalSince(lastBuffer) > 15 {
            var message = "El micrófono dejó de llegar en el minuto "
                + formatOffset(lastBuffer.timeIntervalSince(started))
                + " y no se recuperó; desde ahí solo quedó el audio de la Mac."
            if let lastError { message += " Último error: \(lastError)" }
            warnings.append(message)
        }
        return warnings
    }

    private func systemRecoveryWarnings(now: Date = Date()) -> [String] {
        stateLock.lock()
        let restarts = systemRestartCount
        let lastError = systemLastError
        let startedAt = startedAt
        stateLock.unlock()

        var warnings: [String] = []
        let gapSeconds = Int(systemWriter.insertedGapSeconds.rounded())
        if restarts > 0 {
            let times = restarts == 1 ? "1 vez" : "\(restarts) veces"
            warnings.append(
                "El audio de la Mac se cayo y se reconecto automaticamente \(times)"
                    + (gapSeconds > 0 ? " (~\(gapSeconds)s quedaron en silencio)." : ".")
            )
        }
        if let lastBuffer = systemStats.snapshot().lastBufferAt,
           let startedAt,
           now.timeIntervalSince(lastBuffer) > 15 {
            var message = "El audio de la Mac dejo de llegar en el minuto "
                + formatOffset(lastBuffer.timeIntervalSince(startedAt))
                + " y no se recupero; desde ahi solo quedo tu microfono."
            if let lastError { message += " Ultimo error: \(lastError)" }
            warnings.append(message)
        }
        return warnings
    }

    private func formatOffset(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func writeHealthFile(warnings: [String], transcriptURL: URL?, capturedAudioSeconds: Double? = nil) throws {
        let firstTimes = [microphoneWriter.firstPresentationTime, systemWriter.firstPresentationTime].compactMap { $0 }
        let origin = firstTimes.min { CMTimeCompare($0, $1) < 0 }
        stateLock.lock()
        let restarts = systemRestartCount
        let lastError = systemLastError
        let micRestarts = microphoneRestartCount
        let micLastError = microphoneLastError
        let startedAt = startedAt
        let microphoneName = microphoneName
        let systemOutputName = systemOutputName
        stateLock.unlock()
        let payload: [String: Any] = [
            "app": "Gato Chismoso",
            "schemaVersion": 2,
            "title": (configuration.conversationTitle as Any?) ?? NSNull(),
            "recordingID": configuration.recordingIdentifier,
            "baseName": paths.baseName,
            "startedAt": (startedAt?.ISO8601Format() as Any?) ?? NSNull(),
            "stoppedAt": Date().ISO8601Format(),
            "microphoneDevice": microphoneName,
            "systemOutputDevice": systemOutputName,
            "mixedAudio": paths.mixedM4A.path,
            "capturedAudioSeconds": (capturedAudioSeconds as Any?) ?? NSNull(),
            "microphoneAudio": paths.microphoneM4A.path,
            "systemAudio": paths.systemM4A.path,
            "transcript": (transcriptURL?.path as Any?) ?? NSNull(),
            "provider": configuration.provider.rawValue,
            "warnings": warnings,
            "mixOffsetsSeconds": [
                "microphone": mixOffset(for: microphoneWriter.firstPresentationTime, relativeTo: origin),
                "system": mixOffset(for: systemWriter.firstPresentationTime, relativeTo: origin)
            ],
            "systemAudioRecovery": [
                "restarts": restarts,
                "insertedSilenceSeconds": systemWriter.insertedGapSeconds,
                "lastError": (lastError as Any?) ?? NSNull()
            ],
            "microphoneRecovery": [
                "restarts": micRestarts,
                "insertedSilenceSeconds": microphoneWriter.insertedGapSeconds,
                "lastError": (micLastError as Any?) ?? NSNull()
            ],
            "tracks": [
                microphoneStats.healthDictionary(),
                systemStats.healthDictionary()
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try FileProtection.write(data, to: paths.healthJSON)
    }

    private func mixOffset(for time: CMTime?, relativeTo origin: CMTime?) -> TimeInterval {
        guard let time, let origin, time.isNumeric, origin.isNumeric else { return 0 }
        let seconds = CMTimeGetSeconds(CMTimeSubtract(time, origin))
        // Ambos relojes son el host clock: una pista que nacio tarde (p. ej. el sistema se
        // reconecto recien a mitad de llamada) lleva un offset real mayor a 15s y debe respetarse.
        let elapsedCap = (withState { startedAt }.map { Date().timeIntervalSince($0) } ?? 0) + 60
        guard seconds.isFinite, seconds >= 0, seconds <= max(15, elapsedCap) else { return 0 }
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
