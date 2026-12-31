import AppKit
import CoreGraphics
import Foundation
import SwiftData
import SwiftUI
import VidplayerData
import VidplayerDesignSystem
import VidplayerIntelligence
import VidplayerModels
import VidplayerPlatform
import VidplayerPlayback

@MainActor
@Observable
public final class AppContainer {
    public let modelContainer: ModelContainer
    public let repository: LibraryRepository
    public let preferences: PreferencesStore
    public let indexCoordinator: VisualIndexCoordinator
    public let speechService: OfflineSpeechService
    public let lanService: LanContinuityService
    public let linkClient: VidplayerLinkClient
    public let linkHost: VidplayerLinkHostServer
    public let networkMedia: NetworkMediaService
    public let hoverPreview: HoverPreviewController
    public let playbackController: AdaptivePlaybackController

    public let libraryVM: LibraryViewModel
    public let playerVM: PlayerViewModel

    public var isPlayerPresented = false
    public var showingSourcesSheet = false
    public var showingAIHubSheet = false
    public var showingNetworkSheet = false
    public var showingLinkSheet = false
    public var statusToast: String?

    private let directoryWatcher = DirectoryWatcher()
    private var toastTask: Task<Void, Never>?
    @ObservationIgnored private let standalonePlayers = NSHashTable<AnyObject>.weakObjects()

    public init() {
        let container: ModelContainer
        do {
            container = try LibraryRepository.makeDefaultContainer()
        } catch {
            fatalError("Failed to initialize SwiftData container: \(error)")
        }
        self.modelContainer = container
        self.repository = LibraryRepository(container: container)
        self.preferences = PreferencesStore()
        self.indexCoordinator = VisualIndexCoordinator(
            repository: repository,
            preferences: preferences
        )
        self.speechService = OfflineSpeechService(coordinator: indexCoordinator)
        self.lanService = LanContinuityService()
        self.linkClient = VidplayerLinkClient()
        self.linkHost = VidplayerLinkHostServer(repository: repository)
        self.networkMedia = NetworkMediaService()
        self.hoverPreview = HoverPreviewController()
        self.playbackController = AdaptivePlaybackController()

        self.libraryVM = LibraryViewModel(
            repository: repository,
            preferences: preferences,
            indexCoordinator: indexCoordinator,
            networkMedia: networkMedia,
            linkClient: linkClient
        )
        self.playerVM = PlayerViewModel(
            controller: playbackController,
            repository: repository,
            preferences: preferences,
            indexCoordinator: indexCoordinator,
            speechService: speechService,
            lanService: lanService,
            networkMedia: networkMedia,
            linkClient: linkClient
        )

        wireCallbacks()
        wireLinkHostDelegate()
    }

    private func wireCallbacks() {
        playerVM.onRequestClose = { [weak self] in
            self?.closePlayer()
        }
        playerVM.onRequestFindSimilar = { [weak self] video, frameImage in
            guard let self else { return }
            self.closePlayer()
            Task {
                if let frameImage {
                    await self.libraryVM.searchByCGImage(frameImage, label: "Scene from \(video.title)")
                } else {
                    await self.libraryVM.searchSimilarToVideo(video)
                }
            }
        }
        playerVM.onToast = { [weak self] message in
            self?.showToast(message)
        }
        libraryVM.onToast = { [weak self] message in
            self?.showToast(message)
        }
        libraryVM.onSourcesChanged = { [weak self] sources in
            self?.updateDirectoryWatchers(for: sources)
        }
    }

    public func bootstrap() async {
        await libraryVM.bootstrap()
        await indexCoordinator.refreshState()
        lanService.startDiscovery()
        linkClient.startDiscovery()
        if indexCoordinator.modelState.status == .ready && !libraryVM.videos.isEmpty {
            indexCoordinator.startIndexing(forceReindex: false, ignorePowerConstraint: false)
        }
    }

    public func makeStandalonePlayerViewModel() -> PlayerViewModel {
        let controller = AdaptivePlaybackController()
        let vm = PlayerViewModel(
            controller: controller,
            repository: repository,
            preferences: preferences,
            indexCoordinator: indexCoordinator,
            speechService: speechService,
            lanService: lanService,
            networkMedia: networkMedia,
            linkClient: linkClient
        )
        standalonePlayers.add(vm)
        return vm
    }

    public func stopAllPlayback() {
        hoverPreview.stopPreview()
        if isPlayerPresented {
            closePlayer()
        } else {
            playerVM.close()
        }
        for obj in standalonePlayers.allObjects {
            if let vm = obj as? PlayerViewModel {
                vm.close()
            }
        }
        standalonePlayers.removeAllObjects()
    }

    public func handleWillTerminate() {
        stopAllPlayback()
        indexCoordinator.pauseIndexing()
        DockProgressController.shared.clearAll()
    }

    public func pairRemoteDevice(baseUrl: String, pin: String) async throws -> VidplayerLinkPeer {
        let peer = try await linkClient.pair(baseUrl: baseUrl, pin: pin)
        let source = MediaSource(
            id: peer.id,
            name: peer.name,
            urlString: peer.baseUrl,
            bookmarkData: nil,
            type: .vidsServer,
            includeSubfolders: true,
            isAvailable: true,
            isLocked: false
        )
        await repository.db.upsertSource(source)
        await libraryVM.syncSource(source)
        showToast("Paired with \(peer.name)")
        return peer
    }

    public func handoffCurrentVideo(to peer: VidplayerLinkPeer) {
        playerVM.handoffToLinkPeer(peer, linkHost: linkHost)
    }

    private func wireLinkHostDelegate() {
        let repo = repository
        let coord = indexCoordinator
        linkHost.setDelegate(
            VidplayerLinkHostDelegate(
                getInfo: { [weak self] in
                    await MainActor.run {
                        let s = self?.linkHost.state
                        let p = coord.indexProgress
                        let localCount = self?.libraryVM.videos.filter { !$0.sourceId.hasPrefix("link_") }.count ?? 0
                        return LinkInfoDTO(
                            deviceId: s?.deviceId ?? "",
                            deviceName: s?.deviceName ?? "Mac",
                            platform: "macos",
                            videoCount: localCount,
                            aiSearchReady: coord.modelState.status == .ready && p.totalEmbeddings > 0,
                            indexedVideos: p.indexedVideos
                        )
                    }
                },
                searchText: { [weak self] query, limit in
                    let includeLocked = await MainActor.run { self?.linkHost.state.includeLockedVault ?? false }
                    let sources = await repo.db.fetchSources()
                    let excludedSources = Set(
                        sources
                            .filter { $0.type == .vidsServer || (!includeLocked && $0.isLocked) }
                            .map(\.id)
                    )
                    let aiReady = await MainActor.run { coord.modelState.status == .ready }
                    var results: [LinkSearchHitDTO] = []
                    if aiReady {
                        let hits = await coord.searchByText(
                            query: query,
                            activeSourceId: nil,
                            lockedSourceIds: excludedSources
                        )
                        results = hits.prefix(limit).map { hit in
                            let kindStr: String = switch hit.kind {
                            case .spokenQuote: "spoken"
                            case .titleMetadata: "title"
                            default: "visual"
                            }
                            return LinkSearchHitDTO(
                                videoId: hit.videoId,
                                score: hit.score,
                                matchedTimestampMs: hit.matchedTimestampMs,
                                kind: kindStr
                            )
                        }
                    }
                    // Also include direct filename/title substring matches if missing
                    let qLower = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !qLower.isEmpty {
                        let existingIds = Set(results.map(\.videoId))
                        let localVids = await repo.db.fetchAllVideos()
                        for v in localVids where !excludedSources.contains(v.sourceId) && !existingIds.contains(v.id) {
                            if v.title.lowercased().contains(qLower) || v.fileName.lowercased().contains(qLower) {
                                results.append(LinkSearchHitDTO(videoId: v.id, score: 0.72, matchedTimestampMs: 0, kind: "title"))
                                if results.count >= limit { break }
                            }
                        }
                    }
                    return Array(results.prefix(limit))
                },
                searchImage: { [weak self] cgImage in
                    let includeLocked = await MainActor.run { self?.linkHost.state.includeLockedVault ?? false }
                    let sources = await repo.db.fetchSources()
                    let excludedSources = Set(
                        sources
                            .filter { $0.type == .vidsServer || (!includeLocked && $0.isLocked) }
                            .map(\.id)
                    )
                    let hits = await coord.searchByImage(
                        cgImage: cgImage,
                        activeSourceId: nil,
                        lockedSourceIds: excludedSources
                    )
                    return hits.map {
                        LinkSearchHitDTO(videoId: $0.videoId, score: $0.score, matchedTimestampMs: $0.matchedTimestampMs, kind: "visual")
                    }
                },
                searchSimilar: { [weak self] videoId in
                    guard let video = await repo.db.fetchVideo(id: videoId) else { return [] }
                    let includeLocked = await MainActor.run { self?.linkHost.state.includeLockedVault ?? false }
                    let sources = await repo.db.fetchSources()
                    let excludedSources = Set(
                        sources
                            .filter { $0.type == .vidsServer || (!includeLocked && $0.isLocked) }
                            .map(\.id)
                    )
                    let hits = await coord.searchSimilarToVideo(
                        video,
                        activeSourceId: nil,
                        lockedSourceIds: excludedSources
                    )
                    return hits.map {
                        LinkSearchHitDTO(videoId: $0.videoId, score: $0.score, matchedTimestampMs: $0.matchedTimestampMs, kind: "visual")
                    }
                },
                searchInVideo: { videoId, query in
                    let hits = await coord.searchWithinVideo(videoId: videoId, query: query)
                    return hits.map { hit in
                        let kindStr = hit.kind == .spokenQuote ? "spoken" : "visual"
                        return LinkSearchHitDTO(
                            videoId: hit.videoId,
                            score: hit.score,
                            matchedTimestampMs: hit.matchedTimestampMs,
                            kind: kindStr
                        )
                    }
                },
                handleHandoff: { [weak self] request in
                    await MainActor.run {
                        guard let self else { return false }
                        if let vid = request.videoId, let local = self.libraryVM.videos.first(where: { $0.id == vid }) {
                            self.openVideo(local, queue: [local], startPositionMs: max(0, request.positionMs))
                            NSApp.activate(ignoringOtherApps: true)
                            self.showToast("Continued “\(local.title)” from remote device")
                            return true
                        }
                        if let streamUrl = request.streamUrl, !streamUrl.isEmpty {
                            let cleanTitle = request.title.isEmpty ? "Remote Handoff" : request.title
                            let item = VideoItem(
                                id: "handoff_\(streamUrl.hashValue)",
                                sourceId: "handoff",
                                fileName: "\(cleanTitle).mp4",
                                title: cleanTitle,
                                urlString: streamUrl,
                                fileExtension: "mp4",
                                relativePath: "Handoff"
                            )
                            self.openVideo(item, queue: [item], startPositionMs: max(0, request.positionMs))
                            NSApp.activate(ignoringOtherApps: true)
                            self.showToast("Playing “\(cleanTitle)” handed off from device")
                            return true
                        }
                        return false
                    }
                },
                getRemoteState: { [weak self] in
                    await MainActor.run {
                        guard let self else { return LinkRemotePlaybackStateDTO() }
                        return self.currentRemotePlaybackState()
                    }
                },
                handleRemoteCommand: { [weak self] cmd in
                    await MainActor.run {
                        guard let self else { return LinkRemotePlaybackStateDTO() }
                        if self.isPlayerPresented {
                            switch cmd.action.lowercased() {
                            case "play": self.playerVM.controller.play()
                            case "pause": self.playerVM.controller.pause()
                            case "toggle": self.playerVM.togglePlayPause()
                            case "seek_by":
                                let delta = Int64(cmd.value ?? 5_000)
                                self.playerVM.controller.seek(byMs: delta)
                            case "seek_to":
                                let pos = Int64(max(0, cmd.value ?? 0))
                                self.playerVM.seekTo(pos, exact: true)
                            case "next": self.playerVM.playNext()
                            case "previous": self.playerVM.playPrevious()
                            case "toggle_mute": self.playerVM.toggleMute()
                            case "volume":
                                if let v = cmd.value {
                                    self.playerVM.setVolume(Float(min(max(v, 0), 1)))
                                }
                            case "speed":
                                if let s = cmd.value {
                                    self.playerVM.setPlaybackSpeed(min(max(s, 0.25), 3.0))
                                }
                            default: break
                            }
                        }
                        return self.currentRemotePlaybackState()
                    }
                }
            )
        )
    }

    private func currentRemotePlaybackState() -> LinkRemotePlaybackStateDTO {
        guard isPlayerPresented, let active = playerVM.currentVideo else {
            return LinkRemotePlaybackStateDTO(isActive: false)
        }
        return LinkRemotePlaybackStateDTO(
            isActive: true,
            videoId: active.id,
            title: active.title,
            isPlaying: playbackController.isPlaying,
            positionMs: playbackController.positionMs,
            durationMs: max(playbackController.durationMs, active.durationMs),
            volume: Double(playerVM.volume),
            muted: playerVM.muted,
            playbackSpeed: playerVM.playbackSpeed
        )
    }

    public func openVideo(_ video: VideoItem, queue: [VideoItem], startPositionMs: Int64? = nil) {
        hoverPreview.stopPreview()
        indexCoordinator.isMainPlayerActive = true
        isPlayerPresented = true
        let resolvedQueue = queue.isEmpty ? [video] : queue
        Task {
            await playerVM.open(
                video: video,
                queue: resolvedQueue,
                explicitStartMs: startPositionMs,
                lockedSourceIds: libraryVM.lockedSourceIds
            )
            await libraryVM.reloadProgressAndVideos()
        }
    }

    public func closePlayer() {
        guard isPlayerPresented else { return }
        playerVM.close()
        indexCoordinator.isMainPlayerActive = false
        isPlayerPresented = false
        Task {
            await libraryVM.reloadProgressAndVideos()
        }
    }

    public func addFolder() {
        Task {
            await libraryVM.addFolder()
        }
    }

    public func pasteImageToSearch() {
        if isPlayerPresented {
            closePlayer()
        }
        guard let cg = ClipboardImageBridge.readClipboardImage() else {
            showToast("No image found on clipboard")
            return
        }
        Task {
            await libraryVM.searchByCGImage(cg, label: "Clipboard Image")
        }
    }

    public func handleExternalURLs(_ urls: [URL]) {
        guard let first = urls.first else { return }
        if first.scheme == "vidplayer" {
            handleDeepLink(first)
            return
        }
        var isDir: ObjCBool = false
        if first.isFileURL && FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir) && isDir.boolValue {
            if isPlayerPresented { closePlayer() }
            Task { await libraryVM.addDroppedFolder(first) }
            return
        }
        let ext = first.pathExtension.lowercased()
        if VideoItem.supportedVideoExtensions.contains(ext) {
            let siblings = SiblingQueueResolver.siblingVideos(around: first)
            let target = siblings.first(where: { $0.url?.standardizedFileURL == first.standardizedFileURL })
                ?? VideoItem(
                    id: "external_\(first.standardizedFileURL.path.hashValue)",
                    sourceId: "external",
                    fileName: first.lastPathComponent,
                    title: VideoFormatting.title(from: first.lastPathComponent),
                    urlString: first.absoluteString,
                    fileExtension: ext,
                    relativePath: first.lastPathComponent
                )
            openVideo(target, queue: siblings.isEmpty ? [target] : siblings)
        } else if ["png", "jpg", "jpeg", "heic", "webp", "tiff", "bmp"].contains(ext) {
            if isPlayerPresented { closePlayer() }
            Task {
                await libraryVM.searchByImageURL(first)
            }
        }
    }

    public func openNetworkStream(urlString: String, title: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme != nil else {
            showToast("Enter a valid stream URL (http/https/rtsp/m3u8)")
            return
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanTitle.isEmpty ? (url.lastPathComponent.isEmpty ? trimmed : url.lastPathComponent) : cleanTitle
        let item = VideoItem(
            id: "stream_\(trimmed.hashValue)",
            sourceId: "network",
            fileName: resolvedTitle,
            title: resolvedTitle,
            urlString: trimmed,
            fileExtension: url.pathExtension.isEmpty ? "m3u8" : url.pathExtension.lowercased(),
            relativePath: url.host ?? "Stream"
        )
        Task {
            await libraryVM.recordNetworkStream(title: resolvedTitle, urlString: trimmed)
        }
        showingNetworkSheet = false
        openVideo(item, queue: [item], startPositionMs: 0)
    }

    public func showToast(_ message: String) {
        statusToast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.8))
            if !Task.isCancelled {
                statusToast = nil
            }
        }
    }

    private func handleDeepLink(_ url: URL) {
        if url.host == "search",
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let q = components.queryItems?.first(where: { $0.name == "q" })?.value
        {
            if isPlayerPresented { closePlayer() }
            libraryVM.updateSearchText(q)
        }
    }

    private func updateDirectoryWatchers(for sources: [MediaSource]) {
        let urls = sources.compactMap(\.url).filter { FileManager.default.fileExists(atPath: $0.path) }
        directoryWatcher.watch(urls: urls) { [weak self] in
            Task { @MainActor in
                await self?.libraryVM.syncAllSources(silent: true)
            }
        }
    }
}
