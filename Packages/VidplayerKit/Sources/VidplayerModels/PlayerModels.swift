import Foundation

public enum PlaybackBackendKind: String, Codable, Sendable {
    case avFoundation = "AVFoundation"
    case libmpv = "libmpv"
}

public enum PlayerDisplayMode: String, Codable, Sendable {
    case theater
    case fullscreen

    public var label: String {
        switch self {
        case .theater: "Theater"
        case .fullscreen: "Fullscreen"
        }
    }

    public var toggled: PlayerDisplayMode {
        self == .theater ? .fullscreen : .theater
    }
}

public enum ResizeMode: String, Codable, Sendable, CaseIterable {
    case fit
    case fill
    case stretch

    public var label: String {
        switch self {
        case .fit: "Fit"
        case .fill: "Fill"
        case .stretch: "Stretch"
        }
    }

    public var next: ResizeMode {
        let all = Self.allCases
        let idx = all.firstIndex(of: self) ?? 0
        return all[(idx + 1) % all.count]
    }
}

public struct AudioTrackOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let trackNumber: Int
    public let language: String?
    public let label: String
    public let details: String
    public let isSelected: Bool

    public init(
        id: String,
        trackNumber: Int,
        language: String?,
        label: String,
        details: String,
        isSelected: Bool
    ) {
        self.id = id
        self.trackNumber = trackNumber
        self.language = language
        self.label = label
        self.details = details
        self.isSelected = isSelected
    }
}

public struct SubtitleTrackOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let trackNumber: Int
    public let language: String?
    public let label: String
    public let details: String
    public let isExternal: Bool
    public let externalURLString: String?
    public let isSelected: Bool

    public init(
        id: String,
        trackNumber: Int,
        language: String?,
        label: String,
        details: String,
        isExternal: Bool = false,
        externalURLString: String? = nil,
        isSelected: Bool
    ) {
        self.id = id
        self.trackNumber = trackNumber
        self.language = language
        self.label = label
        self.details = details
        self.isExternal = isExternal
        self.externalURLString = externalURLString
        self.isSelected = isSelected
    }
}

public struct VideoTrackSelection: Hashable, Codable, Sendable {
    public var audioTrackId: String?
    public var audioLanguage: String?
    public var audioLabel: String?
    public var audioOrdinal: Int?
    public var subtitleExplicit: Bool
    public var subtitleDisabled: Bool
    public var subtitleTrackId: String?
    public var subtitleLanguage: String?
    public var subtitleLabel: String?
    public var subtitleOrdinal: Int?
    public var externalSubtitleURLString: String?
    public var updatedAt: Date

    public init(
        audioTrackId: String? = nil,
        audioLanguage: String? = nil,
        audioLabel: String? = nil,
        audioOrdinal: Int? = nil,
        subtitleExplicit: Bool = false,
        subtitleDisabled: Bool = false,
        subtitleTrackId: String? = nil,
        subtitleLanguage: String? = nil,
        subtitleLabel: String? = nil,
        subtitleOrdinal: Int? = nil,
        externalSubtitleURLString: String? = nil,
        updatedAt: Date = .now
    ) {
        self.audioTrackId = audioTrackId
        self.audioLanguage = audioLanguage
        self.audioLabel = audioLabel
        self.audioOrdinal = audioOrdinal
        self.subtitleExplicit = subtitleExplicit
        self.subtitleDisabled = subtitleDisabled
        self.subtitleTrackId = subtitleTrackId
        self.subtitleLanguage = subtitleLanguage
        self.subtitleLabel = subtitleLabel
        self.subtitleOrdinal = subtitleOrdinal
        self.externalSubtitleURLString = externalSubtitleURLString
        self.updatedAt = updatedAt
    }
}

public struct SubtitleCue: Identifiable, Hashable, Sendable {
    public let id: Int
    public let startMs: Int64
    public let endMs: Int64
    public let text: String

    public init(id: Int, startMs: Int64, endMs: Int64, text: String) {
        self.id = id
        self.startMs = startMs
        self.endMs = endMs
        self.text = text
    }
}

public struct SubtitleStyleConfig: Hashable, Codable, Sendable {
    public var fontScale: Double
    public var backgroundOpacity: Double
    public var bottomMarginPt: Double
    public var delayMs: Int64

    public init(
        fontScale: Double = 1.0,
        backgroundOpacity: Double = 0.72,
        bottomMarginPt: Double = 44,
        delayMs: Int64 = 0
    ) {
        self.fontScale = fontScale
        self.backgroundOpacity = backgroundOpacity
        self.bottomMarginPt = bottomMarginPt
        self.delayMs = delayMs
    }
}

public struct ChapterMarker: Identifiable, Hashable, Codable, Sendable {
    public var id: String { "\(startMs)_\(title)" }
    public let startMs: Int64
    public let title: String
    public let isAIGenerated: Bool

    public init(startMs: Int64, title: String, isAIGenerated: Bool = false) {
        self.startMs = startMs
        self.title = title
        self.isAIGenerated = isAIGenerated
    }
}

public struct VideoBookmark: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let videoId: String
    public let positionMs: Int64
    public let label: String
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        videoId: String,
        positionMs: Int64,
        label: String,
        createdAt: Date = .now
    ) {
        self.id = id
        self.videoId = videoId
        self.positionMs = positionMs
        self.label = label
        self.createdAt = createdAt
    }
}

public struct AbLoopState: Hashable, Sendable {
    public var startMs: Int64?
    public var endMs: Int64?

    public init(startMs: Int64? = nil, endMs: Int64? = nil) {
        self.startMs = startMs
        self.endMs = endMs
    }

    public var isActive: Bool {
        guard let a = startMs, let b = endMs else { return false }
        return b > a
    }
}

public enum EqualizerPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case off = "Off"
    case cinema = "Cinema"
    case vocal = "Vocal Clarity"
    case bassBoost = "Bass Boost"
    case night = "Night Mode"

    public var id: String { rawValue }

    public var bandGainsDB: [Float] {
        switch self {
        case .off: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .cinema: [3, 2, 1, 0, 1, 2, 2, 1, 2, 3]
        case .vocal: [-2, -1, 0, 2, 4, 4, 3, 1, 0, -1]
        case .bassBoost: [6, 5, 4, 2, 0, 0, 0, 0, 1, 1]
        case .night: [-4, -3, -1, 2, 3, 3, 2, 0, -2, -3]
        }
    }
}

public struct PictureFilterConfig: Hashable, Codable, Sendable {
    public var ambientGlowEnabled: Bool
    public var brightness: Double
    public var contrast: Double
    public var saturation: Double

    public init(
        ambientGlowEnabled: Bool = true,
        brightness: Double = 0,
        contrast: Double = 1,
        saturation: Double = 1
    ) {
        self.ambientGlowEnabled = ambientGlowEnabled
        self.brightness = brightness
        self.contrast = contrast
        self.saturation = saturation
    }

    public var isDefault: Bool {
        brightness == 0 && contrast == 1 && saturation == 1
    }
}

public struct VideoTransformState: Hashable, Sendable {
    public var rotationDegrees: Int
    public var flipHorizontal: Bool
    public var flipVertical: Bool

    public init(rotationDegrees: Int = 0, flipHorizontal: Bool = false, flipVertical: Bool = false) {
        self.rotationDegrees = rotationDegrees
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
    }

    public var isDefault: Bool {
        rotationDegrees == 0 && !flipHorizontal && !flipVertical
    }

    public var rotatedClockwise: VideoTransformState {
        VideoTransformState(
            rotationDegrees: (rotationDegrees + 90) % 360,
            flipHorizontal: flipHorizontal,
            flipVertical: flipVertical
        )
    }
}

public enum SleepTimerMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case off = "Off"
    case min15 = "15 min"
    case min30 = "30 min"
    case min60 = "60 min"
    case endOfVideo = "End of video"

    public var id: String { rawValue }

    public var durationSeconds: TimeInterval? {
        switch self {
        case .off, .endOfVideo: nil
        case .min15: 15 * 60
        case .min30: 30 * 60
        case .min60: 60 * 60
        }
    }
}

public struct AppPreferences: Hashable, Codable, Sendable {
    public var activeSourceId: String?
    public var libraryViewMode: LibraryViewMode
    public var libraryLayoutMode: LibraryLayoutMode
    public var sortField: SortField
    public var sortDirection: SortDirection
    public var displayMode: PlayerDisplayMode
    public var resizeMode: ResizeMode
    public var playbackSpeed: Double
    public var volume: Float
    public var muted: Bool
    public var audioBoostPercent: Int
    public var eqPreset: EqualizerPreset
    public var seekStepSeconds: Int
    public var autoPlayNext: Bool
    public var filmstripScrubEnabled: Bool
    public var pictureConfig: PictureFilterConfig
    public var subtitleStyle: SubtitleStyleConfig
    public var clipstralVariantID: String
    public var preferNeuralEngineVision: Bool
    public var indexStage2PluggedInOnly: Bool
    public var indexDensity: VisualIndexDensity
    public var aiDubEnabled: Bool
    public var aiDubVoiceIdentifier: String

    public init(
        activeSourceId: String? = nil,
        libraryViewMode: LibraryViewMode = .all,
        libraryLayoutMode: LibraryLayoutMode = .grid,
        sortField: SortField = .createdAt,
        sortDirection: SortDirection = .descending,
        displayMode: PlayerDisplayMode = .theater,
        resizeMode: ResizeMode = .fit,
        playbackSpeed: Double = 1.0,
        volume: Float = 1.0,
        muted: Bool = false,
        audioBoostPercent: Int = 100,
        eqPreset: EqualizerPreset = .off,
        seekStepSeconds: Int = 5,
        autoPlayNext: Bool = true,
        filmstripScrubEnabled: Bool = true,
        pictureConfig: PictureFilterConfig = PictureFilterConfig(),
        subtitleStyle: SubtitleStyleConfig = SubtitleStyleConfig(),
        clipstralVariantID: String = "gpu-int8-block32",
        preferNeuralEngineVision: Bool = false,
        indexStage2PluggedInOnly: Bool = true,
        indexDensity: VisualIndexDensity = .balanced,
        aiDubEnabled: Bool = false,
        aiDubVoiceIdentifier: String = ""
    ) {
        self.activeSourceId = activeSourceId
        self.libraryViewMode = libraryViewMode
        self.libraryLayoutMode = libraryLayoutMode
        self.sortField = sortField
        self.sortDirection = sortDirection
        self.displayMode = displayMode
        self.resizeMode = resizeMode
        self.playbackSpeed = playbackSpeed
        self.volume = volume
        self.muted = muted
        self.audioBoostPercent = audioBoostPercent
        self.eqPreset = eqPreset
        self.seekStepSeconds = seekStepSeconds
        self.autoPlayNext = autoPlayNext
        self.filmstripScrubEnabled = filmstripScrubEnabled
        self.pictureConfig = pictureConfig
        self.subtitleStyle = subtitleStyle
        self.clipstralVariantID = clipstralVariantID
        self.preferNeuralEngineVision = preferNeuralEngineVision
        self.indexStage2PluggedInOnly = indexStage2PluggedInOnly
        self.indexDensity = indexDensity
        self.aiDubEnabled = aiDubEnabled
        self.aiDubVoiceIdentifier = aiDubVoiceIdentifier
    }
}

public struct AudioOutputDevice: Identifiable, Hashable, Sendable {
    public var id: String { uid }
    public let deviceID: UInt32
    public let uid: String
    public let name: String
    public let isDefault: Bool

    public init(deviceID: UInt32, uid: String, name: String, isDefault: Bool) {
        self.deviceID = deviceID
        self.uid = uid
        self.name = name
        self.isDefault = isDefault
    }
}

public enum GlslShaderPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case none = "Off"
    case crispSharpen = "Crisp CAS Sharpen"
    case anime4kLite = "Anime4K Line Enhance"
    case cinemaWarm = "Cinema Filmic Contrast"
    case custom = "Custom .glsl"

    public var id: String { rawValue }
}

public enum AspectCropMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case none = "Original"
    case auto = "Auto-Crop Bars"
    case widescreen21x9 = "21:9 CinemaScope"
    case widescreen16x9 = "16:9 Fill"
    case classic4x3 = "4:3"

    public var id: String { rawValue }
}

public struct MediaStatsSnapshot: Hashable, Sendable {
    public var backend: PlaybackBackendKind
    public var videoCodec: String
    public var resolution: String
    public var fps: Double
    public var bitrateKbps: Int
    public var colorSpace: String
    public var hwDecoder: String
    public var droppedFrames: Int
    public var audioCodec: String
    public var audioChannels: Int

    public init(
        backend: PlaybackBackendKind = .avFoundation,
        videoCodec: String = "Unknown",
        resolution: String = "—",
        fps: Double = 0,
        bitrateKbps: Int = 0,
        colorSpace: String = "SDR",
        hwDecoder: String = "VideoToolbox",
        droppedFrames: Int = 0,
        audioCodec: String = "Unknown",
        audioChannels: Int = 2
    ) {
        self.backend = backend
        self.videoCodec = videoCodec
        self.resolution = resolution
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.colorSpace = colorSpace
        self.hwDecoder = hwDecoder
        self.droppedFrames = droppedFrames
        self.audioCodec = audioCodec
        self.audioChannels = audioChannels
    }
}

public struct OnlineSubtitleResult: Identifiable, Hashable, Sendable {
    public let id: String
    public let fileName: String
    public let language: String
    public let downloadURLString: String
    public let rating: Double

    public init(id: String, fileName: String, language: String, downloadURLString: String, rating: Double = 0) {
        self.id = id
        self.fileName = fileName
        self.language = language
        self.downloadURLString = downloadURLString
        self.rating = rating
    }
}
