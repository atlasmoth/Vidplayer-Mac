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
    public let networkMedia: NetworkMediaService
    public let hoverPreview: HoverPreviewController
    public let playbackController: AdaptivePlaybackController

    public let libraryVM: LibraryViewModel
    public let playerVM: PlayerViewModel

    public var isPlayerPresented = false
    public var showingSourcesSheet = false
    public var showingAIHubSheet = false
    public var showingNetworkSheet = false
    public var statusToast: String?

    private let directoryWatcher = DirectoryWatcher()
    private var toastTask: Task<Void, Never>?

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
        self.networkMedia = NetworkMediaService()
        self.hoverPreview = HoverPreviewController()
        self.playbackController = AdaptivePlaybackController()

        self.libraryVM = LibraryViewModel(
            repository: repository,
            preferences: preferences,
            indexCoordinator: indexCoordinator,
            networkMedia: networkMedia
        )
        self.playerVM = PlayerViewModel(
            controller: playbackController,
            repository: repository,
            preferences: preferences,
            indexCoordinator: indexCoordinator,
            speechService: speechService,
            lanService: lanService,
            networkMedia: networkMedia
        )

        wireCallbacks()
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
        if indexCoordinator.modelState.status == .ready && !libraryVM.videos.isEmpty {
            indexCoordinator.startIndexing(forceReindex: false, ignorePowerConstraint: false)
        }
    }

    public func makeStandalonePlayerViewModel() -> PlayerViewModel {
        let controller = AdaptivePlaybackController()
        return PlayerViewModel(
            controller: controller,
            repository: repository,
            preferences: preferences,
            indexCoordinator: indexCoordinator,
            speechService: speechService,
            lanService: lanService,
            networkMedia: networkMedia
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
