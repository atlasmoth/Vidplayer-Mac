import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VidplayerModels

@MainActor
@Observable
public final class HoverPreviewController {
    public let player = AVPlayer()
    public private(set) var activeVideoId: String?
    public private(set) var activeStartPositionMs: Int64?

    private var loopObserver: NSObjectProtocol?

    public init() {
        player.isMuted = true
        player.volume = 0
        player.actionAtItemEnd = .none
    }

    public func startPreview(video: VideoItem, startPositionMs: Int64? = nil) {
        let clampedStartMs: Int64? = if let ms = startPositionMs, ms > 0 { ms } else { nil }
        guard activeVideoId != video.id || activeStartPositionMs != clampedStartMs, let url = video.url else { return }
        stopPreview()
        activeVideoId = video.id
        activeStartPositionMs = clampedStartMs
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        let loopTarget: CMTime = if let ms = clampedStartMs {
            CMTime(seconds: Double(ms) / 1_000.0, preferredTimescale: 600)
        } else {
            .zero
        }
        loopObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.player.seek(
                    to: loopTarget,
                    toleranceBefore: CMTime(seconds: 0.25, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 0.25, preferredTimescale: 600)
                )
                self?.player.play()
            }
        }
        if let ms = clampedStartMs {
            let startTime = CMTime(seconds: Double(ms) / 1_000.0, preferredTimescale: 600)
            let tol = CMTime(seconds: 0.25, preferredTimescale: 600)
            player.seek(to: startTime, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.activeVideoId == video.id else { return }
                    self.player.play()
                }
            }
        } else {
            player.play()
        }
    }

    public func scrubPreview(fraction: Double) {
        guard let dur = player.currentItem?.duration, dur.isNumeric && dur.seconds.isFinite && dur.seconds > 0 else { return }
        let target = CMTime(seconds: dur.seconds * min(max(fraction, 0), 1), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: CMTime(seconds: 0.4, preferredTimescale: 600), toleranceAfter: CMTime(seconds: 0.4, preferredTimescale: 600))
    }

    public func stopPreview() {
        if let loopObserver {
            NotificationCenter.default.removeObserver(loopObserver)
            self.loopObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeVideoId = nil
        activeStartPositionMs = nil
    }
}

public struct FilmstripFrame: Identifiable, @unchecked Sendable {
    public let id: Int
    public let positionMs: Int64
    public let image: CGImage?
    public let isCenter: Bool
}

private final class SendableImageGeneratorBox: @unchecked Sendable {
    let generator: AVAssetImageGenerator
    init(url: URL) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 448, height: 252)
        gen.requestedTimeToleranceBefore = .positiveInfinity
        gen.requestedTimeToleranceAfter = .positiveInfinity
        self.generator = gen
    }

    func image(at time: CMTime) async -> CGImage? {
        try? await generator.image(at: time).image
    }
}

public actor FilmstripService {
    private var currentURL: URL?
    private var generatorBox: SendableImageGeneratorBox?
    private var frameCache: [Int64: CGImage] = [:]
    private var lruOrder: [Int64] = []
    private let maxCachedFrames = 80

    public init() {}

    public func bind(url: URL) {
        if currentURL == url { return }
        currentURL = url
        frameCache.removeAll(keepingCapacity: true)
        lruOrder.removeAll(keepingCapacity: true)
        guard url.isFileURL else {
            generatorBox = nil
            return
        }
        generatorBox = SendableImageGeneratorBox(url: url)
    }

    public func previewFrame(atMs positionMs: Int64) async -> CGImage? {
        guard let box = generatorBox else { return nil }
        let clampedMs = max(0, positionMs)
        let bucket = clampedMs / 500
        if let hit = frameCache[bucket] {
            return hit
        }
        let t = CMTime(value: clampedMs, timescale: 1_000)
        guard let img = await box.image(at: t) else { return nil }
        frameCache[bucket] = img
        lruOrder.append(bucket)
        if lruOrder.count > maxCachedFrames {
            let evicted = lruOrder.removeFirst()
            frameCache.removeValue(forKey: evicted)
        }
        return img
    }

    public func clear() {
        currentURL = nil
        generatorBox = nil
        frameCache.removeAll()
        lruOrder.removeAll()
    }

    public func generateStrip(centerMs: Int64, durationMs: Int64) async -> [FilmstripFrame] {
        guard let img = await previewFrame(atMs: centerMs) else { return [] }
        return [FilmstripFrame(id: 0, positionMs: centerMs, image: img, isCenter: true)]
    }
}

public enum ChapterAndExportService {
    public static func extractEmbeddedChapters(url: URL) async -> [ChapterMarker] {
        let asset = AVURLAsset(url: url)
        guard let locales = try? await asset.load(.availableChapterLocales), let first = locales.first else {
            return []
        }
        guard let groups = try? await asset.loadChapterMetadataGroups(withTitleLocale: first, containingItemsWithCommonKeys: [.commonKeyTitle]) else {
            return []
        }
        var markers: [ChapterMarker] = []
        for (idx, group) in groups.enumerated() {
            let startMs = Int64(max(0, group.timeRange.start.seconds) * 1_000)
            let loaded = try? await group.items.first?.load(.stringValue)
            let title = loaded?.trimmingCharacters(in: .whitespacesAndNewlines)
            markers.append(
                ChapterMarker(
                    startMs: startMs,
                    title: (title?.isEmpty == false ? title! : "Chapter \(idx + 1)"),
                    isAIGenerated: false
                )
            )
        }
        return markers
    }

    public static func saveFramePNG(_ image: CGImage, videoTitle: String, positionMs: Int64) -> URL? {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = pictures.appendingPathComponent("Vidplayer Captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safeTitle = videoTitle.replacingOccurrences(of: "/", with: "-")
        let outURL = folder.appendingPathComponent("\(safeTitle)_\(positionMs / 1000)s.png")
        guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? outURL : nil
    }

    public static func exportClip(
        sourceURL: URL,
        startMs: Int64,
        endMs: Int64,
        destinationURL: URL
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        try? FileManager.default.removeItem(at: destinationURL)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw NSError(domain: "ClipExport", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not initialize exporter"])
        }
        exporter.timeRange = CMTimeRange(
            start: CMTime(value: max(0, startMs), timescale: 1_000),
            end: CMTime(value: max(startMs + 500, endMs), timescale: 1_000)
        )
        try await exporter.export(to: destinationURL, as: .mp4)
    }
}
