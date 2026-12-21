import Foundation

public enum MediaSourceType: String, Codable, Sendable, CaseIterable {
    case localFolder
    case externalVolume
    case smbMount
    case vidsServer
}

public struct MediaSource: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public var urlString: String
    public var bookmarkData: Data?
    public var type: MediaSourceType
    public var includeSubfolders: Bool
    public var isAvailable: Bool
    public var isLocked: Bool
    public var videoCount: Int
    public var lastSyncedAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        urlString: String,
        bookmarkData: Data? = nil,
        type: MediaSourceType = .localFolder,
        includeSubfolders: Bool = true,
        isAvailable: Bool = true,
        isLocked: Bool = false,
        videoCount: Int = 0,
        lastSyncedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.urlString = urlString
        self.bookmarkData = bookmarkData
        self.type = type
        self.includeSubfolders = includeSubfolders
        self.isAvailable = isAvailable
        self.isLocked = isLocked
        self.videoCount = videoCount
        self.lastSyncedAt = lastSyncedAt
    }

    public var url: URL? { URL(string: urlString) }
}

public struct VideoItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let sourceId: String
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
    public var videoWidth: Int
    public var videoHeight: Int
    public var videoCodec: String?
    public var isHDR: Bool

    public init(
        id: String,
        sourceId: String,
        fileName: String,
        title: String,
        urlString: String,
        thumbnailPath: String? = nil,
        sizeBytes: Int64 = 0,
        durationMs: Int64 = 0,
        createdAt: Date = .now,
        modifiedAt: Date = .now,
        lastViewedAt: Date? = nil,
        fileExtension: String? = nil,
        relativePath: String = "",
        isFavorite: Bool = false,
        videoWidth: Int = 0,
        videoHeight: Int = 0,
        videoCodec: String? = nil,
        isHDR: Bool = false
    ) {
        self.id = id
        self.sourceId = sourceId
        self.fileName = fileName
        self.title = title
        self.urlString = urlString
        self.thumbnailPath = thumbnailPath
        self.sizeBytes = sizeBytes
        self.durationMs = durationMs
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.lastViewedAt = lastViewedAt
        let inferredExt = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        self.fileExtension = (fileExtension?.isEmpty == false ? fileExtension!.lowercased() : (inferredExt.isEmpty ? "mp4" : inferredExt))
        self.relativePath = relativePath
        self.isFavorite = isFavorite
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.videoCodec = videoCodec
        self.isHDR = isHDR
    }

    public var resolutionBadge: String? {
        let longEdge = max(videoWidth, videoHeight)
        if longEdge >= 3800 { return "4K" }
        if longEdge >= 2500 { return "1440p" }
        if longEdge >= 1880 { return "1080p" }
        if longEdge >= 1200 { return "720p" }
        return nil
    }

    public var url: URL? { URL(string: urlString) }

    public var folderPath: String {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let slash = trimmed.lastIndex(of: "/") else { return "" }
        return String(trimmed[..<slash])
    }

    public var prefersMpvBackend: Bool {
        Self.mpvPreferredExtensions.contains(fileExtension.lowercased())
    }

    public static let supportedVideoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "flv", "ts", "m2ts", "wmv", "ogv", "mpg", "mpeg", "3gp",
    ]

    public static let mpvPreferredExtensions: Set<String> = [
        "mkv", "webm", "avi", "flv", "ts", "m2ts", "wmv", "ogv", "mpg", "mpeg",
    ]
}

public struct PlaybackProgress: Hashable, Codable, Sendable {
    public let videoId: String
    public var positionMs: Int64
    public var durationMs: Int64
    public var updatedAt: Date

    public init(videoId: String, positionMs: Int64, durationMs: Int64, updatedAt: Date = .now) {
        self.videoId = videoId
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.updatedAt = updatedAt
    }

    public var progressFraction: Double {
        guard durationMs > 0 else { return 0 }
        return min(max(Double(positionMs) / Double(durationMs), 0), 1)
    }

    public var shouldResume: Bool {
        positionMs >= 3_000 && (durationMs <= 0 || positionMs < durationMs - 8_000)
    }

    public var isWatched: Bool {
        durationMs > 0 && progressFraction >= 0.90
    }
}

public struct PlaylistItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public var videoIds: [String]
    public var updatedAt: Date

    public init(id: String = UUID().uuidString, name: String, videoIds: [String] = [], updatedAt: Date = .now) {
        self.id = id
        self.name = name
        self.videoIds = videoIds
        self.updatedAt = updatedAt
    }
}

public struct FolderEntry: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let videoCount: Int
    public let previewThumbnailPath: String?

    public init(path: String, name: String, videoCount: Int, previewThumbnailPath: String?) {
        self.path = path
        self.name = name
        self.videoCount = videoCount
        self.previewThumbnailPath = previewThumbnailPath
    }
}

public enum LibraryViewMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case all
    case folders
    case history
    case favorites
    case playlists
    case duplicates

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: "All Videos"
        case .folders: "Folders"
        case .history: "History"
        case .favorites: "Favorites"
        case .playlists: "Playlists"
        case .duplicates: "Duplicates"
        }
    }

    public var systemImage: String {
        switch self {
        case .all: "film.stack"
        case .folders: "folder"
        case .history: "clock.arrow.circlepath"
        case .favorites: "heart"
        case .playlists: "text.badge.star"
        case .duplicates: "square.on.square.dashed"
        }
    }
}

public enum LibraryLayoutMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case grid
    case list
    case detailedList

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .grid: "Grid"
        case .list: "List"
        case .detailedList: "Detailed"
        }
    }

    public var systemImage: String {
        switch self {
        case .grid: "square.grid.2x2"
        case .list: "list.bullet"
        case .detailedList: "rectangle.grid.1x2"
        }
    }
}

public enum SortField: String, Codable, Sendable, CaseIterable, Identifiable {
    case createdAt
    case title
    case size
    case duration
    case lastViewed

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .createdAt: "Date Added"
        case .title: "Title"
        case .size: "File Size"
        case .duration: "Duration"
        case .lastViewed: "Last Viewed"
        }
    }
}

public enum SortDirection: String, Codable, Sendable {
    case ascending
    case descending

    public var toggled: SortDirection {
        self == .ascending ? .descending : .ascending
    }
}

public enum LibraryQuickFilter: String, Codable, Sendable, CaseIterable, Identifiable {
    case all = "All"
    case unwatched = "Unwatched"
    case watched = "Watched"
    case uhd4K = "4K"
    case hdr = "HDR"
    case longVideos = "10m+"

    public var id: String { rawValue }
}

public struct NetworkStreamEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var title: String
    public var urlString: String
    public var createdAt: Date

    public init(id: String = UUID().uuidString, title: String, urlString: String, createdAt: Date = .now) {
        self.id = id
        self.title = title
        self.urlString = urlString
        self.createdAt = createdAt
    }
}

public struct RemoteMediaServer: Identifiable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable, Identifiable {
        case jellyfin = "Jellyfin"
        case emby = "Emby"
        case plex = "Plex"
        case webdav = "WebDAV"
        public var id: String { rawValue }
    }

    public let id: String
    public var kind: Kind
    public var name: String
    public var baseURLString: String
    public var apiToken: String
    public var userId: String?

    public init(
        id: String = UUID().uuidString,
        kind: Kind,
        name: String,
        baseURLString: String,
        apiToken: String,
        userId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.baseURLString = baseURLString
        self.apiToken = apiToken
        self.userId = userId
    }
}
