import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import VidplayerModels

public actor DuplicateFinderService {
    private static let partialChunkSize = 64 * 1024
    private static let minDuplicateFileSize: Int64 = 16 * 1024

    private let vectorStore: VectorIndexActor

    public init(vectorStore: VectorIndexActor) {
        self.vectorStore = vectorStore
    }

    public func scan(
        videos: [VideoItem],
        onProgress: @escaping @Sendable (DuplicateScanProgress) -> Void
    ) async -> [DuplicateGroup] {
        // Deduplicate entries pointing to the exact same physical file on disk (e.g. overlapping
        // or nested folder sources) so a single file can never be flagged as a duplicate of itself.
        var seenCanonicalPaths: Set<String> = []
        var distinctFiles: [VideoItem] = []
        distinctFiles.reserveCapacity(videos.count)
        for video in videos {
            guard video.sizeBytes >= Self.minDuplicateFileSize,
                  let path = Self.canonicalFilePath(for: video)
            else { continue }
            if seenCanonicalPaths.insert(path).inserted {
                distinctFiles.append(video)
            }
        }

        guard distinctFiles.count >= 2 else {
            onProgress(DuplicateScanProgress(isScanning: false, stageLabel: "Done", processed: distinctFiles.count, total: distinctFiles.count))
            return []
        }

        var results: [DuplicateGroup] = []

        // Exact file copies via size pre-grouping + 3-point partial SHA-256 (start + mid + end)
        onProgress(DuplicateScanProgress(isScanning: true, stageLabel: "Checking exact file hashes…", processed: 0, total: distinctFiles.count))
        let bySize = Dictionary(grouping: distinctFiles) { $0.sizeBytes }
        let sizeCandidates = bySize.values.filter { $0.count >= 2 }
        var hashedCount = 0
        let totalSizeCandidates = sizeCandidates.reduce(0) { $0 + $1.count }

        for bucket in sizeCandidates {
            if Task.isCancelled { return results }
            var byHash: [String: [VideoItem]] = [:]
            for v in bucket {
                if let url = v.url, url.isFileURL, let digest = Self.partialSHA256(url: url) {
                    byHash[digest, default: []].append(v)
                }
                hashedCount += 1
                onProgress(DuplicateScanProgress(
                    isScanning: true,
                    stageLabel: "Verifying exact copies…",
                    processed: hashedCount,
                    total: max(totalSizeCandidates, 1)
                ))
            }
            for (digest, matches) in byHash where matches.count >= 2 {
                let ranked = Self.rankBestFirst(matches)
                results.append(
                    DuplicateGroup(
                        id: "exact_\(digest.prefix(16))",
                        kind: .exactHash,
                        videos: ranked,
                        recommendedKeeperId: ranked.first?.id,
                        similarity: 1.0
                    )
                )
            }
        }

        onProgress(DuplicateScanProgress(isScanning: false, stageLabel: "Done", processed: distinctFiles.count, total: distinctFiles.count))
        return results.sorted { $0.reclaimableBytes > $1.reclaimableBytes }
    }

    public static func canonicalFilePath(for video: VideoItem) -> String? {
        guard let url = video.url, url.isFileURL else { return nil }
        return url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    // MARK: - Deterministic Pure Helpers (Directly Fuzz-Testable!)

    public static func partialSHA256(url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize > 0
        else { return nil }

        var hasher = SHA256()
        var sizeLE = fileSize.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }

        if fileSize <= Int64(partialChunkSize * 3) {
            if let data = try? handle.readToEnd(), !data.isEmpty {
                hasher.update(data: data)
            } else {
                return nil
            }
        } else {
            let offsets: [UInt64] = [
                0,
                UInt64(max(0, (fileSize / 2) - Int64(partialChunkSize / 2))),
                UInt64(max(0, fileSize - Int64(partialChunkSize))),
            ]
            for off in offsets {
                do {
                    try handle.seek(toOffset: off)
                    if let chunk = try handle.read(upToCount: partialChunkSize), !chunk.isEmpty {
                        hasher.update(data: chunk)
                    }
                } catch {
                    return nil
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Computes a 64-bit difference hash (dHash) from a 9x8 grayscale downsample of a CGImage.
    public static func dHash(_ image: CGImage) -> UInt64? {
        let width = 9
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hash: UInt64 = 0
        var bit: UInt64 = 0
        for row in 0 ..< height {
            let rowOffset = row * width
            for col in 0 ..< (width - 1) {
                if pixels[rowOffset + col] > pixels[rowOffset + col + 1] {
                    hash |= (1 << bit)
                }
                bit += 1
            }
        }
        return hash
    }

    public static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }

    public static func fingerprintSimilarity(_ a: [UInt64], _ b: [UInt64]) -> Float {
        let count = min(a.count, b.count)
        guard count > 0 else { return 0 }
        var totalSim: Float = 0
        for i in 0 ..< count {
            let dist = hammingDistance(a[i], b[i])
            totalSim += Float(64 - dist) / 64.0
        }
        return totalSim / Float(count)
    }

    public static func durationsAreCompatible(_ aMs: Int64, _ bMs: Int64) -> Bool {
        if aMs <= 0 || bMs <= 0 { return true }
        let diff = abs(aMs - bMs)
        let maxDur = max(aMs, bMs)
        let tolerance = max(Int64(3_500), Int64(Double(maxDur) * 0.05))
        return diff <= tolerance
    }

    public static func rankBestFirst(_ videos: [VideoItem]) -> [VideoItem] {
        videos.sorted { a, b in
            let aPixels = Int64(a.videoWidth) * Int64(a.videoHeight)
            let bPixels = Int64(b.videoWidth) * Int64(b.videoHeight)
            if aPixels != bPixels { return aPixels > bPixels }
            if a.isHDR != b.isHDR { return a.isHDR }
            if a.sizeBytes != b.sizeBytes { return a.sizeBytes > b.sizeBytes }
            if a.isFavorite != b.isFavorite { return a.isFavorite }
            if a.durationMs != b.durationMs { return a.durationMs > b.durationMs }
            return a.createdAt < b.createdAt
        }
    }

    // MARK: - Internal Helpers

    private static func computeVisualFingerprint(for video: VideoItem) async -> [UInt64] {
        if let url = video.url, url.isFileURL {
            let asset = AVURLAsset(url: url)
            if let dur = try? await asset.load(.duration), dur.isNumeric && dur.seconds.isFinite && dur.seconds >= 1.5 {
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 128, height: 128)
                let tol = CMTime(seconds: 0.6, preferredTimescale: 600)
                gen.requestedTimeToleranceBefore = tol
                gen.requestedTimeToleranceAfter = tol

                var hashes: [UInt64] = []
                for frac in [0.20, 0.50, 0.80] {
                    let t = CMTime(seconds: dur.seconds * frac, preferredTimescale: 600)
                    if let cg = try? await gen.image(at: t).image, let h = dHash(cg) {
                        hashes.append(h)
                    }
                }
                if !hashes.isEmpty { return hashes }
            }
        }
        if let thumbPath = video.thumbnailPath,
           let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: thumbPath) as CFURL, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
           let h = dHash(cg)
        {
            return [h]
        }
        return []
    }

    private static func partitionByDuration(_ videos: [VideoItem]) -> [[VideoItem]] {
        let sorted = videos.sorted { $0.durationMs < $1.durationMs }
        var buckets: [[VideoItem]] = []
        for v in sorted {
            if let idx = buckets.firstIndex(where: { durationsAreCompatible($0[0].durationMs, v.durationMs) }) {
                buckets[idx].append(v)
            } else {
                buckets.append([v])
            }
        }
        return buckets
    }

    private static func candidateDurationPairs(_ videos: [VideoItem]) -> [(String, String)] {
        let sorted = videos.sorted { $0.durationMs < $1.durationMs }
        var pairs: [(String, String)] = []
        for i in 0 ..< sorted.count {
            for j in (i + 1) ..< sorted.count {
                if durationsAreCompatible(sorted[i].durationMs, sorted[j].durationMs) {
                    pairs.append((sorted[i].id, sorted[j].id))
                } else if sorted[j].durationMs > sorted[i].durationMs + max(3_500, Int64(Double(sorted[j].durationMs) * 0.05)) {
                    break
                }
            }
        }
        return pairs
    }
}
