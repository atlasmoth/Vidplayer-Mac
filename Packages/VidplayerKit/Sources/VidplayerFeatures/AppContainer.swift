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
    public let hoverPreview: HoverPreviewController
    public let playbackController: AdaptivePlaybackController

    public let libraryVM: LibraryViewModel
    public let playerVM: PlayerViewModel

    public var isPlayerPresented = false
    public var showingSourcesSheet = false
    public var showingAIHubSheet = false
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
        self.hoverPreview = HoverPreviewController()
        self.playbackController = AdaptivePlaybackController()

        self.libraryVM = LibraryViewModel(
            repository: repository,
            preferences: preferences,
            indexCoordinator: indexCoordinator
        )
        self.playerVM = PlayerViewModel(
            controller: playbackController,
            repository: repository,
            preferences: preferences,
            indexCoordinator: indexCoordinator,
            speechService: speechService,
            lanService: lanService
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
            let adHoc = VideoItem(
                id: "external_\(first.path.hashValue)",
                sourceId: "external",
                fileName: first.lastPathComponent,
                title: VideoFormatting.title(from: first.lastPathComponent),
                urlString: first.absoluteString,
                fileExtension: ext,
                relativePath: first.lastPathComponent
            )
            openVideo(adHoc, queue: [adHoc])
        } else if ["png", "jpg", "jpeg", "heic", "webp", "tiff", "bmp"].contains(ext) {
            if isPlayerPresented { closePlayer() }
            Task {
                await libraryVM.searchByImageURL(first)
            }
        }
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
