import Foundation

public enum VisualIndexDensity: String, Codable, Sendable, CaseIterable, Identifiable {
    case fast
    case balanced
    case deep

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .fast: "Fast"
        case .balanced: "Balanced"
        case .deep: "Deep"
        }
    }

    public var frameSummary: String {
        switch self {
        case .fast: "Up to 8 sharp scenes / video"
        case .balanced: "Up to 16 sharp scenes / video"
        case .deep: "Up to 32 sharp scenes + motion windows"
        }
    }

    public var maxFramesPerVideo: Int {
        switch self {
        case .fast: 8
        case .balanced: 16
        case .deep: 32
        }
    }

    public var candidateFramesPerVideo: Int {
        switch self {
        case .fast: 24
        case .balanced: 48
        case .deep: 80
        }
    }
}

public enum ClipstralModelStatus: String, Sendable {
    case notDownloaded
    case downloading
    case ready
    case failed
}

public struct ClipstralModelState: Hashable, Sendable {
    public var status: ClipstralModelStatus
    public var variantID: String
    public var aneVisionInstalled: Bool
    public var downloadedBytes: Int64
    public var totalBytes: Int64
    public var activeAssetName: String?
    public var errorMessage: String?

    public init(
        status: ClipstralModelStatus = .notDownloaded,
        variantID: String = "gpu-int8-block32",
        aneVisionInstalled: Bool = false,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 1_620_000_000,
        activeAssetName: String? = nil,
        errorMessage: String? = nil
    ) {
        self.status = status
        self.variantID = variantID
        self.aneVisionInstalled = aneVisionInstalled
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.activeAssetName = activeAssetName
        self.errorMessage = errorMessage
    }

    public var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(downloadedBytes) / Double(totalBytes), 0), 1)
    }
}

public struct VisualIndexProgress: Hashable, Sendable {
    public var isRunning: Bool
    public var stageLabel: String
    public var indexedVideos: Int
    public var totalVideos: Int
    public var totalEmbeddings: Int
    public var currentVideoTitle: String?
    public var pausedForPlayback: Bool
    public var thermalThrottled: Bool
    public var lastError: String?

    public init(
        isRunning: Bool = false,
        stageLabel: String = "",
        indexedVideos: Int = 0,
        totalVideos: Int = 0,
        totalEmbeddings: Int = 0,
        currentVideoTitle: String? = nil,
        pausedForPlayback: Bool = false,
        thermalThrottled: Bool = false,
        lastError: String? = nil
    ) {
        self.isRunning = isRunning
        self.stageLabel = stageLabel
        self.indexedVideos = indexedVideos
        self.totalVideos = totalVideos
        self.totalEmbeddings = totalEmbeddings
        self.currentVideoTitle = currentVideoTitle
        self.pausedForPlayback = pausedForPlayback
        self.thermalThrottled = thermalThrottled
        self.lastError = lastError
    }

    public var progressFraction: Double {
        guard totalVideos > 0 else { return 0 }
        return min(max(Double(indexedVideos) / Double(totalVideos), 0), 1)
    }
}

public enum VectorKind: UInt8, Codable, Sendable {
    case titleMetadata = 1
    case thumbnail = 2
    case deepSceneFrame = 3
    case temporalClip = 4
    case spokenQuote = 5
}

public struct VisualSearchHit: Identifiable, Hashable, Sendable {
    public var id: String { "\(videoId)_\(matchedTimestampMs)" }
    public let videoId: String
    public let score: Float
    public let matchedTimestampMs: Int64
    public let kind: VectorKind

    public init(videoId: String, score: Float, matchedTimestampMs: Int64, kind: VectorKind) {
        self.videoId = videoId
        self.score = score
        self.matchedTimestampMs = matchedTimestampMs
        self.kind = kind
    }

    public var hasTimestamp: Bool {
        (kind == .deepSceneFrame || kind == .spokenQuote) && matchedTimestampMs >= 0
    }
}

public struct SmartCollection: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var name: String
    public var queryText: String
    public var createdAt: Date

    public init(id: String = UUID().uuidString, name: String, queryText: String, createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.queryText = queryText
        self.createdAt = createdAt
    }
}

public enum SearchHistoryKind: String, Codable, Sendable {
    case text
    case image
    case video
}

public struct SearchHistoryEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let kind: SearchHistoryKind
    public let label: String
    public let queryText: String?
    public let imagePath: String?
    public let videoId: String?
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        kind: SearchHistoryKind,
        label: String,
        queryText: String? = nil,
        imagePath: String? = nil,
        videoId: String? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.queryText = queryText
        self.imagePath = imagePath
        self.videoId = videoId
        self.createdAt = createdAt
    }
}

public enum PhononModelStatus: String, Sendable {
    case notDownloaded
    case downloading
    case compiling
    case ready
    case failed
}

public struct PhononModelState: Hashable, Sendable {
    public var status: PhononModelStatus
    public var downloadedBytes: Int64
    public var totalBytes: Int64
    public var voices: [String]
    public var errorMessage: String?

    public init(
        status: PhononModelStatus = .notDownloaded,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 95_743_095,
        voices: [String] = [],
        errorMessage: String? = nil
    ) {
        self.status = status
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.voices = voices
        self.errorMessage = errorMessage
    }

    public var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(downloadedBytes) / Double(totalBytes), 0), 1)
    }
}

public struct SubtitleGenerationProgress: Hashable, Sendable {
    public var isGenerating: Bool
    public var fraction: Double
    public var statusLabel: String?
    public var generatedURLString: String?
    public var errorMessage: String?

    public init(
        isGenerating: Bool = false,
        fraction: Double = 0,
        statusLabel: String? = nil,
        generatedURLString: String? = nil,
        errorMessage: String? = nil
    ) {
        self.isGenerating = isGenerating
        self.fraction = fraction
        self.statusLabel = statusLabel
        self.generatedURLString = generatedURLString
        self.errorMessage = errorMessage
    }
}

public enum DuplicateMatchKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case exactHash = "Exact Copy"
    case reencode = "Re-encode"
    case trimmedClip = "Shorter Clip"

    public var id: String { rawValue }
}

public struct DuplicateScanProgress: Hashable, Sendable {
    public var isScanning: Bool
    public var stageLabel: String
    public var processed: Int
    public var total: Int

    public init(isScanning: Bool = false, stageLabel: String = "", processed: Int = 0, total: Int = 0) {
        self.isScanning = isScanning
        self.stageLabel = stageLabel
        self.processed = processed
        self.total = total
    }

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(max(Double(processed) / Double(total), 0), 1)
    }
}

public struct DuplicateGroup: Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: DuplicateMatchKind
    public let videos: [VideoItem]
    public let recommendedKeeperId: String
    public let similarity: Float

    public init(
        id: String = UUID().uuidString,
        kind: DuplicateMatchKind,
        videos: [VideoItem],
        recommendedKeeperId: String? = nil,
        similarity: Float
    ) {
        self.id = id
        self.kind = kind
        self.videos = videos
        self.recommendedKeeperId = recommendedKeeperId ?? videos.first?.id ?? ""
        self.similarity = similarity
    }

    public var isExactByteMatch: Bool { kind == .exactHash }

    public var reclaimableBytes: Int64 {
        videos.filter { $0.id != recommendedKeeperId }.reduce(0) { $0 + max(0, $1.sizeBytes) }
    }
}

public struct DiscoveredLanPeer: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: Int

    public init(id: String, name: String, host: String, port: Int) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
    }
}
