import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import QuickLookThumbnailing
import SwiftData
import UniformTypeIdentifiers
import VidplayerModels
import VidplayerPlatform

@ModelActor
public actor LibraryDatabaseActor {
    public func fetchSources() -> [MediaSource] {
        let desc = FetchDescriptor<SDMediaSource>(sortBy: [SortDescriptor(\.name)])
        return (try? modelContext.fetch(desc).map { $0.toDomain() }) ?? []
    }

    public func upsertSource(_ source: MediaSource) {
        let targetId = source.id
        let pred = #Predicate<SDMediaSource> { $0.id == targetId }
        if let existing = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first {
            existing.name = source.name
            existing.urlString = source.urlString
            existing.bookmarkData = source.bookmarkData ?? existing.bookmarkData
            existing.typeRaw = source.type.rawValue
            existing.includeSubfolders = source.includeSubfolders
            existing.isAvailable = source.isAvailable
            existing.isLocked = source.isLocked
            existing.videoCount = source.videoCount
            existing.lastSyncedAt = source.lastSyncedAt
        } else {
            modelContext.insert(SDMediaSource(from: source))
        }
        try? modelContext.save()
    }

    public func deleteSource(id: String) {
        let sPred = #Predicate<SDMediaSource> { $0.id == id }
        if let src = try? modelContext.fetch(FetchDescriptor(predicate: sPred)).first {
            modelContext.delete(src)
        }
        let vPred = #Predicate<SDVideoItem> { $0.sourceId == id }
        if let vids = try? modelContext.fetch(FetchDescriptor(predicate: vPred)) {
            for v in vids { modelContext.delete(v) }
        }
        try? modelContext.save()
    }

    public func setSourceLocked(id: String, locked: Bool) {
        let pred = #Predicate<SDMediaSource> { $0.id == id }
        if let src = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first {
            src.isLocked = locked
            try? modelContext.save()
        }
    }

    public func fetchAllVideos() -> [VideoItem] {
        let desc = FetchDescriptor<SDVideoItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        return (try? modelContext.fetch(desc).map { $0.toDomain() }) ?? []
    }

    public func fetchVideo(id: String) -> VideoItem? {
        let pred = #Predicate<SDVideoItem> { $0.id == id }
        return (try? modelContext.fetch(FetchDescriptor(predicate: pred)).first)?.toDomain()
    }

    public func replaceVideos(forSourceId sourceId: String, scanned: [VideoItem]) -> Int {
        let pred = #Predicate<SDVideoItem> { $0.sourceId == sourceId }
        let existingList = (try? modelContext.fetch(FetchDescriptor(predicate: pred))) ?? []
        let existingById = Dictionary(uniqueKeysWithValues: existingList.map { ($0.id, $0) })
        let scannedIds = Set(scanned.map(\.id))

        for old in existingList where !scannedIds.contains(old.id) {
            modelContext.delete(old)
        }

        var newlyAdded = 0
        for item in scanned {
            if let ex = existingById[item.id] {
                ex.fileName = item.fileName
                ex.title = item.title
                ex.urlString = item.urlString
                ex.sizeBytes = item.sizeBytes
                if item.durationMs > 0 { ex.durationMs = item.durationMs }
                ex.modifiedAt = item.modifiedAt
                ex.relativePath = item.relativePath
            } else {
                modelContext.insert(SDVideoItem(from: item))
                newlyAdded += 1
            }
        }

        let sPred = #Predicate<SDMediaSource> { $0.id == sourceId }
        if let src = try? modelContext.fetch(FetchDescriptor(predicate: sPred)).first {
            src.videoCount = scanned.count
            src.isAvailable = true
            src.lastSyncedAt = .now
        }
        try? modelContext.save()
        return newlyAdded
    }

    public func updateVideoMetadata(
        videoId: String,
        thumbnailPath: String?,
        durationMs: Int64?,
        width: Int?,
        height: Int?,
        codec: String?,
        isHDR: Bool?
    ) {
        let pred = #Predicate<SDVideoItem> { $0.id == videoId }
        guard let item = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first else { return }
        if let thumbnailPath { item.thumbnailPath = thumbnailPath }
        if let durationMs, durationMs > 0 { item.durationMs = durationMs }
        if let width, width > 0 { item.videoWidth = width }
        if let height, height > 0 { item.videoHeight = height }
        if let codec { item.videoCodec = codec }
        if let isHDR { item.isHDR = isHDR }
        try? modelContext.save()
    }

    public func markVideoViewed(videoId: String) {
        let pred = #Predicate<SDVideoItem> { $0.id == videoId }
        guard let item = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first else { return }
        item.lastViewedAt = .now
        try? modelContext.save()
    }

    public func toggleFavorite(videoId: String) -> Bool {
        let pred = #Predicate<SDVideoItem> { $0.id == videoId }
        guard let item = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first else { return false }
        item.isFavorite.toggle()
        try? modelContext.save()
        return item.isFavorite
    }

    public func fetchProgressMap() -> [String: PlaybackProgress] {
        let list = (try? modelContext.fetch(FetchDescriptor<SDPlaybackProgress>())) ?? []
        return Dictionary(uniqueKeysWithValues: list.map { ($0.videoId, $0.toDomain()) })
    }

    public func saveProgress(videoId: String, positionMs: Int64, durationMs: Int64) {
        let pred = #Predicate<SDPlaybackProgress> { $0.videoId == videoId }
        if let existing = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first {
            existing.positionMs = positionMs
            if durationMs > 0 { existing.durationMs = durationMs }
            existing.updatedAt = .now
        } else {
            modelContext.insert(SDPlaybackProgress(videoId: videoId, positionMs: positionMs, durationMs: durationMs))
        }
        try? modelContext.save()
    }

    public func clearProgress(videoId: String) {
        let pred = #Predicate<SDPlaybackProgress> { $0.videoId == videoId }
        if let existing = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first {
            modelContext.delete(existing)
            try? modelContext.save()
        }
    }

    public func clearWatchHistory() {
        if let allProgress = try? modelContext.fetch(FetchDescriptor<SDPlaybackProgress>()) {
            for entry in allProgress {
                modelContext.delete(entry)
            }
        }
        if let allVideos = try? modelContext.fetch(FetchDescriptor<SDVideoItem>()) {
            for video in allVideos where video.lastViewedAt != nil {
                video.lastViewedAt = nil
            }
        }
        try? modelContext.save()
    }

    public func fetchPlaylists() -> [PlaylistItem] {
        let desc = FetchDescriptor<SDPlaylist>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        return (try? modelContext.fetch(desc).map { $0.toDomain() }) ?? []
    }

    public func createPlaylist(name: String, initialVideoId: String?) -> PlaylistItem {
        let item = PlaylistItem(name: name, videoIds: initialVideoId.map { [$0] } ?? [])
        modelContext.insert(SDPlaylist(from: item))
        try? modelContext.save()
        return item
    }

    public func addVideoToPlaylist(playlistId: String, videoId: String) {
        let pred = #Predicate<SDPlaylist> { $0.id == playlistId }
        guard let pl = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first else { return }
        if !pl.videoIds.contains(videoId) {
            pl.videoIds.append(videoId)
            pl.updatedAt = .now
            try? modelContext.save()
        }
    }

    public func deletePlaylist(id: String) {
        let pred = #Predicate<SDPlaylist> { $0.id == id }
        if let pl = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first {
            modelContext.delete(pl)
            try? modelContext.save()
        }
    }

    public func fetchBookmarks(videoId: String) -> [VideoBookmark] {
        let pred = #Predicate<SDVideoBookmark> { $0.videoId == videoId }
        let desc = FetchDescriptor<SDVideoBookmark>(predicate: pred, sortBy: [SortDescriptor(\.positionMs)])
        return (try? modelContext.fetch(desc).map { $0.toDomain() }) ?? []
    }

    public func addBookmark(_ bookmark: VideoBookmark) {
        modelContext.insert(SDVideoBookmark(from: bookmark))
        try? modelContext.save()
    }

    public func deleteBookmark(id: String) {
        let pred = #Predicate<SDVideoBookmark> { $0.id == id }
        if let bm = try? modelContext.fetch(FetchDescriptor(predicate: pred)).first {
            modelContext.delete(bm)
            try? modelContext.save()
        }
    }
}

public struct VideoMetadataProbe: Sendable {
    public let thumbnailPath: String?
    public let durationMs: Int64?
    public let width: Int?
    public let height: Int?
    public let codec: String?
    public let isHDR: Bool?
}

public actor ThumbnailService {
    private let cacheDir: URL
    private var inFlight: Set<String> = []

    public init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("VidplayerThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.cacheDir = dir
    }

    public func clearCache() {
        try? FileManager.default.removeItem(at: cacheDir)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    public func ensureThumbnail(for video: VideoItem) async -> VideoMetadataProbe {
        let outURL = cacheDir.appendingPathComponent("\(video.id.replacingOccurrences(of: "/", with: "_")).jpg")
        let thumbExists = FileManager.default.fileExists(atPath: outURL.path)
        if thumbExists && video.durationMs > 0 && video.videoWidth > 0 {
            return VideoMetadataProbe(
                thumbnailPath: outURL.path,
                durationMs: video.durationMs,
                width: video.videoWidth,
                height: video.videoHeight,
                codec: video.videoCodec,
                isHDR: video.isHDR
            )
        }
        guard !inFlight.contains(video.id) else {
            return VideoMetadataProbe(thumbnailPath: nil, durationMs: nil, width: nil, height: nil, codec: nil, isHDR: nil)
        }
        inFlight.insert(video.id)
        defer { inFlight.remove(video.id) }

        guard let videoURL = video.url else {
            return VideoMetadataProbe(thumbnailPath: nil, durationMs: nil, width: nil, height: nil, codec: nil, isHDR: nil)
        }
        var durationMs: Int64?
        var width: Int?
        var height: Int?
        var codec: String?
        var isHDR: Bool?
        var cgImage: CGImage?

        let asset = AVURLAsset(url: videoURL)
        if let dur = try? await asset.load(.duration), dur.isNumeric && dur.seconds.isFinite && dur.seconds > 0 {
            durationMs = Int64(dur.seconds * 1_000)
            if !thumbExists {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 640, height: 360)
                let seekTime = CMTime(seconds: min(max(dur.seconds * 0.14, 0.5), max(dur.seconds - 0.5, 0.2)), preferredTimescale: 600)
                cgImage = try? await generator.image(at: seekTime).image
            }
        }

        if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first {
            if let natural = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform)
            {
                let transformed = natural.applying(transform)
                width = Int(abs(transformed.width).rounded())
                height = Int(abs(transformed.height).rounded())
            }
            let characteristics = (try? await track.load(.mediaCharacteristics)) ?? []
            isHDR = characteristics.contains(.containsHDRVideo)
            if let descs = try? await track.load(.formatDescriptions), let first = descs.first {
                let sub = CMFormatDescriptionGetMediaSubType(first)
                codec = Self.codecName(from: sub)
            }
        }

        if !thumbExists && cgImage == nil {
            let req = QLThumbnailGenerator.Request(
                fileAt: videoURL,
                size: CGSize(width: 640, height: 360),
                scale: 2.0,
                representationTypes: .thumbnail
            )
            cgImage = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req).cgImage
        }

        var finalThumbPath: String? = thumbExists ? outURL.path : nil
        if let finalImage = cgImage,
           let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        {
            let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.82]
            CGImageDestinationAddImage(dest, finalImage, props as CFDictionary)
            if CGImageDestinationFinalize(dest) {
                finalThumbPath = outURL.path
            }
        }
        return VideoMetadataProbe(
            thumbnailPath: finalThumbPath,
            durationMs: durationMs,
            width: width,
            height: height,
            codec: codec,
            isHDR: isHDR
        )
    }

    private static func codecName(from fourCC: FourCharCode) -> String? {
        switch fourCC {
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha: "HEVC"
        case kCMVideoCodecType_H264: "H.264"
        case kCMVideoCodecType_AV1: "AV1"
        case kCMVideoCodecType_VP9: "VP9"
        case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes422HQ: "ProRes"
        default: nil
        }
    }
}

public final class LibraryRepository: @unchecked Sendable {
    public let db: LibraryDatabaseActor
    public let thumbnails: ThumbnailService

    public init(container: ModelContainer) {
        self.db = LibraryDatabaseActor(modelContainer: container)
        self.thumbnails = ThumbnailService()
    }

    public static func makeDefaultContainer() throws -> ModelContainer {
        let schema = Schema([
            SDMediaSource.self,
            SDVideoItem.self,
            SDPlaybackProgress.self,
            SDPlaylist.self,
            SDVideoBookmark.self,
        ])
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Vidplayer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let storeURL = dir.appendingPathComponent("vidplayer_library.store")
        let config = ModelConfiguration(schema: schema, url: storeURL)
        return try ModelContainer(for: schema, configurations: [config])
    }

    public func addFolder(url: URL, bookmarkData: Data?, type: MediaSourceType) async -> (MediaSource, Int) {
        let existing = await db.fetchSources().first { $0.urlString == url.absoluteString }
        let source = existing ?? MediaSource(
            name: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent,
            urlString: url.absoluteString,
            bookmarkData: bookmarkData,
            type: type
        )
        await db.upsertSource(source)
        let added = await syncSource(source)
        let refreshed = await db.fetchSources().first { $0.id == source.id } ?? source
        return (refreshed, added)
    }

    public func syncSource(_ source: MediaSource) async -> Int {
        if source.type == .vidsServer {
            return 0
        }
        let rootURL: URL? = if let bm = source.bookmarkData {
            await MainActor.run { FolderPickerBridge.resolveBookmark(bm) } ?? source.url
        } else {
            source.url
        }
        guard let rootURL, FileManager.default.fileExists(atPath: rootURL.path) else {
            var unavailable = source
            unavailable.isAvailable = false
            await db.upsertSource(unavailable)
            return 0
        }

        let scanned = await Task.detached(priority: .userInitiated) {
            Self.scanDirectory(rootURL: rootURL, sourceId: source.id, includeSubfolders: source.includeSubfolders)
        }.value

        return await db.replaceVideos(forSourceId: source.id, scanned: scanned)
    }

    public func syncAllSources() async -> Int {
        let sources = await db.fetchSources()
        var totalAdded = 0
        for src in sources {
            totalAdded += await syncSource(src)
        }
        return totalAdded
    }

    public func ensureThumbnail(for video: VideoItem) async -> VideoMetadataProbe {
        let result = await thumbnails.ensureThumbnail(for: video)
        if result.thumbnailPath != nil || result.durationMs != nil || result.width != nil {
            await db.updateVideoMetadata(
                videoId: video.id,
                thumbnailPath: result.thumbnailPath,
                durationMs: result.durationMs,
                width: result.width,
                height: result.height,
                codec: result.codec,
                isHDR: result.isHDR
            )
        }
        return result
    }

    private static func scanDirectory(rootURL: URL, sourceId: String, includeSubfolders: Bool) -> [VideoItem] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey,
        ]
        let options: FileManager.DirectoryEnumerationOptions = includeSubfolders
            ? [.skipsHiddenFiles, .skipsPackageDescendants]
            : [.skipsHiddenFiles, .skipsSubdirectoryDescendants]

        guard let enumerator = fm.enumerator(at: rootURL, includingPropertiesForKeys: keys, options: options) else {
            return []
        }

        let rootPath = rootURL.standardizedFileURL.path
        var results: [VideoItem] = []

        for case let fileURL as URL in enumerator {
            let ext = fileURL.pathExtension.lowercased()
            guard VideoItem.supportedVideoExtensions.contains(ext) else { continue }
            guard let vals = try? fileURL.resourceValues(forKeys: Set(keys)), vals.isRegularFile == true else { continue }

            let fullPath = fileURL.standardizedFileURL.path
            let relPath = fullPath.hasPrefix(rootPath)
                ? String(fullPath.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                : fileURL.lastPathComponent

            let stableId = "\(sourceId)_\(Self.stableHash(relPath))"
            results.append(
                VideoItem(
                    id: stableId,
                    sourceId: sourceId,
                    fileName: fileURL.lastPathComponent,
                    title: VideoFormatting.title(from: fileURL.lastPathComponent),
                    urlString: fileURL.absoluteString,
                    thumbnailPath: nil,
                    sizeBytes: Int64(vals.fileSize ?? 0),
                    durationMs: 0,
                    createdAt: vals.creationDate ?? vals.contentModificationDate ?? .now,
                    modifiedAt: vals.contentModificationDate ?? .now,
                    fileExtension: ext,
                    relativePath: relPath
                )
            )
        }
        return results
    }

    private static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }
}
