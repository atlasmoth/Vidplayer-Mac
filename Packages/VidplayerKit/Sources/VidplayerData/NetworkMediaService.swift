import Foundation
import VidplayerModels

public actor NetworkMediaService {
    private let streamsURL: URL
    private let serversURL: URL
    private let downloadedSubsDir: URL

    private var cachedStreams: [NetworkStreamEntry]
    private var cachedServers: [RemoteMediaServer]

    public init(appSupportSubfolder: String = "Vidplayer") {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent(appSupportSubfolder, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        self.streamsURL = dir.appendingPathComponent("network_streams.json")
        self.serversURL = dir.appendingPathComponent("remote_servers.json")
        self.downloadedSubsDir = dir.appendingPathComponent("DownloadedSubtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloadedSubsDir, withIntermediateDirectories: true)

        self.cachedStreams = (try? Data(contentsOf: streamsURL)).flatMap {
            try? JSONDecoder().decode([NetworkStreamEntry].self, from: $0)
        } ?? []
        self.cachedServers = (try? Data(contentsOf: serversURL)).flatMap {
            try? JSONDecoder().decode([RemoteMediaServer].self, from: $0)
        } ?? []
    }

    public func loadStreams() -> [NetworkStreamEntry] { cachedStreams }

    public func saveStream(title: String, urlString: String) -> [NetworkStreamEntry] {
        let cleanURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanURL.isEmpty else { return cachedStreams }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        cachedStreams.removeAll { $0.urlString == cleanURL }
        cachedStreams.insert(
            NetworkStreamEntry(title: cleanTitle.isEmpty ? cleanURL : cleanTitle, urlString: cleanURL),
            at: 0
        )
        cachedStreams = Array(cachedStreams.prefix(20))
        persist(cachedStreams, to: streamsURL)
        return cachedStreams
    }

    public func deleteStream(id: String) -> [NetworkStreamEntry] {
        cachedStreams.removeAll { $0.id == id }
        persist(cachedStreams, to: streamsURL)
        return cachedStreams
    }

    public func loadServers() -> [RemoteMediaServer] { cachedServers }

    public func addServer(_ server: RemoteMediaServer) -> [RemoteMediaServer] {
        cachedServers.removeAll { $0.id == server.id || $0.baseURLString == server.baseURLString }
        cachedServers.insert(server, at: 0)
        persist(cachedServers, to: serversURL)
        return cachedServers
    }

    public func deleteServer(id: String) -> [RemoteMediaServer] {
        cachedServers.removeAll { $0.id == id }
        persist(cachedServers, to: serversURL)
        return cachedServers
    }

    public func fetchVideos(from server: RemoteMediaServer) async throws -> [VideoItem] {
        let base = server.baseURLString.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        switch server.kind {
        case .jellyfin, .emby:
            let path = "\(base)/Items?IncludeItemTypes=Movie,Episode,Video&Recursive=true&Fields=MediaSources,RunTimeTicks&Limit=120"
            guard let url = URL(string: path) else { throw URLError(.badURL) }
            var req = URLRequest(url: url)
            req.setValue(server.apiToken, forHTTPHeaderField: "X-Emby-Token")
            let (data, _) = try await URLSession.shared.data(for: req)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let items = json?["Items"] as? [[String: Any]] ?? []
            return items.compactMap { item in
                guard let id = item["Id"] as? String, let name = item["Name"] as? String else { return nil }
                let ticks = item["RunTimeTicks"] as? Int64 ?? 0
                let durationMs = ticks / 10_000
                let streamURL = "\(base)/Videos/\(id)/stream?static=true&api_key=\(server.apiToken)"
                return VideoItem(
                    id: "srv_\(server.id)_\(id)",
                    sourceId: server.id,
                    fileName: "\(name).mkv",
                    title: name,
                    urlString: streamURL,
                    durationMs: durationMs,
                    fileExtension: "mkv",
                    relativePath: server.name
                )
            }
        case .plex:
            let path = "\(base)/library/all?X-Plex-Token=\(server.apiToken)"
            guard let url = URL(string: path) else { throw URLError(.badURL) }
            var req = URLRequest(url: url)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, _) = try await URLSession.shared.data(for: req)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let container = json?["MediaContainer"] as? [String: Any]
            let meta = container?["Metadata"] as? [[String: Any]] ?? []
            return meta.compactMap { item in
                guard let key = item["ratingKey"] as? String,
                      let title = item["title"] as? String,
                      let media = (item["Media"] as? [[String: Any]])?.first,
                      let part = (media["Part"] as? [[String: Any]])?.first,
                      let partKey = part["key"] as? String
                else { return nil }
                let durationMs = item["duration"] as? Int64 ?? 0
                let streamURL = "\(base)\(partKey)?X-Plex-Token=\(server.apiToken)"
                return VideoItem(
                    id: "plex_\(server.id)_\(key)",
                    sourceId: server.id,
                    fileName: "\(title).mp4",
                    title: title,
                    urlString: streamURL,
                    durationMs: durationMs,
                    fileExtension: "mp4",
                    relativePath: server.name
                )
            }
        case .webdav:
            guard let url = URL(string: base) else { throw URLError(.badURL) }
            return [
                VideoItem(
                    id: "webdav_\(server.id)",
                    sourceId: server.id,
                    fileName: url.lastPathComponent.isEmpty ? server.name : url.lastPathComponent,
                    title: server.name,
                    urlString: base,
                    fileExtension: url.pathExtension.isEmpty ? "mkv" : url.pathExtension.lowercased(),
                    relativePath: server.name
                ),
            ]
        }
    }

    public func searchOnlineSubtitles(query: String, language: String = "eng") async -> [OnlineSubtitleResult] {
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty,
              let encoded = clean.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://rest.opensubtitles.org/search/query-\(encoded)/sublanguageid-\(language)")
        else { return [] }

        var req = URLRequest(url: url)
        req.setValue("VidplayerMac v1.0", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 10

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }

        return arr.prefix(15).compactMap { item in
            guard let fileName = item["SubFileName"] as? String,
                  let dl = item["SubDownloadLink"] as? String
            else { return nil }
            let id = (item["IDSubtitleFile"] as? String) ?? UUID().uuidString
            let lang = (item["LanguageName"] as? String) ?? language.uppercased()
            let rating = Double(item["SubRating"] as? String ?? "0") ?? 0
            // Strip .gz suffix when direct SRT endpoint is available
            let directLink = dl.replacingOccurrences(of: ".gz", with: "")
            return OnlineSubtitleResult(
                id: id,
                fileName: fileName,
                language: lang,
                downloadURLString: directLink,
                rating: rating
            )
        }
    }

    public func downloadOnlineSubtitle(_ result: OnlineSubtitleResult) async -> URL? {
        guard let url = URL(string: result.downloadURLString) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("VidplayerMac v1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode),
              !data.isEmpty
        else { return nil }

        let safeName = result.fileName.replacingOccurrences(of: "/", with: "_")
        let finalName = safeName.hasSuffix(".srt") || safeName.hasSuffix(".vtt") ? safeName : "\(safeName).srt"
        let outURL = downloadedSubsDir.appendingPathComponent(finalName)
        do {
            try data.write(to: outURL, options: .atomic)
            return outURL
        } catch {
            return nil
        }
    }

    private func persist<T: Encodable>(_ value: T, to url: URL) {
        if let data = try? JSONEncoder().encode(value) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
