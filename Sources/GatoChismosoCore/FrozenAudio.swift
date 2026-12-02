import Foundation

public enum IncrementalError: LocalizedError {
    case noNewAudio, invalidCheckpoint, anotherRequest
    public var errorDescription: String? {
        switch self {
        case .noNewAudio: return "Todavía no hay audio nuevo para transcribir."
        case .invalidCheckpoint: return "El tramo guardado ha cambiado. Vuelve a abrir la transcripción."
        case .anotherRequest: return "Ya hay un tramo en proceso."
        }
    }
}

public final class FrozenAudio {
    public let start: TimeInterval
    public let end: TimeInterval
    let directory: URL
    private let tracks: [[AudioPiece]]

    init(writers: [PCMTrackWriter], after start: TimeInterval) throws {
        let sealed = writers.compactMap { writer -> (Double, [AudioPiece], Bool)? in
            let pieces = writer.seal()
            guard !pieces.isEmpty else { return nil }
            return (writer.firstPresentationTime?.seconds ?? 0, pieces, writer.stats.snapshot().hasRecentBuffers())
        }
        guard let origin = sealed.map({ $0.0 }).min() else { throw IncrementalError.noNewAudio }
        let aligned = sealed.map { first, pieces, _ in
            pieces.map { AudioPiece(url: $0.url, start: $0.start + first - origin, duration: $0.duration) }
        }
        // A source may still deliver the end of its current buffer after the other writer seals.
        // Consume only the common prefix unless the slower channel is already in an outage.
        let ends = aligned.compactMap { $0.last?.end }
        let flowingEnds = zip(aligned, sealed).compactMap { $1.2 ? $0.last?.end : nil }
        guard let end = flowingEnds.min() ?? ends.max(), end - start >= 0.05 else { throw IncrementalError.noNewAudio }
        // An item-replacement directory shares the CAF volume, even for a relocated home.
        // The snapshot can keep its hard links after a successful Stop removes the originals.
        guard let source = aligned.first?.first?.url else { throw IncrementalError.noNewAudio }
        let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                     appropriateFor: source, create: true)
        do {
            try FileProtection.ensurePrivateDirectory(at: directory)
            tracks = try aligned.map { pieces in
                try pieces.filter { $0.start < end && $0.end > start }.map { piece in
                    let link = directory.appendingPathComponent(UUID().uuidString + ".caf")
                    try FileManager.default.linkItem(at: piece.url, to: link)
                    return AudioPiece(url: link, start: piece.start, duration: piece.duration)
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        self.directory = directory
        self.start = start
        self.end = end
    }

    public func render() async throws -> URL {
        let destination = directory.appendingPathComponent("tramo.m4a")
        try await AudioProcessor.render(tracks: tracks, from: start, through: end,
                                        destination: destination, mixVolumes: tracks.count > 1)
        return destination
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}
