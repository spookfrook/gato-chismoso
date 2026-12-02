import Foundation
import SwiftUI
#if canImport(GatoChismosoCore)
import GatoChismosoCore
#endif

enum RecordingMarks {
    static let leadIn: TimeInterval = 5

    private static func file(for identifier: String, directory: URL) throws -> URL {
        guard ConversationName.recordingIdentifier(in: identifier) == identifier else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        // Independent of the editable title, so existing marks survive a conversation rename.
        return directory.appendingPathComponent(".gato-marcas", isDirectory: true)
            .appendingPathComponent(identifier + ".json")
    }

    static func load(identifier: String, directory: URL) throws -> [TimeInterval] {
        let url = try file(for: identifier, directory: directory)
        do {
            return try JSONDecoder().decode([TimeInterval].self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    static func add(at elapsed: TimeInterval, identifier: String, directory: URL) throws -> [TimeInterval] {
        guard elapsed.isFinite else { throw CocoaError(.coderInvalidValue) }
        var marks = try load(identifier: identifier, directory: directory)
        let time = max(0, floor((elapsed - leadIn) * 10) / 10)
        guard marks.last != time else { return marks }
        marks.append(time)
        try FileProtection.write(JSONEncoder().encode(marks), to: file(for: identifier, directory: directory))
        return marks
    }
}

struct RecordingMarksView: View {
    let audioURL: URL
    @ObservedObject var playback: TranscriptPlayback
    @State private var marks: [TimeInterval] = []
    @State private var readError: String?

    var body: some View {
        Group {
            if !marks.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Marcas", systemImage: "bookmark.fill").font(.headline)
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(marks, id: \.self) { time in
                                Button(GatoStyle.duration(time)) { playback.seek(to: time, autoplay: true) }
                                    .monospacedDigit().disabled(!playback.available)
                                    .accessibilityLabel("Escuchar desde la marca " + GatoStyle.duration(time))
                            }
                        }
                    }
                }
            } else if let readError {
                Text(readError).font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: audioURL) {
            marks = []
            readError = nil
            let base = audioURL.deletingPathExtension().lastPathComponent
            guard let id = ConversationName.recordingIdentifier(in: base) else { return }
            do { marks = try RecordingMarks.load(identifier: id, directory: audioURL.deletingLastPathComponent()) }
            catch { readError = "No se pudieron leer las marcas de esta grabación." }
        }
    }
}
