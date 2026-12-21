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

    private var loopObserver: NSObjectProtocol?

    public init() {
        player.isMuted = true
        player.volume = 0
        player.actionAtItemEnd = .none
    }

    public func startPreview(video: VideoItem) {
        guard activeVideoId != video.id, let url = video.url else { return }
        stopPreview()
        activeVideoId = video.id
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)
        loopObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.player.seek(to: .zero)
                self?.player.play()
            }
        }
        player.play()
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
    }
}

public struct FilmstripFrame: Identifiable, @unchecked Sendable {
    public let id: Int
    public let positionMs: Int64
    public let image: CGImage?
    public let isCenter: Bool
}

public actor FilmstripService {
    private var currentURL: URL?

    public init() {}

    public func bind(url: URL) {
        currentURL = url
    }

    public func generateStrip(centerMs: Int64, durationMs: Int64) async -> [FilmstripFrame] {
        guard let url = currentURL, durationMs > 0 else { return [] }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 240, height: 135)
        let tol = CMTime(seconds: 0.4, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol

        let span = max(1_500, min(durationMs / 14, 10_000))
        let offsets: [Int64] = [-2 * span, -span, 0, span, 2 * span]
        var frames: [FilmstripFrame] = []

        for (idx, offset) in offsets.enumerated() {
            let pos = min(max(0, centerMs + offset), durationMs)
            let t = CMTime(value: pos, timescale: 1_000)
            let img = try? await gen.image(at: t).image
            frames.append(FilmstripFrame(id: idx, positionMs: pos, image: img, isCenter: idx == 2))
        }
        return frames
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
