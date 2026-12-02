import AppKit
import AVFoundation
import Combine
import Foundation

@main
struct WorkspaceTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("gato-workspace-\(UUID().uuidString)")
        let audio = root.appendingPathComponent("audio")
        let text = root.appendingPathComponent("text")
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: text, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func check(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: message, code: 1) }
        }
        func signal(auth: Bool = true, device: Bool = true, recording: Bool = true, flowing: Bool = true,
                    elapsed: TimeInterval = 20, level: Float = 0.8) -> DeskSignal {
            DeskSignal(authorized: auth, hasDevice: device, recording: recording, flowing: flowing, elapsed: elapsed, level: level)
        }
        try check(signal(auth: false) == .permission && signal(device: false) == .missingDevice, "source prerequisites")
        try check(signal(recording: false) == .idle && signal(flowing: false, elapsed: 1) == .connecting, "idle and initial buffers")
        try check(signal(flowing: false) == .interrupted, "stale nonzero levels must never imply signal")
        try check(signal(level: 0) == .silent && signal(level: .nan) == .silent && signal(level: 0.37) == .audible, "silence and real signal")
        let identifier = "20000118-093015-123"
        let emptyMarks = try RecordingMarks.load(identifier: identifier, directory: audio)
        try check(emptyMarks.isEmpty, "legacy recordings have no marks")
        let first = try RecordingMarks.add(at: 2, identifier: identifier, directory: audio)
        try check(first == [0], "the marker cannot precede the beginning")
        let repeated = try RecordingMarks.add(at: 3, identifier: identifier, directory: audio)
        try check(repeated == first, "repeated marks at zero must not duplicate")
        let saved = try RecordingMarks.add(at: 17.4, identifier: identifier, directory: audio)
        try check(saved.count == 2 && abs(saved[1] - 12.4) < 0.11, "marker includes five seconds of context")
        let renamed = try ConversationName.renamedBaseName(from: "gato-chismoso-original--" + identifier, title: "Nuevo nombre")
        let renamedID = ConversationName.recordingIdentifier(in: renamed)!
        let reloaded = try RecordingMarks.load(identifier: renamedID, directory: audio)
        try check(reloaded == saved, "renaming or reopening a recording must preserve its marks")

        let wav = audio.appendingPathComponent("silent.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32000)!
        buffer.frameLength = 32000
        for index in 0..<32000 { buffer.floatChannelData![0][index] = 0 }
        do {
            let file = try AVAudioFile(forWriting: wav, settings: format.settings)
            try file.write(from: buffer)
        }
        let mixed = audio.appendingPathComponent("fixture.m4a")
        try await AudioProcessor.exportM4A(source: wav, destination: mixed)
        let transcript = text.appendingPathComponent("fixture-raw.txt")
        try "# Revisión del sitio\n\n[00:00:00] Ana: Una decisión.\n[00:00:02] Alex: Otra decisión.".write(to: transcript, atomically: true, encoding: .utf8)
        let playback = TranscriptPlayback()
        playback.load(mixed)
        try check(playback.available && playback.duration > 3.9, "valid audio must be available")
        try check(!playback.playing && playback.position == 0, "opening audio must never autoplay")
        playback.seek(to: 2)
        try check(abs(playback.position - 2) < 0.1 && !playback.playing, "scrubbing must preserve paused state")
        playback.seek(to: -10)
        try check(playback.position == 0, "negative seeks must clamp")
        playback.seek(to: .nan)
        try check(playback.position == 0, "invalid seeks must be ignored")
        playback.seek(to: 999)
        try check(playback.position <= playback.duration, "seek must stay within file")
        playback.rate = 1.5
        playback.seek(to: 1, autoplay: true)
        try check(playback.playing, "timestamp action must start playback")
        let anotherPlayer = TranscriptPlayback()
        anotherPlayer.load(mixed)
        anotherPlayer.toggle()
        try check(anotherPlayer.playing && !playback.playing, "starting audio in another window must pause the previous player")
        anotherPlayer.pause()
        playback.pause()
        try check(!playback.playing, "pause must stop playback")
        playback.load(nil)
        try check(!playback.available && !playback.playing && playback.position == 0, "changing selection must clear playback")
        playback.load(audio.appendingPathComponent("missing.m4a"))
        try check(!playback.available && playback.error != nil, "missing audio must show recoverable error")

        let viewer = TranscriptViewerModel(directory: text, recordingsDirectory: audio)
        viewer.startIfNeeded()
        for _ in 0..<100 where viewer.document == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        try check(viewer.document?.title == "Revisión del sitio", "viewer must open discovered transcript")
        try check(viewer.playback.available && !viewer.playback.playing, "reader must pair audio without autoplay")
        viewer.libraryQuery = "revision"
        try check(viewer.filteredFiles.count == 1, "library search must ignore accents")
        viewer.libraryQuery = "nothing"
        try check(viewer.filteredFiles.isEmpty, "library search must report no results")
        try check(viewer.document?.turnIndices(matching: "decision") == [0, 1], "turn search ignores accents")
        try check(viewer.document?.turnIndices(matching: "decision", speaker: "Alex") == [1], "preserve source index with combined filters")
        try check(viewer.document?.turnIndices(matching: "00:00:02") == [1], "timestamp search")
        try check(viewer.document?.turnIndices(matching: "absent") == [], "empty turn search")
        viewer.query = "decision"
        try check(viewer.matchCount == 2, "text search must count accented matches")
        var loadingFlickered = false
        let observation = viewer.$isLoading.sink { if $0 { loadingFlickered = true } }
        viewer.refresh()
        for _ in 0..<100 where viewer.isRefreshing || viewer.isLoading { try await Task.sleep(nanoseconds: 20_000_000) }
        try check(viewer.query == "decision", "reactivation must preserve current text search")
        try check(!loadingFlickered && viewer.document != nil, "refreshing the same transcript must preserve the visible reader")
        observation.cancel()
        viewer.playback.seek(to: 1, autoplay: true)
        viewer.selectedURL = nil
        try check(!viewer.playback.playing && !viewer.playback.available, "selection changes must stop old audio")
        print("PASS Gato workspace: playback, seeking, pairing, search, refresh, selection")
    }
}
