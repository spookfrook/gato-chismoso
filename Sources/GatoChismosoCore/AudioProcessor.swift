import AVFoundation
import Foundation

/// One sealed piece in the time base of the conversation.
struct AudioPiece {
    let url: URL
    let start: TimeInterval
    let duration: TimeInterval

    var end: TimeInterval { start + duration }
}

public enum AudioProcessor {
    public static func exportM4A(source: URL, destination: URL) async throws {
        try await export(sources: [source], destination: destination, mixVolumes: false)
    }

    public static func mix(
        sources: [URL],
        startOffsets: [TimeInterval] = [],
        destination: URL
    ) async throws {
        guard !sources.isEmpty else { throw GatoChismosoError.noAudioCaptured }
        let offsets = startOffsets.count == sources.count
            ? startOffsets.map { max(0, $0) }
            : Array(repeating: 0, count: sources.count)
        try await export(
            sources: sources,
            startOffsets: offsets,
            destination: destination,
            mixVolumes: sources.count > 1
        )
    }

    private static func export(
        sources: [URL],
        startOffsets: [TimeInterval] = [],
        destination: URL,
        mixVolumes: Bool
    ) async throws {
        var tracks: [[AudioPiece]] = []
        for (index, source) in sources.enumerated() {
            let duration = try await AVURLAsset(url: source).load(.duration).seconds
            let start = startOffsets.indices.contains(index) ? startOffsets[index] : 0
            tracks.append([AudioPiece(url: source, start: start, duration: duration)])
        }
        try await render(tracks: tracks, destination: destination, mixVolumes: mixVolumes)
    }

    /// Each source gets one composition track, regardless of how many times its writer was sealed.
    static func render(tracks: [[AudioPiece]], from lower: TimeInterval = 0,
                       through upper: TimeInterval = .infinity, destination: URL,
                       mixVolumes: Bool = false) async throws {
        let composition = AVMutableComposition()
        var inputParameters: [AVMutableAudioMixInputParameters] = []

        for pieces in tracks {
            let intersections = pieces.filter { $0.end > lower && $0.start < upper }
            guard !intersections.isEmpty else { continue }
            guard let track = composition.addMutableTrack(withMediaType: .audio,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw GatoChismosoError.audioExportFailed("No se pudo crear la pista de la mezcla.")
            }
            for piece in intersections {
                let asset = AVURLAsset(url: piece.url)
                guard let source = try await asset.loadTracks(withMediaType: .audio).first else {
                    throw GatoChismosoError.audioExportFailed("Falta una pista de audio.")
                }
                let start = max(piece.start, lower)
                let stop = min(piece.end, upper)
                func time(_ seconds: TimeInterval) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 480_000) }
                let range = CMTimeRange(start: time(start - piece.start), end: time(stop - piece.start))
                guard range.duration > .zero else { continue }
                try track.insertTimeRange(range, of: source, at: time(start - lower))
            }
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.setVolume(mixVolumes ? 0.82 : 1, at: .zero)
            inputParameters.append(parameters)
        }
        guard !inputParameters.isEmpty else { throw GatoChismosoError.noAudioCaptured }

        guard let exporter = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetAppleM4A
        ) else {
            throw GatoChismosoError.audioExportFailed("AVFoundation no pudo crear el exportador.")
        }
        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = inputParameters
        exporter.audioMix = audioMix
        try await write(exporter, to: destination)
    }

    /// Restrict an already encoded AAC recording to a time range while preserving its packets.
    /// Only creation of the original mix needs the AppleM4A encoder.
    static func sliceM4A(source: URL, from start: Double, through end: Double, destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        guard end > start, duration > start,
              let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              exporter.supportedFileTypes.contains(.m4a) else {
            throw GatoChismosoError.audioExportFailed("No se pudo extraer el tramo AAC.")
        }
        exporter.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 480_000),
                                         end: CMTime(seconds: min(end, duration), preferredTimescale: 480_000))
        try await write(exporter, to: destination)
    }

    private static func write(_ exporter: AVAssetExportSession, to destination: URL) async throws {
        try Task.checkCancellation()
        let destinationDirectory = destination.deletingLastPathComponent()
        try FileProtection.ensurePrivateDirectory(at: destinationDirectory)
        let stagedDestination = destinationDirectory.appendingPathComponent(
            ".gato-export-\(UUID().uuidString).m4a"
        )
        defer { try? FileManager.default.removeItem(at: stagedDestination) }
        exporter.outputURL = stagedDestination
        exporter.outputFileType = .m4a
        exporter.shouldOptimizeForNetworkUse = true

        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                exporter.exportAsynchronously {
                    switch exporter.status {
                    case .completed:
                        do {
                            try FileProtection.protectFile(at: stagedDestination)
                            let fileManager = FileManager.default
                            if fileManager.fileExists(atPath: destination.path) {
                                _ = try fileManager.replaceItemAt(
                                    destination,
                                    withItemAt: stagedDestination,
                                    backupItemName: nil,
                                    options: [.usingNewMetadataOnly]
                                )
                            } else {
                                try fileManager.moveItem(at: stagedDestination, to: destination)
                            }
                            try FileProtection.protectFile(at: destination)
                            continuation.resume()
                        } catch {
                            try? FileManager.default.removeItem(at: stagedDestination)
                            continuation.resume(throwing: GatoChismosoError.audioExportFailed(
                                "No pude publicar el archivo exportado. \(error.localizedDescription)"
                            ))
                        }
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    case .failed:
                        try? FileManager.default.removeItem(at: stagedDestination)
                        continuation.resume(throwing: GatoChismosoError.audioExportFailed(
                            exporter.error?.localizedDescription ?? "Exportacion cancelada."
                        ))
                    default:
                        continuation.resume(throwing: GatoChismosoError.audioExportFailed(
                            "El exportador termino en un estado inesperado."
                        ))
                    }
                }
            }
        }, onCancel: { exporter.cancelExport() })
    }
}
