import CoreGraphics
import Foundation
import ImageIO
import Network
import Security
import VidplayerModels

public struct VidplayerLinkHostDelegate: Sendable {
    public var getInfo: @Sendable () async -> LinkInfoDTO
    public var searchText: @Sendable (String, Int) async -> [LinkSearchHitDTO]
    public var searchImage: @Sendable (CGImage) async -> [LinkSearchHitDTO]
    public var searchSimilar: @Sendable (String) async -> [LinkSearchHitDTO]
    public var searchInVideo: @Sendable (String, String) async -> [LinkSearchHitDTO]
    public var handleHandoff: @Sendable (LinkHandoffRequestDTO) async -> Bool
    public var getRemoteState: @Sendable () async -> LinkRemotePlaybackStateDTO
    public var handleRemoteCommand: @Sendable (LinkRemoteCommandDTO) async -> LinkRemotePlaybackStateDTO

    public init(
        getInfo: @escaping @Sendable () async -> LinkInfoDTO,
        searchText: @escaping @Sendable (String, Int) async -> [LinkSearchHitDTO],
        searchImage: @escaping @Sendable (CGImage) async -> [LinkSearchHitDTO],
        searchSimilar: @escaping @Sendable (String) async -> [LinkSearchHitDTO],
        searchInVideo: @escaping @Sendable (String, String) async -> [LinkSearchHitDTO],
        handleHandoff: @escaping @Sendable (LinkHandoffRequestDTO) async -> Bool,
        getRemoteState: @escaping @Sendable () async -> LinkRemotePlaybackStateDTO,
        handleRemoteCommand: @escaping @Sendable (LinkRemoteCommandDTO) async -> LinkRemotePlaybackStateDTO
    ) {
        self.getInfo = getInfo
        self.searchText = searchText
        self.searchImage = searchImage
        self.searchSimilar = searchSimilar
        self.searchInVideo = searchInVideo
        self.handleHandoff = handleHandoff
        self.getRemoteState = getRemoteState
        self.handleRemoteCommand = handleRemoteCommand
    }
}

@MainActor
@Observable
public final class VidplayerLinkHostServer {
    public static let defaultPort: UInt16 = 48921

    public private(set) var state: VidplayerLinkHostState

    private let repository: LibraryRepository
    private let configURL: URL
    private var delegate: VidplayerLinkHostDelegate?
    private var listener: NWListener?
    private let serverQueue = DispatchQueue(label: "vidplayer.link.host", qos: .userInitiated, attributes: .concurrent)

    private struct PersistedHostConfig: Codable {
        var deviceId: String
        var pairingPin: String
        var validTokens: [String]
        var includeLockedVault: Bool
    }

    private var config: PersistedHostConfig

    public init(repository: LibraryRepository, appSupportSubfolder: String = "Vidplayer") {
        self.repository = repository
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent(appSupportSubfolder, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.configURL = dir.appendingPathComponent("vidplayer_link_host.json")

        let loaded: PersistedHostConfig
        if let data = try? Data(contentsOf: configURL),
           let decoded = try? JSONDecoder().decode(PersistedHostConfig.self, from: data)
        {
            loaded = decoded
        } else {
            loaded = PersistedHostConfig(
                deviceId: String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased(),
                pairingPin: Self.generatePin(),
                validTokens: [],
                includeLockedVault: false
            )
        }
        self.config = loaded
        self.state = VidplayerLinkHostState(
            isRunning: false,
            deviceId: loaded.deviceId,
            deviceName: Host.current().localizedName ?? "Mac",
            port: Int(Self.defaultPort),
            pairingPin: loaded.pairingPin,
            includeLockedVault: loaded.includeLockedVault
        )
        persistConfig()
    }

    public func setDelegate(_ delegate: VidplayerLinkHostDelegate) {
        self.delegate = delegate
    }

    public func setIncludeLockedVault(_ include: Bool) {
        config.includeLockedVault = include
        state.includeLockedVault = include
        persistConfig()
    }

    public func regeneratePin() {
        config.pairingPin = Self.generatePin()
        state.pairingPin = config.pairingPin
        persistConfig()
    }

    public func revokeAllTokens() {
        config.validTokens = []
        config.pairingPin = Self.generatePin()
        state.pairingPin = config.pairingPin
        persistConfig()
    }

    public func streamURLForLocalVideo(_ videoId: String) -> String? {
        guard state.isRunning, let base = state.primaryUrl else { return nil }
        let token = config.validTokens.last ?? issueToken()
        let encodedId = videoId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? videoId
        let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        return "\(base)/api/v1/stream/\(encodedId)?token=\(encodedToken)"
    }

    public func toggle() {
        if state.isRunning { stop() } else { start() }
    }

    public func start() {
        guard !state.isRunning else { return }
        state.errorMessage = nil

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        let newListener: NWListener
        do {
            if let port = NWEndpoint.Port(rawValue: Self.defaultPort) {
                newListener = try NWListener(using: params, on: port)
            } else {
                newListener = try NWListener(using: params)
            }
        } catch {
            do {
                newListener = try NWListener(using: params)
            } catch let fallbackError {
                state.errorMessage = fallbackError.localizedDescription
                return
            }
        }

        let txt = NetService.data(fromTXTRecord: [
            "platform": Data("macos".utf8),
            "deviceId": Data(config.deviceId.utf8),
        ])
        newListener.service = NWListener.Service(
            name: state.deviceName,
            type: VidplayerLinkClient.bonjourServiceType,
            txtRecord: txt
        )

        newListener.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch newState {
                case .ready:
                    let actualPort = Int(newListener.port?.rawValue ?? Self.defaultPort)
                    let ips = Self.detectInterfaceIPs()
                    self.state.isRunning = true
                    self.state.port = actualPort
                    self.state.lanUrl = ips.lan.map { "http://\($0):\(actualPort)" }
                    self.state.tailscaleUrl = ips.tailscale.map { "http://\($0):\(actualPort)" }
                    self.state.errorMessage = nil
                case .failed(let error):
                    self.state.isRunning = false
                    self.state.errorMessage = error.localizedDescription
                case .cancelled:
                    self.state.isRunning = false
                default:
                    break
                }
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        listener = newListener
        newListener.start(queue: serverQueue)
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        state.isRunning = false
        state.lanUrl = nil
        state.tailscaleUrl = nil
    }

    private func issueToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        config.validTokens.append(token)
        if config.validTokens.count > 12 {
            config.validTokens = Array(config.validTokens.suffix(12))
        }
        persistConfig()
        return token
    }

    private func isTokenValid(_ token: String?) -> Bool {
        guard let token, !token.isEmpty else { return false }
        return config.validTokens.contains(token)
    }

    private func persistConfig() {
        if let data = try? JSONEncoder().encode(config) {
            try? data.write(to: configURL, options: .atomic)
        }
    }

    // MARK: - HTTP Connection Handling

    private nonisolated func handleConnection(_ connection: NWConnection) {
        connection.start(queue: serverQueue)
        readHTTPRequest(connection: connection, accumulated: Data()) { [weak self] request in
            guard let self, let request else {
                connection.cancel()
                return
            }
            Task {
                await self.routeRequest(request, on: connection)
            }
        }
    }

    private struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let queryItems: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private nonisolated func readHTTPRequest(
        connection: NWConnection,
        accumulated: Data,
        completion: @escaping @Sendable (HTTPRequest?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { completion(nil); return }
            if error != nil {
                completion(nil)
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }

            let separator = Data("\r\n\r\n".utf8)
            if let range = buffer.range(of: separator) {
                let headerData = buffer[..<range.lowerBound]
                let bodyStart = range.upperBound
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    completion(nil)
                    return
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else { completion(nil); return }
                let parts = requestLine.split(separator: " ")
                guard parts.count >= 2 else { completion(nil); return }
                let method = String(parts[0]).uppercased()
                let rawTarget = String(parts[1])

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[key] = val
                    }
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                let currentBodyCount = buffer.count - bodyStart
                if currentBodyCount < contentLength && !isComplete && buffer.count < 16 * 1024 * 1024 {
                    self.readHTTPRequest(connection: connection, accumulated: buffer, completion: completion)
                    return
                }
                let body = Data(buffer[bodyStart..<min(buffer.count, bodyStart + max(0, contentLength))])
                let pathOnly = rawTarget.components(separatedBy: "?").first ?? rawTarget
                var queryMap: [String: String] = [:]
                if let comps = URLComponents(string: "http://localhost\(rawTarget)"), let items = comps.queryItems {
                    for item in items {
                        if let v = item.value { queryMap[item.name] = v }
                    }
                }
                completion(HTTPRequest(method: method, path: pathOnly, queryItems: queryMap, headers: headers, body: body))
            } else if isComplete || buffer.count > 128 * 1024 {
                completion(nil)
            } else {
                self.readHTTPRequest(connection: connection, accumulated: buffer, completion: completion)
            }
        }
    }

    private func routeRequest(_ req: HTTPRequest, on connection: NWConnection) async {
        // 1. Public endpoints: health & pair
        if req.method == "GET" && req.path == "/api/v1/health" {
            let dto = LinkHealthDTO(
                ok: true,
                deviceId: config.deviceId,
                deviceName: state.deviceName,
                platform: "macos"
            )
            sendJSON(dto, status: "200 OK", on: connection)
            return
        }

        if req.method == "POST" && req.path == "/api/v1/pair" {
            guard let pairReq = try? JSONDecoder().decode(LinkPairRequestDTO.self, from: req.body),
                  pairReq.pin.trimmingCharacters(in: .whitespacesAndNewlines) == config.pairingPin
            else {
                sendText("{\"error\":\"Invalid PIN\"}", status: "401 Unauthorized", contentType: "application/json", on: connection)
                return
            }
            let token = issueToken()
            let resp = LinkPairResponseDTO(
                token: token,
                deviceId: config.deviceId,
                deviceName: state.deviceName,
                platform: "macos"
            )
            sendJSON(resp, status: "200 OK", on: connection)
            return
        }

        // 2. Authenticate all remaining endpoints via Authorization: Bearer <token> or ?token=
        let bearerToken: String? = {
            if let auth = req.headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
                return String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            }
            return req.queryItems["token"]
        }()

        guard isTokenValid(bearerToken) else {
            sendText("{\"error\":\"Unauthorized\"}", status: "401 Unauthorized", contentType: "application/json", on: connection)
            return
        }

        // 3. Authenticated routes
        switch (req.method, req.path) {
        case ("GET", "/api/v1/info"):
            let info = if let d = delegate {
                await d.getInfo()
            } else {
                LinkInfoDTO(deviceId: config.deviceId, deviceName: state.deviceName, platform: "macos", videoCount: 0, aiSearchReady: false, indexedVideos: 0)
            }
            sendJSON(info, status: "200 OK", on: connection)

        case ("GET", "/api/v1/videos"):
            let videos = await exposedLocalVideos()
            let dtos = videos.map { v in
                let enc = v.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? v.id
                return LinkVideoDTO(
                    id: v.id,
                    sourceId: v.sourceId,
                    fileName: v.fileName,
                    title: v.title,
                    sizeBytes: v.sizeBytes,
                    durationMs: v.durationMs,
                    createdAtMs: Int64(v.createdAt.timeIntervalSince1970 * 1_000),
                    modifiedAtMs: Int64(v.modifiedAt.timeIntervalSince1970 * 1_000),
                    fileExtension: v.fileExtension,
                    relativePath: v.relativePath,
                    isFavorite: v.isFavorite,
                    videoWidth: v.videoWidth,
                    videoHeight: v.videoHeight,
                    streamPath: "/api/v1/stream/\(enc)",
                    thumbnailPath: "/api/v1/thumb/\(enc)",
                    subtitlePath: "/api/v1/subtitles/\(enc)"
                )
            }
            sendJSON(LinkVideoListDTO(items: dtos), status: "200 OK", on: connection)

        case ("GET", let p) where p.hasPrefix("/api/v1/stream/"),
             ("HEAD", let p) where p.hasPrefix("/api/v1/stream/"):
            let rawId = String(p.dropFirst("/api/v1/stream/".count))
            let videoId = rawId.removingPercentEncoding ?? rawId
            await serveVideoStream(videoId: videoId, rangeHeader: req.headers["range"], headOnly: req.method == "HEAD", on: connection)

        case ("GET", let p) where p.hasPrefix("/api/v1/thumb/"):
            let rawId = String(p.dropFirst("/api/v1/thumb/".count))
            let videoId = rawId.removingPercentEncoding ?? rawId
            await serveThumbnail(videoId: videoId, on: connection)

        case ("GET", let p) where p.hasPrefix("/api/v1/subtitles/"):
            let rawId = String(p.dropFirst("/api/v1/subtitles/".count))
            let videoId = rawId.removingPercentEncoding ?? rawId
            await serveSubtitle(videoId: videoId, on: connection)

        case ("POST", "/api/v1/search/text"):
            let searchReq = (try? JSONDecoder().decode(LinkSearchTextRequestDTO.self, from: req.body))
                ?? LinkSearchTextRequestDTO(query: "", limit: 60)
            let hits = await delegate?.searchText(searchReq.query, searchReq.limit) ?? []
            sendJSON(LinkSearchResponseDTO(hits: hits), status: "200 OK", on: connection)

        case ("POST", "/api/v1/search/image"):
            guard let src = CGImageSourceCreateWithData(req.body as CFData, nil),
                  let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
            else {
                sendText("{\"error\":\"Invalid image\"}", status: "400 Bad Request", contentType: "application/json", on: connection)
                return
            }
            let hits = await delegate?.searchImage(cg) ?? []
            sendJSON(LinkSearchResponseDTO(hits: hits), status: "200 OK", on: connection)

        case ("POST", let p) where p.hasPrefix("/api/v1/search/similar/"):
            let rawId = String(p.dropFirst("/api/v1/search/similar/".count))
            let videoId = rawId.removingPercentEncoding ?? rawId
            let hits = await delegate?.searchSimilar(videoId) ?? []
            sendJSON(LinkSearchResponseDTO(hits: hits), status: "200 OK", on: connection)

        case ("POST", let p) where p.hasPrefix("/api/v1/search/in-video/"):
            let rawId = String(p.dropFirst("/api/v1/search/in-video/".count))
            let videoId = rawId.removingPercentEncoding ?? rawId
            let searchReq = (try? JSONDecoder().decode(LinkSearchTextRequestDTO.self, from: req.body))
                ?? LinkSearchTextRequestDTO(query: "", limit: 20)
            let hits = await delegate?.searchInVideo(videoId, searchReq.query) ?? []
            sendJSON(LinkSearchResponseDTO(hits: hits), status: "200 OK", on: connection)

        case ("POST", "/api/v1/progress/sync"):
            let incoming = (try? JSONDecoder().decode(LinkProgressSyncDTO.self, from: req.body))?.items ?? []
            let merged = await mergeProgress(incoming: incoming)
            sendJSON(LinkProgressSyncDTO(items: merged), status: "200 OK", on: connection)

        case ("POST", "/api/v1/handoff"):
            guard let handoffReq = try? JSONDecoder().decode(LinkHandoffRequestDTO.self, from: req.body) else {
                sendText("{\"error\":\"Invalid handoff payload\"}", status: "400 Bad Request", contentType: "application/json", on: connection)
                return
            }
            let ok = await delegate?.handleHandoff(handoffReq) ?? false
            sendText("{\"ok\":\(ok ? "true" : "false")}", status: ok ? "200 OK" : "404 Not Found", contentType: "application/json", on: connection)

        case ("GET", "/api/v1/remote/state"):
            let remoteState = await delegate?.getRemoteState() ?? LinkRemotePlaybackStateDTO()
            sendJSON(remoteState, status: "200 OK", on: connection)

        case ("POST", "/api/v1/remote/command"):
            guard let cmd = try? JSONDecoder().decode(LinkRemoteCommandDTO.self, from: req.body) else {
                sendText("{\"error\":\"Invalid command\"}", status: "400 Bad Request", contentType: "application/json", on: connection)
                return
            }
            let updated = await delegate?.handleRemoteCommand(cmd) ?? LinkRemotePlaybackStateDTO()
            sendJSON(updated, status: "200 OK", on: connection)

        default:
            sendText("{\"error\":\"Not found\"}", status: "404 Not Found", contentType: "application/json", on: connection)
        }
    }

    private func exposedLocalVideos() async -> [VideoItem] {
        let sources = await repository.db.fetchSources()
        let allowedSourceIds = Set(
            sources
                .filter { $0.type != .vidsServer && (config.includeLockedVault || !$0.isLocked) }
                .map(\.id)
        )
        let all = await repository.db.fetchAllVideos()
        return all.filter { allowedSourceIds.contains($0.sourceId) }
    }

    private func mergeProgress(incoming: [LinkProgressEntryDTO]) async -> [LinkProgressEntryDTO] {
        let existing = await repository.db.fetchProgressMap()
        var merged: [String: LinkProgressEntryDTO] = existing.mapValues { p in
            LinkProgressEntryDTO(
                videoId: p.videoId,
                positionMs: p.positionMs,
                durationMs: p.durationMs,
                updatedAtMs: Int64(p.updatedAt.timeIntervalSince1970 * 1_000)
            )
        }
        for entry in incoming {
            let cur = merged[entry.videoId]
            if cur == nil || entry.updatedAtMs > (cur?.updatedAtMs ?? 0) {
                await repository.db.saveProgress(
                    videoId: entry.videoId,
                    positionMs: entry.positionMs,
                    durationMs: entry.durationMs
                )
                merged[entry.videoId] = entry
            }
        }
        return Array(merged.values)
    }

    private func serveThumbnail(videoId: String, on connection: NWConnection) async {
        guard let video = await exposedLocalVideos().first(where: { $0.id == videoId }) else {
            sendText("Not found", status: "404 Not Found", contentType: "text/plain", on: connection)
            return
        }
        var thumbPath = video.thumbnailPath
        if thumbPath == nil || !FileManager.default.fileExists(atPath: thumbPath ?? "") {
            let probe = await repository.ensureThumbnail(for: video)
            thumbPath = probe.thumbnailPath
        }
        guard let path = thumbPath, let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            sendText("No thumbnail", status: "404 Not Found", contentType: "text/plain", on: connection)
            return
        }
        sendBytes(data, status: "200 OK", contentType: "image/jpeg", on: connection)
    }

    private func serveSubtitle(videoId: String, on connection: NWConnection) async {
        guard let video = await exposedLocalVideos().first(where: { $0.id == videoId }),
              let fileURL = video.url, fileURL.isFileURL
        else {
            sendText("Not found", status: "404 Not Found", contentType: "text/plain", on: connection)
            return
        }
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let dir = fileURL.deletingLastPathComponent()
        let exts = ["srt", "vtt", "ass"]
        for ext in exts {
            let candidate = dir.appendingPathComponent("\(stem).\(ext)")
            if FileManager.default.fileExists(atPath: candidate.path),
               let data = try? Data(contentsOf: candidate)
            {
                let mime = ext == "vtt" ? "text/vtt; charset=utf-8" : "text/plain; charset=utf-8"
                sendBytes(data, status: "200 OK", contentType: mime, on: connection)
                return
            }
        }
        sendText("No subtitle", status: "404 Not Found", contentType: "text/plain", on: connection)
    }

    private func serveVideoStream(videoId: String, rangeHeader: String?, headOnly: Bool, on connection: NWConnection) async {
        guard let video = await exposedLocalVideos().first(where: { $0.id == videoId }),
              let fileURL = video.url, fileURL.isFileURL,
              FileManager.default.fileExists(atPath: fileURL.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let totalLength = attrs[.size] as? Int64, totalLength > 0
        else {
            sendText("Not found", status: "404 Not Found", contentType: "text/plain", on: connection)
            return
        }

        let mime = Self.mimeType(for: video.fileExtension)
        var start: Int64 = 0
        var end: Int64 = totalLength - 1
        var isPartial = false

        if let rangeHeader, rangeHeader.lowercased().hasPrefix("bytes=") {
            let spec = rangeHeader.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                let sStr = String(bounds[0]).trimmingCharacters(in: .whitespaces)
                let eStr = String(bounds[1]).trimmingCharacters(in: .whitespaces)
                if !sStr.isEmpty, let s = Int64(sStr) {
                    start = min(max(0, s), totalLength - 1)
                    if !eStr.isEmpty, let e = Int64(eStr) {
                        end = min(max(start, e), totalLength - 1)
                    }
                    isPartial = true
                } else if !eStr.isEmpty, let suffix = Int64(eStr) {
                    start = max(0, totalLength - suffix)
                    isPartial = true
                }
            }
        }

        let contentLength = end - start + 1
        var headerStr = isPartial
            ? "HTTP/1.1 206 Partial Content\r\n"
            : "HTTP/1.1 200 OK\r\n"
        headerStr += "Content-Type: \(mime)\r\n"
        headerStr += "Accept-Ranges: bytes\r\n"
        headerStr += "Content-Length: \(contentLength)\r\n"
        if isPartial {
            headerStr += "Content-Range: bytes \(start)-\(end)/\(totalLength)\r\n"
        }
        headerStr += "Connection: close\r\n\r\n"

        let headerData = Data(headerStr.utf8)
        if headOnly {
            connection.send(content: headerData, completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        // Stream file in 256 KB chunks off MainActor so RAM stays flat even for 50 GB 4K MKVs
        let queue = serverQueue
        let startOffset = UInt64(start)
        queue.async {
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
                connection.cancel()
                return
            }
            do {
                try handle.seek(toOffset: startOffset)
            } catch {
                try? handle.close()
                connection.cancel()
                return
            }
            connection.send(content: headerData, completion: .contentProcessed { err in
                if err != nil {
                    try? handle.close()
                    connection.cancel()
                    return
                }
                Self.pumpFileChunk(handle: handle, remaining: contentLength, connection: connection)
            })
        }
    }

    private nonisolated static func pumpFileChunk(handle: FileHandle, remaining: Int64, connection: NWConnection) {
        if remaining <= 0 {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let toRead = Int(min(remaining, 256 * 1024))
        guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty else {
            try? handle.close()
            connection.cancel()
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { err in
            if err != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            Self.pumpFileChunk(handle: handle, remaining: nextRemaining, connection: connection)
        })
    }

    // MARK: - HTTP Response Helpers

    private nonisolated func sendJSON<T: Encodable>(_ value: T, status: String, on connection: NWConnection) {
        let data = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
        sendBytes(data, status: status, contentType: "application/json; charset=utf-8", on: connection)
    }

    private nonisolated func sendText(_ text: String, status: String, contentType: String, on connection: NWConnection) {
        sendBytes(Data(text.utf8), status: status, contentType: contentType, on: connection)
    }

    private nonisolated func sendBytes(_ body: Data, status: String, contentType: String, on connection: NWConnection) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Network & PIN Utilities

    private static func generatePin() -> String {
        String(format: "%06d", Int.random(in: 100_000...999_999))
    }

    public nonisolated static func detectInterfaceIPs() -> (lan: String?, tailscale: String?) {
        var lanIP: String?
        var tailscaleIP: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return (nil, nil) }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = hostname.withUnsafeBufferPointer { buf in
                        String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    }
                    if ip.hasPrefix("100.") {
                        tailscaleIP = tailscaleIP ?? ip
                    } else if name.hasPrefix("en") && !ip.hasPrefix("169.254.") {
                        lanIP = lanIP ?? ip
                    } else if lanIP == nil && !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                        lanIP = ip
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return (lanIP, tailscaleIP)
    }

    private nonisolated static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "mp4", "m4v": "video/mp4"
        case "mkv": "video/x-matroska"
        case "webm": "video/webm"
        case "mov": "video/quicktime"
        case "avi": "video/x-msvideo"
        case "ts", "m2ts": "video/mp2t"
        default: "application/octet-stream"
        }
    }
}
