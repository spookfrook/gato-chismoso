import Foundation

/// Uncompressed capture costs about 2 GB per hour (mono mic plus stereo Mac audio, Float32 48 kHz).
public enum DiskSpace {
    public static let minimumToStart: Int64 = 1_000_000_000
    /// Below this the recording is still saved, but the user is warned.
    public static let warnBelow: Int64 = 1_000_000_000
    /// Below this Gato stops on its own so there is room left to export the mix.
    public static let stopBelow: Int64 = 400_000_000

    public static func availableBytes(at url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    public static func describe(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Minutes of capture left at the uncompressed rate, rounded down.
    public static func minutesLeft(_ bytes: Int64) -> Int {
        Int(max(0, bytes - stopBelow) / 34_560_000)
    }
}
