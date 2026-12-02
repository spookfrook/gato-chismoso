import AVFoundation
import Darwin
import Foundation

private func checkRecovery(_ condition: Bool, _ detail: String) throws {
    if !condition { throw NSError(domain: "CaptureRecoveryTests", code: 1, userInfo: [NSLocalizedDescriptionKey: detail]) }
}

/// Runs in a child to model real process death while the second CAF of each source is still open.
func interruptSyntheticCapture(at root: URL) throws -> Never {
    let paths = try RecordingPaths(recordingsDirectory: root.appendingPathComponent("audio"),
        transcriptsDirectory: root.appendingPathComponent("text"), baseName: "interrumpida", temporaryRoot: root)
    let session = try CaptureRecovery(paths: paths, root: root.appendingPathComponent("sessions"))
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    func record(_ source: String, _ offset: Double, frequency: Double) -> PCMTrackWriter {
        let writer = PCMTrackWriter(url: session.directory.appendingPathComponent(source + "-000001.caf"),
                                    stats: TrackStats(name: source), fillsTimelineGaps: true, recoverySource: source)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        for i in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][i] = 0.2 * Float(sin(Double(i) * 2 * .pi * frequency / 48_000))
        }
        for i in 0..<20 {
            writer.write(buffer, presentationTime: CMTime(seconds: 500 + offset + Double(i) / 10, preferredTimescale: 48_000))
            if i == 9 { _ = writer.seal() }
        }
        return writer
    }
    let writers = [record("microfono", 0, frequency: 400), record("sistema", 0.25, frequency: 1200)]
    withExtendedLifetime((writers, session)) { _ = kill(getpid(), SIGKILL) }
    exit(2)
}

func testCaptureRecovery(root: URL) async throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--kill-synthetic-capture", root.path]
    try child.run()
    child.waitUntilExit()
    try checkRecovery(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL, "fixture must be killed while writing")
    let fm = FileManager.default
    let directories = try fm.contentsOfDirectory(at: root.appendingPathComponent("sessions"), includingPropertiesForKeys: nil)
    try checkRecovery(directories.count == 1, "one private session should survive")
    let directory = directories[0]
    let names = try fm.contentsOfDirectory(atPath: directory.path)
    for name in ["microfono-000001", "microfono-000002", "sistema-000001", "sistema-000002"] {
        try checkRecovery(names.contains(name + ".caf") && names.contains(name + ".json"), "source, order and sidecar must survive")
    }
    let output = root.appendingPathComponent("output")
    let result = try await CaptureRecovery.export(from: directory, into: output)
    try checkRecovery(result.warnings.isEmpty, "all four fragments should open after SIGKILL")
    let audio = try AVAudioFile(forReading: result.url)
    func power(at seconds: Double, frequency: Double) throws -> Double {
        let rate = audio.processingFormat.sampleRate
        audio.framePosition = AVAudioFramePosition(rate * seconds)
        let buf = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 2048)!
        try audio.read(into: buf)
        var x = 0.0, y = 0.0
        for i in 0..<Int(buf.frameLength) {
            let sample = Double(buf.floatChannelData![0][i])
            let angle = Double(i) * 2 * .pi * frequency / rate
            x += sample * cos(angle)
            y += sample * sin(angle)
        }
        return hypot(x, y) / Double(buf.frameLength)
    }
    try checkRecovery(try power(at: 0.12, frequency: 400) > 0.03 && power(at: 0.12, frequency: 1200) < 0.01, "later source must start later")
    try checkRecovery(try power(at: 1.40, frequency: 400) > 0.03 && power(at: 1.40, frequency: 1200) > 0.03, "both unclosed fragments must be present in the mix")
    let original = try Data(contentsOf: result.url)
    do {
        _ = try await CaptureRecovery.export(from: directory, into: output)
        try checkRecovery(false, "recovery must never overwrite existing output")
    } catch let error as POSIXError where error.code == .EEXIST { }
    try checkRecovery(try original == Data(contentsOf: result.url), "first recovery must be intact")
    try fm.removeItem(at: directory.appendingPathComponent("sistema-000001.caf"))
    let salvage = try await CaptureRecovery.export(from: directory, into: root.appendingPathComponent("salvage"))
    try checkRecovery(salvage.warnings.count == 1 && salvage.warnings[0].contains("sistema-000001"), "must identify damaged or missing fragment")

    let sessions = root.appendingPathComponent("sessions")
    let busyPaths = try RecordingPaths(recordingsDirectory: root.appendingPathComponent("audio"),
        transcriptsDirectory: root.appendingPathComponent("text"), baseName: "en-curso", temporaryRoot: root)
    let busy = try CaptureRecovery(paths: busyPaths, root: sessions)
    let pending = CaptureRecovery.pendingSessions(root: sessions)
    try checkRecovery(pending.count == 1 && pending[0].baseName == "interrumpida", "only the unlocked session must be offered")
    try checkRecovery(fm.fileExists(atPath: busy.directory.path), "a capture in progress must be left alone")
    busy.unlock()
    _ = CaptureRecovery.pendingSessions(root: sessions)
    try checkRecovery(!fm.fileExists(atPath: busy.directory.path), "a session without audio is cleaned up")

    try FileProtection.ensurePrivateDirectory(at: pending[0].recordingsDirectory)
    try Data().write(to: pending[0].recordingsDirectory.appendingPathComponent("interrumpida.m4a"))
    let restored = try await CaptureRecovery.restore(pending[0], root: sessions)
    try checkRecovery(restored.audioURL.lastPathComponent == "interrumpida-recuperada.m4a", "must not overwrite an existing recording")
    try checkRecovery(fm.fileExists(atPath: directory.path), "originals stay when a fragment was damaged")
    let library = try RecordingLibrary.discoverSynchronously(recordings: pending[0].recordingsDirectory,
                                                              transcripts: root.appendingPathComponent("text"))
    try checkRecovery(library.contains { $0.audioURL?.lastPathComponent == "interrumpida-recuperada.m4a" },
                      "the recovered audio must appear in the library")
    try checkRecovery(!fm.contentsOfDirectory(atPath: sessions.path).contains { $0.hasPrefix("export-") }, "staging must be removed")
}
