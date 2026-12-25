import CoreGraphics
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers
import VidplayerModels

@MainActor
@Observable
public final class VidplayerLinkClient {
    public static let bonjourServiceType = "_vidplayer._tcp"

    public private(set) var pairedPeers: [VidplayerLinkPeer] = []
    public private(set) var discoveredDevices: [VidplayerLinkDiscoveredDevice] = []
    public private(set) var isDiscovering = false
    public private(set) var lastError: String?

    private let peersFileURL: URL
    private var browser: NWBrowser?
    private var resolvers: [NetService] = []
    private var resolveDelegate: BonjourResolveDelegate?

    public init(appSupportSubfolder: String = "Vidplayer") {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent(appSupportSubfolder, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.peersFileURL = dir.appendingPathComponent("vidplayer_link_peers.json")
        if let data = try? Data(contentsOf: peersFileURL),
           let decoded = try? JSONDecoder().decode([VidplayerLinkPeer].self, from: data)
        {
            self.pairedPeers = decoded
        }
    }

    public func peer(forSourceId sourceId: String) -> VidplayerLinkPeer? {
        pairedPeers.first { $0.id == sourceId }
    }

    public func remoteVideoId(fromLocalId videoId: String, sourceId: String) -> String {
        let prefix = "\(sourceId)_"
        return videoId.hasPrefix(prefix) ? String(videoId.dropFirst(prefix.count)) : videoId
    }

    // MARK: - Bonjour Discovery

    public func startDiscovery() {
        stopDiscovery()
        isDiscovering = true
        let params = NWParameters()
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: .bonjour(type: Self.bonjourServiceType, domain: "local."), using: params)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            var serviceNames: [String] = []
            for result in results {
                if case let .service(name, _, _, _) = result.endpoint {
                    serviceNames.append(name)
                }
            }
            Task { @MainActor [weak self] in
                self?.resolveBonjourServices(names: serviceNames)
            }
        }
        newBrowser.start(queue: .global(qos: .utility))
        browser = newBrowser
    }

    public func stopDiscovery() {
        browser?.cancel()
        browser = nil
        for r in resolvers { r.stop() }
        resolvers.removeAll()
        isDiscovering = false
    }

    private func resolveBonjourServices(names: [String]) {
        for r in resolvers { r.stop() }
        resolvers.removeAll()
        if names.isEmpty {
            discoveredDevices = []
            return
        }
        let delegate = BonjourResolveDelegate { [weak self] device in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var list = self.discoveredDevices
                list.removeAll { $0.id == device.id || ($0.host == device.host && $0.port == device.port) }
                list.append(device)
                list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                self.discoveredDevices = list
            }
        }
        self.resolveDelegate = delegate
        for name in names {
            let service = NetService(domain: "local.", type: "\(Self.bonjourServiceType).", name: name)
            service.delegate = delegate
            service.resolve(withTimeout: 4.0)
            resolvers.append(service)
        }
    }

    // MARK: - Pairing & Peer Management

    public static func normalizeBaseURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if !trimmed.lowercased().hasPrefix("http://") && !trimmed.lowercased().hasPrefix("https://") {
            trimmed = "http://\(trimmed)"
        }
        if let comps = URLComponents(string: trimmed), comps.port == nil, comps.scheme == "http" {
            // Default Vidplayer Link port when user types bare IP like 100.64.1.2
            trimmed = "\(trimmed):48921"
        }
        return trimmed
    }

    public func pair(baseUrl rawUrl: String, pin: String) async throws -> VidplayerLinkPeer {
        lastError = nil
        let baseUrl = Self.normalizeBaseURL(rawUrl)
        guard let url = URL(string: "\(baseUrl)/api/v1/pair") else {
            throw URLError(.badURL)
        }
        let clientName = Host.current().localizedName ?? "Mac"
        let body = try JSONEncoder().encode(LinkPairRequestDTO(pin: pin.trimmingCharacters(in: .whitespacesAndNewlines), clientName: clientName))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 10

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 401 {
            let err = NSError(domain: "VidplayerLink", code: 401, userInfo: [NSLocalizedDescriptionKey: "Incorrect 6-digit pairing PIN"])
            lastError = err.localizedDescription
            throw err
        }
        guard (200..<300).contains(http.statusCode) else {
            let err = NSError(domain: "VidplayerLink", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Pairing failed (HTTP \(http.statusCode))"])
            lastError = err.localizedDescription
            throw err
        }
        let parsed = try JSONDecoder().decode(LinkPairResponseDTO.self, from: data)
        let peer = VidplayerLinkPeer(
            deviceId: parsed.deviceId,
            name: parsed.deviceName,
            platform: parsed.platform,
            baseUrl: baseUrl,
            token: parsed.token,
            lastConnectedAt: .now
        )
        upsertPeer(peer)
        return peer
    }

    public func upsertPeer(_ peer: VidplayerLinkPeer) {
        pairedPeers.removeAll { $0.id == peer.id || $0.deviceId == peer.deviceId }
        pairedPeers.insert(peer, at: 0)
        persistPeers()
    }

    public func removePeer(sourceId: String) {
        pairedPeers.removeAll { $0.id == sourceId }
        persistPeers()
    }

    private func persistPeers() {
        if let data = try? JSONEncoder().encode(pairedPeers) {
            try? data.write(to: peersFileURL, options: .atomic)
        }
    }

    // MARK: - Authenticated Remote API Calls

    public func fetchHealth(baseUrl rawUrl: String) async throws -> LinkHealthDTO {
        let baseUrl = Self.normalizeBaseURL(rawUrl)
        guard let url = URL(string: "\(baseUrl)/api/v1/health") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(LinkHealthDTO.self, from: data)
    }

    public func fetchInfo(peer: VidplayerLinkPeer) async throws -> LinkInfoDTO {
        let data = try await sendRequest(peer: peer, path: "/api/v1/info", method: "GET")
        return try JSONDecoder().decode(LinkInfoDTO.self, from: data)
    }

    public func fetchVideos(peer: VidplayerLinkPeer) async throws -> [VideoItem] {
        let data = try await sendRequest(peer: peer, path: "/api/v1/videos", method: "GET", timeout: 20)
        let list = try JSONDecoder().decode(LinkVideoListDTO.self, from: data)
        let base = peer.baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encodedToken = peer.token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? peer.token

        return list.items.map { dto in
            let streamURL = Self.resolveURL(base: base, path: dto.streamPath, token: encodedToken)
            let thumbURL = Self.resolveURL(base: base, path: dto.thumbnailPath, token: encodedToken)
            return VideoItem(
                id: "\(peer.id)_\(dto.id)",
                sourceId: peer.id,
                fileName: dto.fileName,
                title: dto.title,
                urlString: streamURL,
                thumbnailPath: thumbURL,
                sizeBytes: dto.sizeBytes,
                durationMs: dto.durationMs,
                createdAt: Date(timeIntervalSince1970: Double(dto.createdAtMs) / 1_000.0),
                modifiedAt: Date(timeIntervalSince1970: Double(dto.modifiedAtMs) / 1_000.0),
                lastViewedAt: nil,
                fileExtension: dto.fileExtension,
                relativePath: dto.relativePath,
                isFavorite: dto.isFavorite,
                videoWidth: dto.videoWidth,
                videoHeight: dto.videoHeight
            )
        }
    }

    public func subtitleURL(for video: VideoItem, peer: VidplayerLinkPeer) -> URL? {
        let remoteId = remoteVideoId(fromLocalId: video.id, sourceId: peer.id)
        let encodedId = remoteId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remoteId
        let encodedToken = peer.token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? peer.token
        let base = peer.baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: "\(base)/api/v1/subtitles/\(encodedId)?token=\(encodedToken)")
    }

    public func searchText(peer: VidplayerLinkPeer, query: String, limit: Int = 60) async -> [VisualSearchHit] {
        guard let body = try? JSONEncoder().encode(LinkSearchTextRequestDTO(query: query, limit: limit)),
              let data = try? await sendRequest(peer: peer, path: "/api/v1/search/text", method: "POST", body: body, contentType: "application/json", timeout: 15),
              let resp = try? JSONDecoder().decode(LinkSearchResponseDTO.self, from: data)
        else { return [] }
        return mapHits(resp.hits, sourceId: peer.id)
    }

    public func searchByImage(peer: VidplayerLinkPeer, cgImage: CGImage) async -> [VisualSearchHit] {
        guard let jpeg = Self.encodeJPEG(cgImage, maxDim: 384),
              let data = try? await sendRequest(peer: peer, path: "/api/v1/search/image", method: "POST", body: jpeg, contentType: "image/jpeg", timeout: 20),
              let resp = try? JSONDecoder().decode(LinkSearchResponseDTO.self, from: data)
        else { return [] }
        return mapHits(resp.hits, sourceId: peer.id)
    }

    public func searchSimilar(peer: VidplayerLinkPeer, localVideoId: String) async -> [VisualSearchHit] {
        let remoteId = remoteVideoId(fromLocalId: localVideoId, sourceId: peer.id)
        let encodedId = remoteId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remoteId
        guard let data = try? await sendRequest(peer: peer, path: "/api/v1/search/similar/\(encodedId)", method: "POST", timeout: 15),
              let resp = try? JSONDecoder().decode(LinkSearchResponseDTO.self, from: data)
        else { return [] }
        return mapHits(resp.hits, sourceId: peer.id)
    }

    public func searchInVideo(peer: VidplayerLinkPeer, localVideoId: String, query: String) async -> [VisualSearchHit] {
        let remoteId = remoteVideoId(fromLocalId: localVideoId, sourceId: peer.id)
        let encodedId = remoteId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remoteId
        guard let body = try? JSONEncoder().encode(LinkSearchTextRequestDTO(query: query, limit: 20)),
              let data = try? await sendRequest(peer: peer, path: "/api/v1/search/in-video/\(encodedId)", method: "POST", body: body, contentType: "application/json", timeout: 15),
              let resp = try? JSONDecoder().decode(LinkSearchResponseDTO.self, from: data)
        else { return [] }
        return mapHits(resp.hits, sourceId: peer.id)
    }

    public func syncProgress(peer: VidplayerLinkPeer, localEntries: [LinkProgressEntryDTO]) async -> [LinkProgressEntryDTO] {
        guard let body = try? JSONEncoder().encode(LinkProgressSyncDTO(items: localEntries)),
              let data = try? await sendRequest(peer: peer, path: "/api/v1/progress/sync", method: "POST", body: body, contentType: "application/json", timeout: 10),
              let resp = try? JSONDecoder().decode(LinkProgressSyncDTO.self, from: data)
        else { return [] }
        return resp.items
    }

    public func sendHandoff(peer: VidplayerLinkPeer, request: LinkHandoffRequestDTO) async -> Bool {
        guard let body = try? JSONEncoder().encode(request) else { return false }
        return (try? await sendRequest(peer: peer, path: "/api/v1/handoff", method: "POST", body: body, contentType: "application/json", timeout: 8)) != nil
    }

    public func fetchRemoteState(peer: VidplayerLinkPeer) async -> LinkRemotePlaybackStateDTO? {
        guard let data = try? await sendRequest(peer: peer, path: "/api/v1/remote/state", method: "GET", timeout: 5) else {
            return nil
        }
        return try? JSONDecoder().decode(LinkRemotePlaybackStateDTO.self, from: data)
    }

    public func sendRemoteCommand(peer: VidplayerLinkPeer, action: String, value: Double? = nil) async -> LinkRemotePlaybackStateDTO? {
        guard let body = try? JSONEncoder().encode(LinkRemoteCommandDTO(action: action, value: value)),
              let data = try? await sendRequest(peer: peer, path: "/api/v1/remote/command", method: "POST", body: body, contentType: "application/json", timeout: 6)
        else { return nil }
        return try? JSONDecoder().decode(LinkRemotePlaybackStateDTO.self, from: data)
    }

    // MARK: - Internal Helpers

    private func sendRequest(
        peer: VidplayerLinkPeer,
        path: String,
        method: String,
        body: Data? = nil,
        contentType: String? = nil,
        timeout: TimeInterval = 12
    ) async throws -> Data {
        let base = peer.baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)\(path)") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer \(peer.token)", forHTTPHeaderField: "Authorization")
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "VidplayerLink", code: code, userInfo: [NSLocalizedDescriptionKey: "Request failed (HTTP \(code))"])
        }
        return data
    }

    private func mapHits(_ dtos: [LinkSearchHitDTO], sourceId: String) -> [VisualSearchHit] {
        dtos.map { dto in
            let kind: VectorKind = switch dto.kind.lowercased() {
            case "spoken": .spokenQuote
            case "title": .titleMetadata
            default: .deepSceneFrame
            }
            return VisualSearchHit(
                videoId: "\(sourceId)_\(dto.videoId)",
                score: dto.score,
                matchedTimestampMs: dto.matchedTimestampMs,
                kind: kind
            )
        }
    }

    private static func resolveURL(base: String, path: String, token: String) -> String {
        let full = path.hasPrefix("http://") || path.hasPrefix("https://")
            ? path
            : "\(base)/\(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
        let sep = full.contains("?") ? "&" : "?"
        return "\(full)\(sep)token=\(token)"
    }

    private static func encodeJPEG(_ image: CGImage, maxDim: Int) -> Data? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0 && srcH > 0 else { return nil }
        let targetImage: CGImage
        if srcW > maxDim || srcH > maxDim {
            let ratio = min(CGFloat(maxDim) / CGFloat(srcW), CGFloat(maxDim) / CGFloat(srcH))
            let dstW = max(32, Int((CGFloat(srcW) * ratio).rounded()))
            let dstH = max(32, Int((CGFloat(srcH) * ratio).rounded()))
            guard let ctx = CGContext(
                data: nil,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            guard let scaled = ctx.makeImage() else { return nil }
            targetImage = scaled
        } else {
            targetImage = image
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, targetImage, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }
}

private final class BonjourResolveDelegate: NSObject, NetServiceDelegate, @unchecked Sendable {
    private let onResolved: @Sendable (VidplayerLinkDiscoveredDevice) -> Void

    init(onResolved: @escaping @Sendable (VidplayerLinkDiscoveredDevice) -> Void) {
        self.onResolved = onResolved
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let port = sender.port
        guard port > 0 else { return }
        var resolvedIP: String?
        if let addresses = sender.addresses {
            for addrData in addresses {
                addrData.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return }
                    if base.pointee.sa_family == sa_family_t(AF_INET) {
                        var sin = raw.load(as: sockaddr_in.self)
                        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                            let ip = buf.withUnsafeBufferPointer { ptr in
                                String(decoding: ptr.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                            }
                            if !ip.hasPrefix("127.") {
                                resolvedIP = ip
                            }
                        }
                    }
                }
                if resolvedIP != nil { break }
            }
        }
        let host = resolvedIP ?? sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: ".")) ?? "\(sender.name).local"
        var platform = "unknown"
        if let txtData = sender.txtRecordData() {
            let dict = NetService.dictionary(fromTXTRecord: txtData)
            if let pData = dict["platform"], let pStr = String(data: pData, encoding: .utf8) {
                platform = pStr
            }
        }
        let device = VidplayerLinkDiscoveredDevice(
            id: "\(host):\(port)",
            name: sender.name,
            host: host,
            port: port,
            platform: platform
        )
        onResolved(device)
    }
}
