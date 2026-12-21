import Foundation
import SwiftData
import VidplayerModels

@Model
public final class SDMediaSource {
    @Attribute(.unique) public var id: String
    public var name: String
    public var urlString: String
    public var bookmarkData: Data?
    public var typeRaw: String
    public var includeSubfolders: Bool
    public var isAvailable: Bool
    public var isLocked: Bool
    public var videoCount: Int
    public var lastSyncedAt: Date

    public init(from model: MediaSource) {
        self.id = model.id
        self.name = model.name
        self.urlString = model.urlString
        self.bookmarkData = model.bookmarkData
        self.typeRaw = model.type.rawValue
        self.includeSubfolders = model.includeSubfolders
        self.isAvailable = model.isAvailable
        self.isLocked = model.isLocked
        self.videoCount = model.videoCount
        self.lastSyncedAt = model.lastSyncedAt
    }

    public func toDomain() -> MediaSource {
        MediaSource(
            id: id,
            name: name,
            urlString: urlString,
            bookmarkData: bookmarkData,
            type: MediaSourceType(rawValue: typeRaw) ?? .localFolder,
            includeSubfolders: includeSubfolders,
            isAvailable: isAvailable,
            isLocked: isLocked,
            videoCount: videoCount,
            lastSyncedAt: lastSyncedAt
        )
    }
}

@Model
public final class SDVideoItem {
    @Attribute(.unique) public var id: String
    public var sourceId: String
    public var fileName: String
    public var title: String
    public var urlString: String
    public var thumbnailPath: String?
    public var sizeBytes: Int64
    public var durationMs: Int64
    public var createdAt: Date
    public var modifiedAt: Date
    public var lastViewedAt: Date?
    public var fileExtension: String
    public var relativePath: String
    public var isFavorite: Bool
    public var videoWidth: Int = 0
    public var videoHeight: Int = 0
    public var videoCodec: String?
    public var isHDR: Bool = false

    public init(from model: VideoItem) {
        self.id = model.id
        self.sourceId = model.sourceId
        self.fileName = model.fileName
        self.title = model.title
        self.urlString = model.urlString
        self.thumbnailPath = model.thumbnailPath
        self.sizeBytes = model.sizeBytes
        self.durationMs = model.durationMs
        self.createdAt = model.createdAt
        self.modifiedAt = model.modifiedAt
        self.lastViewedAt = model.lastViewedAt
        self.fileExtension = model.fileExtension
        self.relativePath = model.relativePath
        self.isFavorite = model.isFavorite
        self.videoWidth = model.videoWidth
        self.videoHeight = model.videoHeight
        self.videoCodec = model.videoCodec
        self.isHDR = model.isHDR
    }

    public func toDomain() -> VideoItem {
        VideoItem(
            id: id,
            sourceId: sourceId,
            fileName: fileName,
            title: title,
            urlString: urlString,
            thumbnailPath: thumbnailPath,
            sizeBytes: sizeBytes,
            durationMs: durationMs,
            createdAt: createdAt,
            modifiedAt: modifiedAt,
            lastViewedAt: lastViewedAt,
            fileExtension: fileExtension,
            relativePath: relativePath,
            isFavorite: isFavorite,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            videoCodec: videoCodec,
            isHDR: isHDR
        )
    }
}

@Model
public final class SDPlaybackProgress {
    @Attribute(.unique) public var videoId: String
    public var positionMs: Int64
    public var durationMs: Int64
    public var updatedAt: Date

    public init(videoId: String, positionMs: Int64, durationMs: Int64, updatedAt: Date = .now) {
        self.videoId = videoId
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.updatedAt = updatedAt
    }

    public func toDomain() -> PlaybackProgress {
        PlaybackProgress(videoId: videoId, positionMs: positionMs, durationMs: durationMs, updatedAt: updatedAt)
    }
}

@Model
public final class SDPlaylist {
    @Attribute(.unique) public var id: String
    public var name: String
    public var videoIds: [String]
    public var updatedAt: Date

    public init(from model: PlaylistItem) {
        self.id = model.id
        self.name = model.name
        self.videoIds = model.videoIds
        self.updatedAt = model.updatedAt
    }

    public func toDomain() -> PlaylistItem {
        PlaylistItem(id: id, name: name, videoIds: videoIds, updatedAt: updatedAt)
    }
}

@Model
public final class SDVideoBookmark {
    @Attribute(.unique) public var id: String
    public var videoId: String
    public var positionMs: Int64
    public var label: String
    public var createdAt: Date

    public init(from model: VideoBookmark) {
        self.id = model.id
        self.videoId = model.videoId
        self.positionMs = model.positionMs
        self.label = model.label
        self.createdAt = model.createdAt
    }

    public func toDomain() -> VideoBookmark {
        VideoBookmark(id: id, videoId: videoId, positionMs: positionMs, label: label, createdAt: createdAt)
    }
}
