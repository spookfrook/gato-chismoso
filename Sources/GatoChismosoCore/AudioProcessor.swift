import AVFoundation
import Foundation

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
        let composition = AVMutableComposition()
        var inputParameters: [AVMutableAudioMixInputParameters] = []

        for (index, source) in sources.enumerated() {
            let asset = AVURLAsset(url: source)
            let sourceTracks = try await asset.loadTracks(withMediaType: .audio)
            let duration = try await asset.load(.duration)
            guard let sourceTrack = sourceTracks.first,
                  duration.isValid,
                  duration.seconds > 0,
                  let compositionTrack = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                  ) else {
                throw GatoChismosoError.audioExportFailed("\(source.lastPathComponent) no contiene una pista valida.")
            }

            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration),
                of: sourceTrack,
                at: CMTime(
                    seconds: startOffsets.indices.contains(index) ? startOffsets[index] : 0,
                    preferredTimescale: 48_000
                )
            )
            let parameters = AVMutableAudioMixInputParameters(track: compositionTrack)
            parameters.setVolume(mixVolumes ? 0.82 : 1, at: .zero)
            inputParameters.append(parameters)
        }

        try? FileManager.default.removeItem(at: destination)
        guard let exporter = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetAppleM4A
        ) else {
            throw GatoChismosoError.audioExportFailed("AVFoundation no pudo crear el exportador.")
        }
        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = inputParameters
        exporter.audioMix = audioMix
        exporter.outputURL = destination
        exporter.outputFileType = .m4a
        exporter.shouldOptimizeForNetworkUse = true

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exporter.exportAsynchronously {
                switch exporter.status {
                case .completed:
                    continuation.resume()
                case .failed, .cancelled:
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
    }
}
