import AVFoundation
import Foundation

private enum TestFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let message): return message
        }
    }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw TestFailure.failed(message) }
}

private final class ResultBox<T>: @unchecked Sendable {
    var value: Result<T, Error>?
}

private func waitFor<T>(_ operation: @escaping () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task {
        do { box.value = .success(try await operation()) }
        catch { box.value = .failure(error) }
        semaphore.signal()
    }
    semaphore.wait()
    return try box.value!.get()
}

private func makeTone(at url: URL, frequency: Double) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    let frames = AVAudioFrameCount(44_100)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    let samples = buffer.floatChannelData![0]
    for index in 0..<Int(frames) {
        samples[index] = Float(sin(2 * Double.pi * frequency * Double(index) / 44_100) * 0.2)
    }
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}

private func makeShortToneBuffer() -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
    buffer.frameLength = 480
    for index in 0..<480 {
        buffer.floatChannelData![0][index] = Float(sin(2 * Double.pi * 440 * Double(index) / 48_000) * 0.2)
    }
    return buffer
}

private func runTests() throws {
    let name = RecordingConfiguration.defaultBaseName(date: Date(timeIntervalSince1970: 0))
    try expect(name.hasPrefix("gato-chismoso-"), "default recording name should use the new prefix")

    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("gato-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let recordings = root.appendingPathComponent("recordings", isDirectory: true)
    let transcripts = root.appendingPathComponent("transcripts", isDirectory: true)
    let configuration = RecordingConfiguration(
        baseName: "fixture",
        recordingsDirectory: recordings,
        transcriptsDirectory: transcripts
    )
    let paths = try RecordingPaths(configuration: configuration, temporaryRoot: root)
    try expect(FileManager.default.fileExists(atPath: recordings.path), "recordings directory should be created")
    try expect(paths.mixedM4A.lastPathComponent == "fixture.m4a", "mixed file name should be stable")

    let formatted = TranscriptFormatter.turns(words: [
        TimedWord(text: "Hola", start: 0, speaker: "speaker_0"),
        TimedWord(text: " mundo", start: 0.3, speaker: "speaker_0"),
        TimedWord(text: "Que tal", start: 3, speaker: "speaker_1")
    ])
    try expect(formatted.contains("[00:00:00] Speaker 1: Hola mundo"), "first speaker turn should be grouped")
    try expect(formatted.contains("[00:00:03] Speaker 2: Que tal"), "second speaker should be labeled")

    let meterFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let meterBuffer = AVAudioPCMBuffer(pcmFormat: meterFormat, frameCapacity: 480)!
    meterBuffer.frameLength = 480
    for index in 0..<480 { meterBuffer.floatChannelData![0][index] = 0.25 }
    let stats = TrackStats(name: "test")
    stats.record(buffer: meterBuffer)
    let snapshot = stats.snapshot()
    try expect(snapshot.frames == 480, "meter should count frames")
    try expect(snapshot.level > 0.5, "meter should expose an audible normalized level")

    let lateBufferURL = root.appendingPathComponent("late-buffer.caf")
    let writerStats = TrackStats(name: "late-buffer")
    let writer = PCMTrackWriter(url: lateBufferURL, stats: writerStats)
    let shortTone = makeShortToneBuffer()
    writer.write(shortTone, presentationTime: .zero)
    writer.close()
    let sizeAfterClose = (try lateBufferURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    writer.write(shortTone, presentationTime: CMTime(value: 480, timescale: 48_000))
    let sizeAfterLateWrite = (try lateBufferURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    try expect(sizeAfterClose == sizeAfterLateWrite, "a late buffer must not reopen and truncate a closed track")
    try expect(writerStats.snapshot().frames == 480, "a closed track must ignore late frames")

    let credentialAccount = "__gato-test-\(UUID().uuidString)"
    defer { KeychainStore.delete(account: credentialAccount) }
    try KeychainStore.set("test-secret", for: credentialAccount)
    try expect(KeychainStore.value(for: credentialAccount) == "test-secret", "credential fallback should round-trip")

    let toneA = root.appendingPathComponent("tone-a.caf")
    let toneB = root.appendingPathComponent("tone-b.caf")
    let stemA = root.appendingPathComponent("tone-a.m4a")
    let stemB = root.appendingPathComponent("tone-b.m4a")
    let baselineMix = root.appendingPathComponent("mixed-baseline.m4a")
    let mixed = root.appendingPathComponent("mixed.m4a")
    try makeTone(at: toneA, frequency: 440)
    try makeTone(at: toneB, frequency: 660)
    try waitFor { try await AudioProcessor.exportM4A(source: toneA, destination: stemA) }
    try waitFor { try await AudioProcessor.exportM4A(source: toneB, destination: stemB) }
    try waitFor { try await AudioProcessor.mix(sources: [stemA, stemB], destination: baselineMix) }
    try waitFor {
        try await AudioProcessor.mix(
            sources: [stemA, stemB],
            startOffsets: [0, 0.25],
            destination: mixed
        )
    }

    let baselineAsset = AVURLAsset(url: baselineMix)
    let mixedAsset = AVURLAsset(url: mixed)
    let baselineDuration = try waitFor { try await baselineAsset.load(.duration) }
    let mixedDuration = try waitFor { try await mixedAsset.load(.duration) }
    let mixedTracks = try waitFor { try await mixedAsset.loadTracks(withMediaType: .audio) }
    try expect(FileManager.default.fileExists(atPath: mixed.path), "native mix should create an m4a")
    try expect(
        mixedDuration.seconds > baselineDuration.seconds + 0.15,
        "native mix should preserve per-track start offsets"
    )
    try expect(!mixedTracks.isEmpty, "native mix should contain audio")
}

do {
    try runTests()
    print("PASS GatoChismosoCoreTests")
} catch {
    fputs("FAIL \(error)\n", stderr)
    exit(1)
}
