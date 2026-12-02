import AVFoundation
import Darwin
import Foundation

/// The CAF data and its ordering survive process termination together. A sidecar is written
/// before opening each new CAF, including the fragment that may still be open when Gato exits.
public final class CaptureRecovery {
    struct PieceInfo: Codable {
        let source: String
        let sequence: Int
        let startInSource: Double
        let sourceOrigin: Double?
    }

    private struct Session: Codable {
        let version: Int
        let baseName: String
        let recordingIdentifier: String
        let title: String?
        let recordingsDirectory: String
    }

    let directory: URL
    private var lockFD: Int32 = -1

    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Gato Chismoso/Recuperacion", isDirectory: true)
    }

    init(paths: RecordingPaths, root: URL? = nil) throws {
        let root = root ?? Self.defaultRoot
        try FileProtection.ensurePrivateDirectory(at: root)
        directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileProtection.ensurePrivateDirectory(at: directory)
        do {
            lockFD = try Self.lock(directory, create: true)
            let session = Session(version: 1, baseName: paths.baseName, recordingIdentifier: paths.recordingIdentifier,
                                  title: paths.conversationTitle, recordingsDirectory: paths.recordingsDirectory.path)
            try FileProtection.write(JSONEncoder().encode(session), to: directory.appendingPathComponent("sesion.json"))
        } catch {
            unlock()
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func lock(_ directory: URL, create: Bool) throws -> Int32 {
        let path = directory.appendingPathComponent("sesion.lock").path
        let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | (create ? O_CREAT | O_EXCL : 0)
        let fd = open(path, flags, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw GatoChismosoError.audioExportFailed("La sesión sigue en uso. Espera a que termine.")
        }
        return fd
    }

    func unlock() {
        guard lockFD >= 0 else { return }
        close(lockFD)
        lockFD = -1
    }

    deinit { unlock() }

    static func preparePiece(at url: URL, info: PieceInfo) throws {
        try FileProtection.write(JSONEncoder().encode(info), to: url.deletingPathExtension().appendingPathExtension("json"))
    }

    var hint: String { "Los originales para recuperar la sesión están en \(directory.path)." }

    /// Writes a separate mix. Neither the original recording nor its CAFs are replaced or deleted.
    /// Missing or damaged fragments are reported and other fragments keep their recorded offsets.
    public static func export(from directory: URL, into destination: URL) async throws -> (url: URL, warnings: [String]) {
        let fd = try lock(directory, create: false)
        defer { close(fd) }
        let manager = FileManager.default
        let decoder = JSONDecoder()
        let session = try decoder.decode(Session.self, from: Data(contentsOf: directory.appendingPathComponent("sesion.json")))
        guard session.version == 1 else { throw GatoChismosoError.audioExportFailed("Formato de recuperación desconocido.") }
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let sidecars = files.filter { $0.pathExtension == "json" && $0.lastPathComponent != "sesion.json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let indexedNames = Set(sidecars.map { $0.deletingPathExtension().lastPathComponent })
        var warnings = files.filter {
            $0.pathExtension == "caf" && !indexedNames.contains($0.deletingPathExtension().lastPathComponent)
        }.map { "Falta la posición del fragmento " + $0.lastPathComponent }.sorted()
        var sources: [String: [AudioPiece]] = [:]
        var origins: [String: Double] = [:]
        for sidecar in sidecars {
            do {
                let info = try decoder.decode(PieceInfo.self, from: Data(contentsOf: sidecar))
                guard ["microfono", "sistema"].contains(info.source), info.sequence > 0,
                      info.startInSource.isFinite, info.startInSource >= 0,
                      info.sourceOrigin?.isFinite != false else { throw CocoaError(.fileReadCorruptFile) }
                if let first = info.sourceOrigin { origins[info.source] = first }
                let caf = sidecar.deletingPathExtension().appendingPathExtension("caf")
                let file = try AVAudioFile(forReading: caf)
                let duration = Double(file.length) / file.fileFormat.sampleRate
                guard duration.isFinite, duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
                let piece = AudioPiece(url: caf, start: info.startInSource, duration: duration)
                sources[info.source, default: []].append(piece)
            } catch {
                warnings.append("\(sidecar.deletingPathExtension().lastPathComponent): \(error.localizedDescription)")
            }
        }
        guard !sources.isEmpty else { throw GatoChismosoError.audioExportFailed("No encontré fragmentos de audio legibles. \(warnings.joined(separator: " "))") }
        let origin = origins.values.min() ?? 0
        let tracks = sources.keys.sorted().map { source in
            let offset = (origins[source] ?? origin) - origin
            return sources[source, default: []].map { piece in
                AudioPiece(url: piece.url, start: piece.start + offset, duration: piece.duration)
            }.sorted { $0.start < $1.start }
        }
        // Fail if the destination exists, including in a race with another recovery. Keeping the
        // output separate also makes an interrupted recovery safe to run again.
        guard mkdir(destination.path, 0o700) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let name = ConversationName.isSafeStorageComponent(session.baseName) ? session.baseName : "grabacion"
        let url = destination.appendingPathComponent(name + ".m4a")
        do {
            try await AudioProcessor.render(tracks: tracks, destination: url, mixVolumes: tracks.count > 1)
            return (url, warnings)
        } catch {
            // Only remove an empty output directory; another writer may have placed a file here.
            _ = rmdir(destination.path)
            throw error
        }
    }

    // MARK: - Sesiones que quedaron abiertas

    /// A capture whose process ended without Stop: crash, forced quit or power loss.
    public struct PendingSession: Identifiable {
        public var id: URL { directory }
        public let directory: URL
        public let title: String?
        public let baseName: String
        public let recordingIdentifier: String
        public let recordingsDirectory: URL
        public let lastWrite: Date
    }

    /// Sessions nobody holds the lock for. A running capture (GUI or CLI) keeps its lock and is
    /// skipped. Folders without any audio fragment are removed: there is nothing to recover.
    public static func pendingSessions(root: URL? = nil) -> [PendingSession] {
        let root = root ?? defaultRoot
        let manager = FileManager.default
        guard let folders = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                             options: .skipsHiddenFiles) else { return [] }
        return folders.compactMap { directory -> PendingSession? in
            guard let fd = try? lock(directory, create: false) else { return nil }
            defer { close(fd) }
            let files = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            let audio = files.filter { $0.pathExtension == "caf" }
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("sesion.json")),
                  let session = try? JSONDecoder().decode(Session.self, from: data), session.version == 1 else { return nil }
            guard !audio.isEmpty else {
                try? manager.removeItem(at: directory)
                return nil
            }
            let lastWrite = audio.compactMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }.max() ?? Date()
            return PendingSession(directory: directory, title: session.title, baseName: session.baseName,
                                  recordingIdentifier: session.recordingIdentifier,
                                  recordingsDirectory: URL(fileURLWithPath: session.recordingsDirectory, isDirectory: true),
                                  lastWrite: lastWrite)
        }.sorted { $0.lastWrite < $1.lastWrite }
    }

    /// Renders the mix next to the other recordings with a capture report, so the library lists it.
    /// The originals are removed only when every fragment was readable.
    public static func restore(_ pending: PendingSession, root: URL? = nil) async throws -> (audioURL: URL, warnings: [String]) {
        let root = root ?? defaultRoot
        let manager = FileManager.default
        let staging = root.appendingPathComponent("export-" + UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        let exported = try await export(from: pending.directory, into: staging)

        try FileProtection.ensurePrivateDirectory(at: pending.recordingsDirectory)
        let stem = ConversationName.isSafeStorageComponent(pending.baseName) ? pending.baseName : "grabacion"
        var base = stem
        var suffix = 1
        func taken(_ name: String) -> Bool {
            manager.fileExists(atPath: pending.recordingsDirectory.appendingPathComponent(name + ".m4a").path) ||
                manager.fileExists(atPath: pending.recordingsDirectory.appendingPathComponent(name + "-health.json").path)
        }
        while taken(base) {
            base = suffix == 1 ? stem + "-recuperada" : stem + "-recuperada-\(suffix)"
            suffix += 1
        }
        let audioURL = pending.recordingsDirectory.appendingPathComponent(base + ".m4a")
        try manager.moveItem(at: exported.url, to: audioURL)

        var warnings = ["Recuperada después de que Gato se cerró sin detener la grabación."] + exported.warnings
        if !exported.warnings.isEmpty {
            warnings.append("Los originales se conservan en \(pending.directory.path).")
        }
        let payload: [String: Any] = [
            "app": "Gato Chismoso",
            "schemaVersion": 2,
            "title": (pending.title as Any?) ?? NSNull(),
            "recordingID": pending.recordingIdentifier,
            "baseName": base,
            "startedAt": NSNull(),
            "stoppedAt": pending.lastWrite.ISO8601Format(),
            "mixedAudio": audioURL.path,
            "transcript": NSNull(),
            "recovered": true,
            "warnings": warnings
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try FileProtection.write(data, to: pending.recordingsDirectory.appendingPathComponent(base + "-health.json"))

        if exported.warnings.isEmpty { try? manager.removeItem(at: pending.directory) }
        return (audioURL, warnings)
    }
}
