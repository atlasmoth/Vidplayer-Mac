import Foundation

public struct VidplayerLinkPeer: Identifiable, Hashable, Codable, Sendable {
    public let id: String          // "link_<deviceId>" (matches MediaSource.id)
    public let deviceId: String
    public var name: String
    public var platform: String    // "macos" or "android"
    public var baseUrl: String     // e.g. "http://10.115.127.240:48921"
    public var token: String
    public var lastConnectedAt: Date

    public init(
        deviceId: String,
        name: String,
        platform: String,
        baseUrl: String,
        token: String,
        lastConnectedAt: Date = .now
    ) {
        self.id = Self.sourceId(forDeviceId: deviceId)
        self.deviceId = deviceId
        self.name = name
        self.platform = platform
        self.baseUrl = baseUrl
        self.token = token
        self.lastConnectedAt = lastConnectedAt
    }

    public static func sourceId(forDeviceId deviceId: String) -> String {
        "link_\(deviceId)"
    }
}

public struct VidplayerLinkDiscoveredDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: Int
    public let platform: String

    public var baseUrl: String {
        "http://\(host):\(port)"
    }

    public init(id: String, name: String, host: String, port: Int, platform: String = "unknown") {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.platform = platform
    }
}

public struct VidplayerLinkHostState: Hashable, Sendable {
    public var isRunning: Bool
    public var deviceId: String
    public var deviceName: String
    public var lanUrl: String?
    public var tailscaleUrl: String?
    public var port: Int
    public var pairingPin: String
    public var includeLockedVault: Bool
    public var activeClientsCount: Int
    public var errorMessage: String?

    public var primaryUrl: String? { lanUrl ?? tailscaleUrl }

    public var qrPayload: String? {
        guard let url = primaryUrl else { return nil }
        var comps = URLComponents()
        comps.scheme = "vidplayerlink"
        comps.host = "pair"
        comps.queryItems = [
            URLQueryItem(name: "url", value: url),
            URLQueryItem(name: "pin", value: pairingPin),
            URLQueryItem(name: "name", value: deviceName),
            URLQueryItem(name: "ts", value: tailscaleUrl),
        ].filter { $0.value != nil }
        return comps.string
    }

    public init(
        isRunning: Bool = false,
        deviceId: String = "",
        deviceName: String = "",
        lanUrl: String? = nil,
        tailscaleUrl: String? = nil,
        port: Int = 48921,
        pairingPin: String = "",
        includeLockedVault: Bool = false,
        activeClientsCount: Int = 0,
        errorMessage: String? = nil
    ) {
        self.isRunning = isRunning
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.lanUrl = lanUrl
        self.tailscaleUrl = tailscaleUrl
        self.port = port
        self.pairingPin = pairingPin
        self.includeLockedVault = includeLockedVault
        self.activeClientsCount = activeClientsCount
        self.errorMessage = errorMessage
    }
}

// MARK: - Wire DTOs (Shared JSON schema between macOS Swift & Android Kotlin)

public struct LinkHealthDTO: Codable, Sendable {
    public let ok: Bool
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let protocolVersion: Int
    public let requiresPairing: Bool

    public init(
        ok: Bool = true,
        deviceId: String,
        deviceName: String,
        platform: String,
        protocolVersion: Int = 1,
        requiresPairing: Bool = true
    ) {
        self.ok = ok
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.platform = platform
        self.protocolVersion = protocolVersion
        self.requiresPairing = requiresPairing
    }
}

public struct LinkPairRequestDTO: Codable, Sendable {
    public let pin: String
    public let clientName: String

    public init(pin: String, clientName: String) {
        self.pin = pin
        self.clientName = clientName
    }
}

public struct LinkPairResponseDTO: Codable, Sendable {
    public let token: String
    public let deviceId: String
    public let deviceName: String
    public let platform: String

    public init(token: String, deviceId: String, deviceName: String, platform: String) {
        self.token = token
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.platform = platform
    }
}

public struct LinkInfoDTO: Codable, Sendable {
    public let deviceId: String
    public let deviceName: String
    public let platform: String
    public let videoCount: Int
    public let aiSearchReady: Bool
    public let indexedVideos: Int

    public init(
        deviceId: String,
        deviceName: String,
        platform: String,
        videoCount: Int,
        aiSearchReady: Bool,
        indexedVideos: Int
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.platform = platform
        self.videoCount = videoCount
        self.aiSearchReady = aiSearchReady
        self.indexedVideos = indexedVideos
    }
}

public struct LinkVideoDTO: Codable, Sendable {
    public let id: String
    public let sourceId: String
    public let fileName: String
    public let title: String
    public let sizeBytes: Int64
    public let durationMs: Int64
    public let createdAtMs: Int64
    public let modifiedAtMs: Int64
    public let fileExtension: String
    public let relativePath: String
    public let isFavorite: Bool
    public let videoWidth: Int
    public let videoHeight: Int
    public let streamPath: String
    public let thumbnailPath: String
    public let subtitlePath: String

    public init(
        id: String,
        sourceId: String,
        fileName: String,
        title: String,
        sizeBytes: Int64,
        durationMs: Int64,
        createdAtMs: Int64,
        modifiedAtMs: Int64,
        fileExtension: String,
        relativePath: String,
        isFavorite: Bool,
        videoWidth: Int = 0,
        videoHeight: Int = 0,
        streamPath: String,
        thumbnailPath: String,
        subtitlePath: String
    ) {
        self.id = id
        self.sourceId = sourceId
        self.fileName = fileName
        self.title = title
        self.sizeBytes = sizeBytes
        self.durationMs = durationMs
        self.createdAtMs = createdAtMs
        self.modifiedAtMs = modifiedAtMs
        self.fileExtension = fileExtension
        self.relativePath = relativePath
        self.isFavorite = isFavorite
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.streamPath = streamPath
        self.thumbnailPath = thumbnailPath
        self.subtitlePath = subtitlePath
    }
}

public struct LinkVideoListDTO: Codable, Sendable {
    public let items: [LinkVideoDTO]

    public init(items: [LinkVideoDTO]) {
        self.items = items
    }
}

public struct LinkSearchTextRequestDTO: Codable, Sendable {
    public let query: String
    public let limit: Int

    public init(query: String, limit: Int = 60) {
        self.query = query
        self.limit = limit
    }
}

public struct LinkSearchHitDTO: Codable, Sendable {
    public let videoId: String
    public let score: Float
    public let matchedTimestampMs: Int64
    public let kind: String // "visual", "spoken", "title"

    public init(videoId: String, score: Float, matchedTimestampMs: Int64, kind: String) {
        self.videoId = videoId
        self.score = score
        self.matchedTimestampMs = matchedTimestampMs
        self.kind = kind
    }
}

public struct LinkSearchResponseDTO: Codable, Sendable {
    public let hits: [LinkSearchHitDTO]

    public init(hits: [LinkSearchHitDTO]) {
        self.hits = hits
    }
}

public struct LinkProgressEntryDTO: Codable, Sendable {
    public let videoId: String
    public let positionMs: Int64
    public let durationMs: Int64
    public let updatedAtMs: Int64

    public init(videoId: String, positionMs: Int64, durationMs: Int64, updatedAtMs: Int64) {
        self.videoId = videoId
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.updatedAtMs = updatedAtMs
    }
}

public struct LinkProgressSyncDTO: Codable, Sendable {
    public let items: [LinkProgressEntryDTO]

    public init(items: [LinkProgressEntryDTO]) {
        self.items = items
    }
}

public struct LinkHandoffRequestDTO: Codable, Sendable {
    public let videoId: String?
    public let title: String
    public let positionMs: Int64
    public let streamUrl: String?

    public init(videoId: String?, title: String, positionMs: Int64, streamUrl: String? = nil) {
        self.videoId = videoId
        self.title = title
        self.positionMs = positionMs
        self.streamUrl = streamUrl
    }
}

public struct LinkRemotePlaybackStateDTO: Codable, Hashable, Sendable {
    public let isActive: Bool
    public let videoId: String?
    public let title: String?
    public let isPlaying: Bool
    public let positionMs: Int64
    public let durationMs: Int64
    public let volume: Double
    public let muted: Bool
    public let playbackSpeed: Double

    public init(
        isActive: Bool = false,
        videoId: String? = nil,
        title: String? = nil,
        isPlaying: Bool = false,
        positionMs: Int64 = 0,
        durationMs: Int64 = 0,
        volume: Double = 1.0,
        muted: Bool = false,
        playbackSpeed: Double = 1.0
    ) {
        self.isActive = isActive
        self.videoId = videoId
        self.title = title
        self.isPlaying = isPlaying
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.volume = volume
        self.muted = muted
        self.playbackSpeed = playbackSpeed
    }
}

public struct LinkRemoteCommandDTO: Codable, Sendable {
    public let action: String
    public let value: Double?

    public init(action: String, value: Double? = nil) {
        self.action = action
        self.value = value
    }
}

public enum VidplayerLinkPairingParser {
    public struct ParsedLink: Equatable, Sendable {
        public let url: String
        public let pin: String
        public let name: String?
        public let tailscaleUrl: String?
    }

    public static func parse(_ raw: String) -> ParsedLink? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "vidplayerlink",
              let items = comps.queryItems,
              let url = items.first(where: { $0.name == "url" })?.value,
              let pin = items.first(where: { $0.name == "pin" })?.value,
              !url.isEmpty, !pin.isEmpty
        else { return nil }
        let name = items.first(where: { $0.name == "name" })?.value
        let ts = items.first(where: { $0.name == "ts" })?.value
        return ParsedLink(url: url, pin: pin, name: name, tailscaleUrl: ts)
    }
}
