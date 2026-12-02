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

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw TestFailure.failed(message) }
}

private extension Optional {
    func unwrap(_ message: String) throws -> Wrapped {
        guard let value = self else { throw TestFailure.failed(message) }
        return value
    }
}

private func permissions(at url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard let permissions = attributes[.posixPermissions] as? NSNumber else {
        throw TestFailure.failed("missing POSIX permissions for \(url.lastPathComponent)")
    }
    return permissions.intValue & 0o777
}

private final class ResultBox<T>: @unchecked Sendable {
    var value: Result<T, Error>?
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [TranscriptionProgress] = []

    func append(_ value: TranscriptionProgress) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func snapshot() -> [TranscriptionProgress] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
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

private func testIncrementalCapture(root: URL) throws {
    let paths = try RecordingPaths(recordingsDirectory: root.appendingPathComponent("audio"),
        transcriptsDirectory: root.appendingPathComponent("text"), baseName: "fake-call",
        conversationTitle: "Prueba sintética", temporaryRoot: root)
    let mic = PCMTrackWriter(url: paths.temporaryMicrophoneCAF, stats: TrackStats(name: "mic"), fillsTimelineGaps: true)
    let mac = PCMTrackWriter(url: paths.temporarySystemCAF, stats: TrackStats(name: "mac"), fillsTimelineGaps: true)
    func tone(_ hz: Double) -> AVAudioPCMBuffer {
        let buffer = makeShortToneBuffer()
        for i in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][i] = 0.22 * Float(sin(2 * .pi * hz * Double(i) / 48_000))
        }
        return buffer
    }
    let systemTone = tone(1_300)
    func record(_ ticks: Range<Int>, hz: Double) {
        let micTone = tone(hz)
        for i in ticks {
            let pts = CMTime(value: CMTimeValue(i), timescale: 100)
            mic.write(micTone, presentationTime: pts)
            if i >= 25 { mac.write(systemTone, presentationTime: pts) }
        }
    }
    func inspect(_ url: URL, expectedDuration: Double, micHz: Double) throws {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        try expect(abs(Double(file.length) / rate - expectedDuration) < 0.08, "export should contain only requested seconds")
        file.framePosition = AVAudioFramePosition(0.4 * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
        try file.read(into: buffer)
        let samples = buffer.floatChannelData![0]
        for frequency in [micHz, 1_300] {
            var sine = 0.0, cosine = 0.0
            for i in 0..<Int(buffer.frameLength) {
                let angle = Double(i) * 2 * .pi * frequency / rate
                sine += Double(samples[i]) * sin(angle)
                cosine += Double(samples[i]) * cos(angle)
            }
            try expect(hypot(sine, cosine) / Double(buffer.frameLength) > 0.025,
                       "render should retain both requested source tones (\(frequency) Hz)")
        }
    }
    func recognized(_ text: String) throws -> TranscriptionService.Recognition {
        let word: [String: Any] = ["text": text, "start": 0.82, "end": 0.98, "type": "word", "speaker_id": "speaker_0"]
        let payload: [String: Any] = ["text": text, "words": [word], "language_code": "es"]
        let raw = try JSONSerialization.data(withJSONObject: payload)
        return TranscriptionService.Recognition(text: text, segments: [SpeakerSegment(text: text, start: 0.82, speaker: "speaker_0")],
                                               header: "", raw: raw)
    }
    record(0..<238, hz: 300)
    let first = try FrozenAudio(writers: [mic, mac], after: 0)
    record(238..<459, hz: 600)
    let second = try FrozenAudio(writers: [mic, mac], after: first.end)
    record(459..<627, hz: 900)
    mic.close()
    mac.close()
    let macPieces = mac.seal().map { AudioPiece(url: $0.url, start: $0.start + 0.25, duration: $0.duration) }
    try waitFor { try await AudioProcessor.render(tracks: [mic.seal(), macPieces], destination: paths.mixedM4A, mixVolumes: true) }
    try FileManager.default.removeItem(at: paths.temporaryDirectory)
    try expect(abs(first.end - 2.38) < 0.001 && abs(second.end - 4.59) < 0.001, "boundaries come from written samples")
    let firstURL = try waitFor { try await first.render() }
    let secondURL = try waitFor { try await second.render() }
    try inspect(firstURL, expectedDuration: 2.38, micHz: 300)
    try inspect(secondURL, expectedDuration: 2.21, micHz: 600)
    func append(_ snapshot: FrozenAudio, url: URL, text: String) throws {
        _ = try waitFor {
            try await IncrementalTranscript.append(audioURL: url, from: snapshot.start, through: snapshot.end,
                final: false, paths: paths, provider: .elevenLabs) { _ in try recognized(text) }
        }
    }
    try append(first, url: firstURL, text: "primera")
    let previousTXT = try Data(contentsOf: paths.transcriptTXT)
    let previousJSON = try Data(contentsOf: paths.transcriptJSON)
    enum ProviderError: Error { case offline }
    do {
        _ = try waitFor {
            try await IncrementalTranscript.append(audioURL: secondURL, from: second.start, through: second.end,
                final: false, paths: paths, provider: .elevenLabs) { _ in throw ProviderError.offline }
        }
        throw TestFailure.failed("provider rejection should propagate")
    } catch ProviderError.offline {}
    try expect(try Data(contentsOf: paths.transcriptTXT) == previousTXT, "error must preserve the partial transcript")
    try expect(try Data(contentsOf: paths.transcriptJSON) == previousJSON, "error must preserve exact saved progress")
    try append(second, url: secondURL, text: "segunda")
    // Simulate termination between publication of the authoritative JSON and replacement of TXT.
    try FileProtection.write(previousTXT, to: paths.transcriptTXT)
    _ = try IncrementalTranscript.checkpoint(paths)
    try expect(try String(contentsOf: paths.transcriptTXT).contains("segunda"), "opening the checkpoint repairs an interrupted publication")
    do {
        try append(second, url: secondURL, text: "duplicada")
        throw TestFailure.failed("duplicate cut must not publish twice")
    } catch IncrementalError.invalidCheckpoint {}
    let saved = try IncrementalTranscript.checkpoint(paths).unwrap("checkpoint should survive reopening")
    try expect(!saved.isComplete && abs(saved.end - 4.59) < 0.001, "a saved partial should expose its real coverage")
    let finalURL = try waitFor {
        try await IncrementalTranscript.finishRemainder(audioURL: paths.mixedM4A, paths: paths, saved: saved, provider: .elevenLabs) { tail in
            try inspect(tail, expectedDuration: 1.68, micHz: 900)
            return try recognized("última")
        }
    }
    let doc = try waitFor { try await TranscriptLibrary.load(finalURL) }
    try expect(doc.segments.map(\.text) == ["primera", "segunda", "última"], "reader should see all cuts exactly once")
    try expect(doc.segments.map(\.timestamp) == ["00:00:00", "00:00:03", "00:00:05"], "readable timestamps should offset before rounding")
    try expect(zip(doc.segments.map(\.startTime), [0.82, 3.20, 5.41]).allSatisfy { abs($0 - $1) < 0.001 },
               "playback should use the absolute, subsecond provider offsets")
    try expect(Set(doc.speakers).count == 3, "unverified speakers from separate requests must have distinct labels")
    let exported = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.transcriptJSON)) as! [String: Any]
    let words = exported["words"] as! [[String: Any]]
    try expect(abs((words[1]["start"] as! Double) - 3.20) < 0.001 &&
               abs((words[2]["end"] as! Double) - 5.57) < 0.001, "Scribe word bounds must be usable on the entire recording")
    try expect(words[0]["speaker_id"] as! String != words[1]["speaker_id"] as! String, "raw word labels must be scoped by request")
    try expect(try IncrementalTranscript.checkpoint(paths)?.isComplete == true, "tail must finish the same transcript")
    try testLargeOpenAIRequests(root: root.appendingPathComponent("oversized"), mixed: paths.mixedM4A)
    try expect(try permissions(at: paths.transcriptTXT) == 0o600 && permissions(at: paths.transcriptJSON) == 0o600,
               "partial outputs should be private")
}

private func testLargeOpenAIRequests(root: URL, mixed: URL) throws {
    let paths = try RecordingPaths(recordingsDirectory: root, transcriptsDirectory: root,
                                  baseName: "large-cuts", temporaryRoot: root)
    let padded = root.appendingPathComponent("large-input.m4a")
    try FileManager.default.copyItem(at: mixed, to: padded)
    // A real playable M4A, extended by a valid MP4 free-space box to cross the vendor's actual byte limit.
    let limit = TranscriptionService.openAIUploadLimit
    let file = try FileHandle(forWritingTo: padded)
    let originalLength = try file.seekToEnd()
    var boxBytes = UInt32(limit).bigEndian
    try file.write(contentsOf: withUnsafeBytes(of: &boxBytes) { Data($0) })
    try file.write(contentsOf: Data("free".utf8))
    try file.truncate(atOffset: originalLength + UInt64(limit))
    try file.close()
    let duration = 6.27
    let health = try JSONSerialization.data(withJSONObject: ["capturedAudioSeconds": duration])
    try FileProtection.write(health, to: paths.healthJSON)
    var count = 0
    func response(_ audio: URL, byteLimit: Int) throws -> TranscriptionService.Recognition {
        try expect(try IncrementalTranscript.byteCount(audio) < byteLimit, "every provider request must respect the encoded file limit")
        count += 1
        let phrase = "frase \(count)"
        let item: [String: Any] = ["speaker": "A", "start": 0.10, "end": 0.13, "text": phrase]
        let payload: [String: Any] = ["segments": [item], "text": phrase]
        return TranscriptionService.Recognition(text: phrase, segments: [.init(text: phrase, start: 0.10, speaker: "A")],
                                             header: "", raw: try JSONSerialization.data(withJSONObject: payload))
    }
    do {
        _ = try waitFor {
            try await IncrementalTranscript.append(audioURL: padded, from: 0, through: duration, final: false,
                                                   paths: paths, provider: .openAI) { part in
                let recognized = try response(part, byteLimit: limit)
                if count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                return recognized
            }
        }
        throw TestFailure.failed("cancelling the second upload must interrupt the manual request")
    } catch is CancellationError {}
    let first = try IncrementalTranscript.checkpoint(paths).unwrap("first successful subrequest must survive cancellation")
    try expect(abs(first.end - duration / 2) < 0.001 && !first.isComplete, "cancelled part must not advance coverage")
    let tailLimit = 10_000
    enum Offline: Error { case interrupted }
    do {
        _ = try waitFor {
            try await IncrementalTranscript.finishRemainder(audioURL: mixed, paths: paths, saved: first, provider: .openAI,
                                                          uploadLimit: tailLimit) { part in
                let recognized = try response(part, byteLimit: tailLimit)
                if count == 4 { throw Offline.interrupted }
                return recognized
            }
        }
        throw TestFailure.failed("test tail should fail on the second subrequest")
    } catch Offline.interrupted {}
    let afterFailure = try IncrementalTranscript.checkpoint(paths).unwrap("tail failure should retain intermediate work")
    try expect(afterFailure.end > first.end && afterFailure.end < duration, "resume from the last successful tail part")
    let finished = try waitFor {
        try await IncrementalTranscript.finishRemainder(audioURL: mixed, paths: paths, saved: afterFailure, provider: .openAI,
                                                      uploadLimit: tailLimit) { try response($0, byteLimit: tailLimit) }
    }
    let doc = try waitFor { try await TranscriptLibrary.load(finished) }
    try expect(!doc.segments.contains { ["frase 2", "frase 4"].contains($0.text) }, "cancelled or failed results must not appear")
    let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.transcriptJSON)) as! [String: Any]
    let parts = metadata["parts"] as! [[String: Any]]
    let segments = metadata["segments"] as! [[String: Any]]
    var end = 0.0
    for (part, turn) in zip(parts, segments) {
        let start = part["start"] as! Double
        try expect(abs(start - end) < 0.00001, "committed requests must tile the timeline without gaps or duplicates")
        try expect(abs((turn["start"] as! Double) - (start + 0.10)) < 0.00001, "OpenAI segment start must be absolute")
        end = part["end"] as! Double
    }
    try expect(abs(end - duration) < 0.001 && metadata["complete"] as? Bool == true,
               "final coverage must stop at the last PCM sample, excluding AAC padding")

    let noTail = try RecordingPaths(recordingsDirectory: root, transcriptsDirectory: root,
                                    baseName: "no-tail", temporaryRoot: root)
    _ = try waitFor { try await IncrementalTranscript.append(audioURL: mixed, from: 0, through: first.end, final: false,
                                       paths: noTail, provider: .openAI) { _ in try response(mixed, byteLimit: limit) } }
    try FileProtection.write(try JSONSerialization.data(withJSONObject: ["capturedAudioSeconds": first.end]), to: noTail.healthJSON)
    let saved = try IncrementalTranscript.checkpoint(noTail).unwrap("manual request should publish")
    _ = try waitFor {
        try await IncrementalTranscript.finishRemainder(audioURL: mixed, paths: noTail, saved: saved, provider: .openAI) { _ in
            throw TestFailure.failed("stopping exactly at the manual cut must not upload encoded padding")
        }
    }
    try expect(try IncrementalTranscript.checkpoint(noTail)?.isComplete == true, "an empty final tail closes locally")
}

private func testQuoteWordAnchors(in directory: URL) throws {
    let txt = directory.appendingPathComponent("word-alignment-raw.txt")
    let json = directory.appendingPathComponent("word-alignment-transcription.json")
    let body = "🙂 revisar, revisar hoy"
    try FileProtection.write("[00:00:12] Ana: " + body, to: txt)
    let pieces: [(String, String, Double)] = [
        ("word", "  🙂", 12.125), ("spacing", " ", 12.2), ("word", "revisar,", 12.75),
        ("audio_event", "(fondo)", 13.0), ("spacing", " ", 13.5), ("word", "revisar", 15.625),
        ("spacing", " ", 16.0), ("word", "hoy  ", 16.75)
    ]
    let words: [[String: Any]] = pieces.map { ["type": $0.0, "text": $0.1, "start": $0.2, "speaker_id": "speaker_0"] }
    try JSONSerialization.data(withJSONObject: ["words": words]).write(to: json)
    func turn() throws -> TranscriptSegment { try waitFor { try await TranscriptLibrary.load(txt) }.segments[0] }
    let aligned = try turn()
    let first = aligned.quote(for: (body as NSString).range(of: "revisar"))
    let lastRange = (body as NSString).range(of: "revisar", options: .backwards)
    let last = aligned.quote(for: lastRange)
    try expect(first.seconds == 12.75 && last.seconds == 15.625 && first.text == last.text, "repeated phrases must link to the selected occurrence")
    try expect(!last.usesTurnStartForSelection && aligned.quote(for: nil).seconds == 12.125, "word precision and full turn")
    // Compacted legacy TXT or a manual edit can disagree with the stored provider tokens.
    try FileProtection.write("[00:00:12] Ana: " + body + " editado", to: txt)
    let edited = try turn().quote(for: lastRange)
    try expect(edited.seconds == 12 && edited.sourceTitle("Reunión") == "Reunión · inicio del turno", "unmatched words must explain their turn-level fallback")
    let segments: [[String: Any]] = [["text": body + " editado", "start": 12.125, "speaker": "Ana"]]
    try JSONSerialization.data(withJSONObject: ["segments": segments]).write(to: json)
    let coarse = try turn().quote(for: lastRange)
    try expect(coarse.seconds == 12.125 && coarse.usesTurnStartForSelection, "segment-only source uses exact turn offset")
    try FileManager.default.removeItem(at: txt)
    try FileManager.default.removeItem(at: json)
}

private func runTests() throws {
    try testRecordingLibrary()
    let name = RecordingConfiguration.defaultBaseName(date: Date(timeIntervalSince1970: 0))
    try expect(name.hasPrefix("gato-chismoso-"), "default recording name should use the new prefix")
    try expect(
        ConversationName.normalizedTitle("  Reunion\n  Demo   con Alex  ") == "Reunion Demo con Alex",
        "conversation titles should collapse whitespace"
    )
    try expect(
        ConversationName.slug(for: "Reunion / Demo: Alex 🐈") == "reunion-demo-alex",
        "conversation slugs should remove unsafe punctuation"
    )
    let fixedIdentifier = "20000115-143012-123"
    let namedBase = ConversationName.baseName(
        for: "Reunion Demo",
        recordingIdentifier: fixedIdentifier
    )
    try expect(
        namedBase == "gato-chismoso-reunion-demo--\(fixedIdentifier)",
        "named recordings should keep a readable slug and stable identifier"
    )
    try expect(
        ConversationName.recordingIdentifier(in: namedBase) == fixedIdentifier,
        "named recordings should expose their stable identifier"
    )
    try expect(!ConversationName.isSafeStorageComponent("../escape"), "recording names must reject traversal")
    try expect(!ConversationName.isSafeStorageComponent("bad/name"), "recording names must reject path separators")
    try expect(!ConversationName.isSafeStorageComponent("bad:name"), "recording names must reject colons")

    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("gato-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try waitFor { try await testCaptureRecovery(root: root.appendingPathComponent("recovery")) }
    try testIncrementalCapture(root: root.appendingPathComponent("cuts"))
    let recordings = root.appendingPathComponent("recordings", isDirectory: true)
    let transcripts = root.appendingPathComponent("transcripts", isDirectory: true)
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: transcripts, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recordings.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: transcripts.path)
    let configuration = RecordingConfiguration(
        baseName: "fixture",
        recordingsDirectory: recordings,
        transcriptsDirectory: transcripts
    )
    try expect(configuration.expectedSpeakers == nil, "speaker detection should default to automatic")
    let paths = try RecordingPaths(configuration: configuration, temporaryRoot: root)
    try expect(FileManager.default.fileExists(atPath: recordings.path), "recordings directory should be created")
    try expect(paths.mixedM4A.lastPathComponent == "fixture.m4a", "mixed file name should be stable")
    try expect(try permissions(at: recordings) == 0o700, "recordings directory should be private")
    try expect(try permissions(at: transcripts) == 0o700, "transcripts directory should be private")
    try expect(try permissions(at: paths.temporaryDirectory) == 0o700, "temporary directory should be private")
    do {
        _ = try RecordingPaths(
            recordingsDirectory: recordings,
            transcriptsDirectory: transcripts,
            baseName: "../escape",
            temporaryRoot: root
        )
        throw TestFailure.failed("recording paths should reject unsafe base names")
    } catch GatoChismosoError.invalidRecordingName {
        // Expected.
    }

    let reconstructedPaths = try RecordingPaths(
        recordingsDirectory: recordings,
        transcriptsDirectory: transcripts,
        baseName: "reconstructed",
        temporaryRoot: root
    )
    try expect(
        reconstructedPaths.transcriptTXT.lastPathComponent == "reconstructed-raw.txt",
        "recording paths should be reconstructible from directories and base name"
    )
    let audioPaths = try RecordingPaths(
        audioURL: recordings.appendingPathComponent("from-audio.m4a"),
        transcriptsDirectory: transcripts,
        temporaryRoot: root
    )
    try expect(audioPaths.baseName == "from-audio", "recording paths should derive the base name from audio")

    let privateText = transcripts.appendingPathComponent("private.txt")
    try FileProtection.write("first", to: privateText)
    try expect(try permissions(at: privateText) == 0o600, "private writes should create mode 0600 files")
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: privateText.path)
    try FileProtection.protectFile(at: privateText)
    try expect(try permissions(at: privateText) == 0o600, "file protection should repair existing files")
    try FileProtection.write("replacement", to: privateText)
    try expect(
        try String(contentsOf: privateText, encoding: .utf8) == "replacement",
        "private writes should atomically replace existing contents"
    )
    try expect(try permissions(at: privateText) == 0o600, "replacement writes should remain mode 0600")

    let migrationRecordings = root.appendingPathComponent("migration-recordings", isDirectory: true)
    let migrationTranscripts = root.appendingPathComponent("migration-transcripts", isDirectory: true)
    try FileManager.default.createDirectory(at: migrationRecordings, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: migrationTranscripts, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: migrationRecordings.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: migrationTranscripts.path)
    let legacyArtifact = migrationRecordings.appendingPathComponent("gato-chismoso-legacy.m4a")
    let unrelatedArtifact = migrationRecordings.appendingPathComponent("archivo-ajeno.txt")
    try Data("legacy".utf8).write(to: legacyArtifact)
    try Data("unrelated".utf8).write(to: unrelatedArtifact)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: legacyArtifact.path)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unrelatedArtifact.path)
    try FileProtection.secureOutputDirectory(at: migrationRecordings)
    try FileProtection.secureOutputDirectory(at: migrationTranscripts)
    try expect(try permissions(at: migrationRecordings) == 0o700, "settings should migrate recordings directory privacy")
    try expect(try permissions(at: migrationTranscripts) == 0o700, "settings should migrate transcripts directory privacy")
    try expect(try permissions(at: legacyArtifact) == 0o600, "settings should migrate earlier Gato artifacts")
    try expect(try permissions(at: unrelatedArtifact) == 0o644, "settings should leave unrelated files unchanged")

    let uploadProgress = TranscriptionProgress.uploading(fraction: 0.42)
    try expect(uploadProgress.uploadFraction == 0.42, "upload progress should expose its real fraction")
    try expect(uploadProgress.serverWaitElapsed == nil, "upload progress should not invent server wait time")
    let waitingProgress = TranscriptionProgress.waitingForServer(elapsed: 7)
    try expect(waitingProgress.serverWaitElapsed == 7, "server progress should expose elapsed time")
    try expect(waitingProgress.uploadFraction == nil, "server wait should not expose a made-up fraction")
    let noTranscriptionProgress = ProgressBox()
    let noTranscript = try waitFor {
        try await TranscriptionService.transcribe(
            audioURL: paths.mixedM4A,
            paths: paths,
            provider: .none,
            apiKey: "",
            language: nil,
            expectedSpeakers: nil,
            progress: { noTranscriptionProgress.append($0) }
        )
    }
    try expect(noTranscript == nil, "disabled transcription should return no transcript")
    try expect(
        noTranscriptionProgress.snapshot() == [.preparing, .completed],
        "transcription progress should have deterministic boundary stages"
    )

    let healthURL = recordings.appendingPathComponent("fixture-health.json")
    let initialResult = RecordingResult(
        audioURL: paths.mixedM4A,
        microphoneURL: nil,
        systemAudioURL: nil,
        transcriptURL: nil,
        healthURL: healthURL,
        warnings: ["initial"]
    )
    let completedResult = initialResult.withTranscript(paths.transcriptTXT, warnings: [])
    try expect(completedResult.transcriptURL == paths.transcriptTXT, "result should accept a later transcript")
    try expect(completedResult.warnings.isEmpty, "result should accept updated transcription warnings")

    let formatted = TranscriptFormatter.turns(words: [
        TimedWord(text: "Hola", start: 0, speaker: "speaker_0"),
        TimedWord(text: " mundo", start: 0.3, speaker: "speaker_0"),
        TimedWord(text: "Que tal", start: 3, speaker: "speaker_1")
    ])
    try expect(formatted.contains("[00:00:00] Speaker 1: Hola mundo"), "first speaker turn should be grouped")
    try expect(formatted.contains("[00:00:03] Speaker 2: Que tal"), "second speaker should be labeled")

    let transcriptFixture = """
    # fixture
    # Transcribed: 2026-07-13T12:00:00Z

    [00:00:01] Speaker 1: Hola

    [00:00:03] Speaker 2: Que tal
    segunda linea
    """
    let transcriptFixtureURL = transcripts.appendingPathComponent("fixture-raw.txt")
    try FileProtection.write(transcriptFixture, to: transcriptFixtureURL)
    let parsedDocument = TranscriptDocument.parse(transcriptFixture, sourceURL: transcriptFixtureURL)
    try expect(parsedDocument.title == "fixture", "viewer parser should use the first header as title")
    try expect(parsedDocument.segments.count == 2, "viewer parser should find speaker turns")
    try expect(
        parsedDocument.segments[1].text.contains("segunda linea"),
        "viewer parser should preserve multiline turns"
    )
    try expect(parsedDocument.occurrenceCount(of: "hola") == 1, "viewer search should ignore case")
    try expect(
        parsedDocument.speakers == ["Speaker 1", "Speaker 2"],
        "viewer should expose speakers in first-appearance order"
    )
    let renamedSpeakerDocument = try TranscriptSpeakerEditor.rename(
        "Speaker 1",
        to: "Alex",
        in: transcriptFixtureURL
    )
    try expect(
        renamedSpeakerDocument.speakers == ["Alex", "Speaker 2"],
        "speaker correction should update every matching turn"
    )
    try expect(
        try String(contentsOf: transcriptFixtureURL).contains("[00:00:01] Alex: Hola"),
        "speaker correction should persist in the readable transcript"
    )
    try expect(try permissions(at: transcriptFixtureURL) == 0o600, "speaker correction should preserve privacy")
    let discoveredTranscripts = try waitFor { try await TranscriptLibrary.discover(in: transcripts) }
    try expect(
        discoveredTranscripts.contains(where: { $0.url == transcriptFixtureURL }),
        "viewer library should discover raw transcripts"
    )
    try testQuoteWordAnchors(in: transcripts)
    let loadedDocument = try waitFor { try await TranscriptLibrary.load(transcriptFixtureURL) }
    try expect(loadedDocument.segments.count == 2, "viewer library should load parsed transcripts")
    let disappearingTranscript = transcripts.appendingPathComponent("disappearing-raw.txt")
    try FileProtection.write(transcriptFixture, to: disappearingTranscript)
    _ = try waitFor { try await TranscriptLibrary.load(disappearingTranscript) }
    try FileManager.default.removeItem(at: disappearingTranscript)
    let disappearedIsAvailable = try waitFor {
        await TranscriptLibrary.isAvailable(disappearingTranscript)
    }
    try expect(
        !disappearedIsAvailable,
        "viewer availability should not reuse cached metadata after a transcript is deleted"
    )
    let plainDocument = TranscriptDocument.parse("Texto sin timestamps", sourceURL: transcripts.appendingPathComponent("plain.txt"))
    try expect(!plainDocument.hasTimedSegments, "viewer should fall back to plain text")
    try expect(plainDocument.bodyText == "Texto sin timestamps", "plain text fallback should preserve content")

    let renameRecordings = root.appendingPathComponent("rename-recordings", isDirectory: true)
    let renameTranscripts = root.appendingPathComponent("rename-transcripts", isDirectory: true)
    try FileProtection.ensurePrivateDirectory(at: renameRecordings)
    try FileProtection.ensurePrivateDirectory(at: renameTranscripts)
    let legacyBase = "gato-chismoso-20000114-191600-556"
    let legacyTranscript = renameTranscripts.appendingPathComponent(legacyBase + "-raw.txt")
    let legacyTranscriptJSON = renameTranscripts.appendingPathComponent(legacyBase + "-transcription.json")
    let legacyAudio = renameRecordings.appendingPathComponent(legacyBase + ".m4a")
    let legacyMicrophone = renameRecordings.appendingPathComponent(legacyBase + "-mic.m4a")
    let legacySystem = renameRecordings.appendingPathComponent(legacyBase + "-system.m4a")
    let legacyHealth = renameRecordings.appendingPathComponent(legacyBase + "-health.json")
    let legacyTranscriptText = """
    # \(legacyBase)
    # Transcribed: 2026-07-14T17:41:08Z

    [00:00:01] Speaker 1: Hola
    """
    let providerPayload = Data("{\"provider\":\"unchanged\"}".utf8)
    try FileProtection.write(legacyTranscriptText, to: legacyTranscript)
    try FileProtection.write(providerPayload, to: legacyTranscriptJSON)
    try FileProtection.write(Data("mix".utf8), to: legacyAudio)
    try FileProtection.write(Data("mic".utf8), to: legacyMicrophone)
    try FileProtection.write(Data("system".utf8), to: legacySystem)
    let healthPayload: [String: Any] = [
        "baseName": legacyBase,
        "mixedAudio": legacyAudio.path,
        "microphoneAudio": legacyMicrophone.path,
        "micAudio": legacyMicrophone.path,
        "systemAudio": legacySystem.path,
        "transcript": legacyTranscript.path,
        "customField": "preserve-me"
    ]
    try FileProtection.write(
        JSONSerialization.data(withJSONObject: healthPayload, options: [.prettyPrinted]),
        to: legacyHealth
    )
    let originalTranscriptDate = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes([.modificationDate: originalTranscriptDate], ofItemAtPath: legacyTranscript.path)

    let renameResult = try ConversationLibrary.rename(
        transcriptURL: legacyTranscript,
        recordingsDirectory: renameRecordings,
        to: "Piloto Demo con Alex"
    )
    let renamedBase = "gato-chismoso-piloto-demo-con-alex--20000114-191600-556"
    let renamedTranscript = try renameResult.transcriptURL.unwrap("rename should return its transcript")
    let renamedAudio = try renameResult.audioURL.unwrap("rename should return its audio")
    try expect(renameResult.baseName == renamedBase, "rename should preserve the original identifier")
    try expect(renamedTranscript.lastPathComponent == renamedBase + "-raw.txt", "rename should move transcript TXT")
    try expect(renamedAudio.lastPathComponent == renamedBase + ".m4a", "rename should move mixed audio")
    try expect(!FileManager.default.fileExists(atPath: legacyAudio.path), "rename should remove old audio path")
    try expect(!FileManager.default.fileExists(atPath: legacyTranscript.path), "rename should remove old transcript path")
    try expect(
        try String(contentsOf: renamedTranscript, encoding: .utf8).hasPrefix("# Piloto Demo con Alex"),
        "rename should update the transcript title"
    )
    let renamedProviderJSON = renameTranscripts.appendingPathComponent(renamedBase + "-transcription.json")
    try expect(try Data(contentsOf: renamedProviderJSON) == providerPayload, "rename should not alter provider JSON")
    let renamedHealth = renameRecordings.appendingPathComponent(renamedBase + "-health.json")
    let renamedHealthObject = try JSONSerialization.jsonObject(with: Data(contentsOf: renamedHealth)) as! [String: Any]
    try expect(renamedHealthObject["title"] as? String == "Piloto Demo con Alex", "health should store human title")
    try expect(renamedHealthObject["recordingID"] as? String == "20000114-191600-556", "health should store stable ID")
    try expect(renamedHealthObject["customField"] as? String == "preserve-me", "health should preserve unknown fields")
    try expect(renamedHealthObject["micAudio"] == nil, "health should remove superseded path aliases")
    try expect(renamedHealthObject["mixedAudio"] as? String == renamedAudio.path, "health should update audio path")
    try expect(renamedHealthObject["transcript"] as? String == renamedTranscript.path, "health should update transcript path")
    try expect(try permissions(at: renamedAudio) == 0o600, "renamed audio should remain private")
    try expect(try permissions(at: renamedTranscript) == 0o600, "renamed transcript should remain private")
    let renamedLibrary = try waitFor { try await TranscriptLibrary.discover(in: renameTranscripts) }
    try expect(
        renamedLibrary.first(where: { $0.url == renamedTranscript })?.displayName == "Piloto Demo con Alex",
        "viewer library should show the human title instead of the storage name"
    )
    let renamedTranscriptDate = try renamedTranscript.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    try expect(
        abs((renamedTranscriptDate ?? .distantPast).timeIntervalSince(originalTranscriptDate)) < 1,
        "rename should preserve transcript modification date"
    )

    let collisionBase = ConversationName.baseName(
        for: "Nombre ocupado",
        recordingIdentifier: renameResult.recordingIdentifier
    )
    let collisionAudio = renameRecordings.appendingPathComponent(collisionBase + ".m4a")
    try FileProtection.write(Data("occupied".utf8), to: collisionAudio)
    do {
        _ = try ConversationLibrary.rename(
            transcriptURL: renamedTranscript,
            recordingsDirectory: renameRecordings,
            to: "Nombre ocupado"
        )
        throw TestFailure.failed("rename should reject destination collisions")
    } catch ConversationRenameError.destinationExists(_) {
        // Expected.
    }
    try expect(FileManager.default.fileExists(atPath: renamedAudio.path), "collision must leave source audio untouched")
    try expect(FileManager.default.fileExists(atPath: renamedTranscript.path), "collision must leave source transcript untouched")

    let audioOnlyBase = "gato-chismoso-20000110-165446-900"
    let audioOnlyURL = renameRecordings.appendingPathComponent(audioOnlyBase + ".m4a")
    let audioOnlyHealth = renameRecordings.appendingPathComponent(audioOnlyBase + "-health.json")
    try FileProtection.write(Data("audio-only".utf8), to: audioOnlyURL)
    let audioOnlyHealthPayload: [String: Any] = [
        "app": "Gato Chismoso",
        "baseName": audioOnlyBase,
        "mixedAudio": audioOnlyURL.path,
        "transcript": NSNull()
    ]
    try FileProtection.write(
        JSONSerialization.data(withJSONObject: audioOnlyHealthPayload),
        to: audioOnlyHealth
    )
    let partialCollisionBase = ConversationName.baseName(
        for: "Prueba sin transcript",
        recordingIdentifier: "20000110-165446-900"
    )
    let partialCollisionTranscript = renameTranscripts
        .appendingPathComponent(partialCollisionBase + "-raw.txt")
    try FileProtection.write("residual", to: partialCollisionTranscript)
    do {
        _ = try ConversationLibrary.rename(
            referenceURL: audioOnlyURL,
            recordingsDirectory: renameRecordings,
            transcriptsDirectory: renameTranscripts,
            to: "Prueba sin transcript"
        )
        throw TestFailure.failed("rename should reject a destination artifact missing from the source bundle")
    } catch ConversationRenameError.destinationExists(_) {
        // Expected.
    }
    try expect(FileManager.default.fileExists(atPath: audioOnlyURL.path), "partial collision must leave audio untouched")
    try FileManager.default.removeItem(at: partialCollisionTranscript)
    let audioOnlyResult = try ConversationLibrary.rename(
        referenceURL: audioOnlyURL,
        recordingsDirectory: renameRecordings,
        transcriptsDirectory: renameTranscripts,
        to: "Prueba sin transcript"
    )
    try expect(audioOnlyResult.audioURL != nil, "audio-only rename should keep its audio")
    try expect(audioOnlyResult.transcriptURL == nil, "audio-only rename should not invent a transcript")
    let audioOnlyHealthObject = try JSONSerialization.jsonObject(
        with: Data(contentsOf: renameRecordings.appendingPathComponent(audioOnlyResult.baseName + "-health.json"))
    ) as! [String: Any]
    try expect(audioOnlyHealthObject["title"] as? String == "Prueba sin transcript", "audio-only health should store title")
    try expect(audioOnlyHealthObject["transcript"] is NSNull, "audio-only health should keep transcript null")

    let customBase = "prueba"
    let customAudio = renameRecordings.appendingPathComponent(customBase + ".m4a")
    let customHealth = renameRecordings.appendingPathComponent(customBase + "-health.json")
    try FileProtection.write(Data("custom".utf8), to: customAudio)
    try FileProtection.write(
        JSONSerialization.data(withJSONObject: [
            "app": "Gato Chismoso",
            "baseName": customBase,
            "mixedAudio": customAudio.path
        ]),
        to: customHealth
    )
    let customResult = try ConversationLibrary.rename(
        referenceURL: customAudio,
        recordingsDirectory: renameRecordings,
        transcriptsDirectory: renameTranscripts,
        to: "Prueba CLI antigua"
    )
    try expect(customResult.recordingIdentifier.hasPrefix("legacy-"), "custom alpha names should receive a stable legacy ID")
    try expect(customResult.baseName.hasSuffix(customResult.recordingIdentifier), "legacy ID should remain in the new basename")

    let unrelatedBase = "nota-20000115-120000"
    let unrelatedAudio = renameRecordings.appendingPathComponent(unrelatedBase + ".m4a")
    try FileProtection.write(Data("unrelated".utf8), to: unrelatedAudio)
    do {
        _ = try ConversationLibrary.rename(
            referenceURL: unrelatedAudio,
            recordingsDirectory: renameRecordings,
            transcriptsDirectory: renameTranscripts,
            to: "No tocar"
        )
        throw TestFailure.failed("rename should reject unrelated timestamped audio")
    } catch ConversationRenameError.unrecognizedRecording(_) {
        // Expected.
    }
    try expect(FileManager.default.fileExists(atPath: unrelatedAudio.path), "unrelated audio must remain untouched")

    let transcriptOnlyBase = "gato-chismoso-20000115-120002-222"
    let transcriptOnlyURL = renameTranscripts.appendingPathComponent(transcriptOnlyBase + "-raw.txt")
    try FileProtection.write("# \(transcriptOnlyBase)\n\nSolo texto", to: transcriptOnlyURL)
    let transcriptOnlyResult = try ConversationLibrary.rename(
        referenceURL: transcriptOnlyURL,
        recordingsDirectory: renameRecordings,
        transcriptsDirectory: renameTranscripts,
        to: "Solo transcript"
    )
    try expect(transcriptOnlyResult.audioURL == nil, "transcript-only rename should not invent audio")
    try expect(transcriptOnlyResult.transcriptURL != nil, "transcript-only rename should preserve transcript")

    let stemBase = "gato-chismoso-20000115-120003-333"
    let stemMix = renameRecordings.appendingPathComponent(stemBase + ".m4a")
    let stemMicrophone = renameRecordings.appendingPathComponent(stemBase + "-mic.m4a")
    try FileProtection.write(Data("stem-mix".utf8), to: stemMix)
    try FileProtection.write(Data("stem-mic".utf8), to: stemMicrophone)
    let stemResult = try ConversationLibrary.rename(
        referenceURL: stemMicrophone,
        recordingsDirectory: renameRecordings,
        transcriptsDirectory: renameTranscripts,
        to: "Elegida desde stem"
    )
    try expect(stemResult.audioURL != nil, "stem reference should rename the complete audio bundle")
    try expect(
        FileManager.default.fileExists(
            atPath: renameRecordings.appendingPathComponent(stemResult.baseName + "-mic.m4a").path
        ),
        "stem reference should move the selected stem"
    )

    let rollbackBase = "gato-chismoso-20000115-120001-111"
    let rollbackAudio = renameRecordings.appendingPathComponent(rollbackBase + ".m4a")
    let rollbackInvalidStem = renameRecordings.appendingPathComponent(rollbackBase + "-system.m4a", isDirectory: true)
    try FileProtection.write(Data("rollback".utf8), to: rollbackAudio)
    try FileManager.default.createDirectory(at: rollbackInvalidStem, withIntermediateDirectories: false)
    let rollbackDestinationBase = ConversationName.baseName(
        for: "Falla controlada",
        recordingIdentifier: "20000115-120001-111"
    )
    do {
        _ = try ConversationLibrary.rename(
            referenceURL: rollbackAudio,
            recordingsDirectory: renameRecordings,
            transcriptsDirectory: renameTranscripts,
            to: "Falla controlada"
        )
        throw TestFailure.failed("rename should fail when an artifact is not a regular file")
    } catch ConversationRenameError.renameFailed(_) {
        // Expected.
    }
    try expect(FileManager.default.fileExists(atPath: rollbackAudio.path), "rollback should restore moved audio")
    var rollbackStemIsDirectory: ObjCBool = false
    try expect(
        FileManager.default.fileExists(atPath: rollbackInvalidStem.path, isDirectory: &rollbackStemIsDirectory)
            && rollbackStemIsDirectory.boolValue,
        "rollback should restore the invalid source artifact"
    )
    try expect(
        !FileManager.default.fileExists(
            atPath: renameRecordings.appendingPathComponent(rollbackDestinationBase + ".m4a").path
        ),
        "rollback should not leave destination audio behind"
    )
    try expect(
        !FileManager.default.fileExists(
            atPath: renameRecordings.appendingPathComponent(rollbackDestinationBase + "-system.m4a").path
        ),
        "rollback should not leave destination stems behind"
    )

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

    let gapURL = root.appendingPathComponent("gap-fill.caf")
    let gapStats = TrackStats(name: "gap-fill")
    let gapWriter = PCMTrackWriter(url: gapURL, stats: gapStats, fillsTimelineGaps: true)
    let gapTone = makeShortToneBuffer()
    gapWriter.write(gapTone, presentationTime: CMTime(value: 0, timescale: 48_000))
    gapWriter.write(gapTone, presentationTime: CMTime(value: 96_000, timescale: 48_000))
    gapWriter.close()
    try expect(
        abs(gapWriter.insertedGapSeconds - 1.99) < 0.05,
        "gap filler should report the silence it inserted"
    )
    let gapFile = try AVAudioFile(forReading: gapURL)
    try expect(
        gapFile.length >= 96_000 && gapFile.length <= 96_960,
        "gap filler should backfill silence so the track keeps host-clock alignment"
    )

    let contiguousURL = root.appendingPathComponent("contiguous.caf")
    let contiguousStats = TrackStats(name: "contiguous")
    let contiguousWriter = PCMTrackWriter(url: contiguousURL, stats: contiguousStats, fillsTimelineGaps: true)
    contiguousWriter.write(gapTone, presentationTime: CMTime(value: 0, timescale: 48_000))
    contiguousWriter.write(gapTone, presentationTime: CMTime(value: 480, timescale: 48_000))
    contiguousWriter.close()
    try expect(contiguousWriter.insertedGapSeconds == 0, "contiguous buffers should not trigger silence fill")
    let contiguousFile = try AVAudioFile(forReading: contiguousURL)
    try expect(contiguousFile.length == 960, "contiguous writes should stay untouched")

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
    try expect(try permissions(at: stemA) == 0o600, "exported microphone m4a should be private")
    try expect(try permissions(at: stemB) == 0o600, "exported system m4a should be private")
    try expect(try permissions(at: mixed) == 0o600, "mixed m4a should be private")
    try expect(
        mixedDuration.seconds > baselineDuration.seconds + 0.15,
        "native mix should preserve per-track start offsets"
    )
    try expect(!mixedTracks.isEmpty, "native mix should contain audio")
}

private func testRecordingLibrary() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("gato-library-\(UUID().uuidString)")
    let audio = root.appendingPathComponent("audio")
    let text = root.appendingPathComponent("text")
    try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: text, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func fixture(_ base: String, title: String, started: String, stopped: String?, hasAudio: Bool, hasText: Bool) throws {
        var metadata: [String: Any] = ["app": "Gato Chismoso", "title": title, "startedAt": started, "warnings": ["capture gap"]]
        if let stopped { metadata["stoppedAt"] = stopped }
        try JSONSerialization.data(withJSONObject: metadata).write(to: audio.appendingPathComponent(base + "-health.json"))
        if hasAudio { try Data().write(to: audio.appendingPathComponent(base + ".m4a")) }
        if hasText { try Data("# \(title)\nTexto".utf8).write(to: text.appendingPathComponent(base + "-raw.txt")) }
    }
    try fixture("first", title: "Revisión del sitio", started: "2026-09-07T10:00:00Z", stopped: "2026-09-07T10:05:00Z", hasAudio: true, hasText: true)
    try fixture("older", title: "Solo audio", started: "2026-09-06T10:00:00.000Z", stopped: "2026-09-06T10:02:00.000Z", hasAudio: true, hasText: false)
    try fixture("active", title: "Active", started: "2026-09-08T10:00:00Z", stopped: nil, hasAudio: true, hasText: false)
    try fixture("missing", title: "Missing files", started: "2026-09-06T10:00:00Z", stopped: "2026-09-06T10:01:00Z", hasAudio: false, hasText: false)
    try Data("broken".utf8).write(to: audio.appendingPathComponent("corrupt-health.json"))
    try Data().write(to: audio.appendingPathComponent("unrelated.m4a"))
    try Data().write(to: audio.appendingPathComponent("first-mic.m4a"))
    let entries = try RecordingLibrary.discoverSynchronously(recordings: audio, transcripts: text)
    try expect(entries.count == 2, "library should include only finished sessions with surviving files")
    try expect(entries.first?.title == "Revisión del sitio", "library should sort by recording date, not file changes")
    try expect(entries.first?.duration == 300, "library should calculate duration from capture dates")
    try expect(entries.last?.duration == 120, "library should accept fractional ISO8601 dates")
    try expect(entries.first?.warningCount == 1, "library should retain capture warnings")
    try expect(entries.first?.matches("revision") == true, "search should ignore accents")
    try expect(entries.first?.matches("  SITIO  ") == true, "search should trim and ignore case")
    try expect(entries.first?.matches("unknown") == false, "search should exclude unrelated titles")
    try expect(entries.last?.transcriptURL == nil, "audio-only sessions should remain available")
    let transcript = text.appendingPathComponent("first-raw.txt")
    try expect(RecordingLibrary.audioURL(for: transcript, recordings: audio)?.lastPathComponent == "first.m4a", "playback should resolve the mixed track")
    try expect(RecordingLibrary.audioURL(for: text.appendingPathComponent("missing-raw.txt"), recordings: audio) == nil, "missing audio should stay unavailable")
    try expect(RecordingLibrary.audioURL(for: text.appendingPathComponent("first.txt"), recordings: audio) == nil, "unrecognized transcript filenames must not be paired")
}

do {
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--kill-synthetic-capture" {
        try interruptSyntheticCapture(at: URL(fileURLWithPath: CommandLine.arguments[2]))
    }
    try runTests()
    print("PASS GatoChismosoCoreTests")
} catch {
    fputs("FAIL \(error)\n", stderr)
    exit(1)
}
