import CoreGraphics
import Foundation
import ImageIO
import VidplayerData
import VidplayerIntelligence
import VidplayerModels
import VidplayerPlatform

public enum HistoryFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case inProgress = "In Progress"

    public var id: String { rawValue }
}

@MainActor
@Observable
public final class LibraryViewModel {
    private let repository: LibraryRepository
    private let preferences: PreferencesStore
    private let indexCoordinator: VisualIndexCoordinator
    private let networkMedia: NetworkMediaService
    private let linkClient: VidplayerLinkClient

    public private(set) var sources: [MediaSource] = [] { didSet { rebuildDerivedListsIfNeeded() } }
    public private(set) var videos: [VideoItem] = [] { didSet { rebuildDerivedListsIfNeeded() } }
    public private(set) var progressMap: [String: PlaybackProgress] = [:] { didSet { rebuildDerivedListsIfNeeded() } }
    public private(set) var playlists: [PlaylistItem] = [] { didSet { rebuildDerivedListsIfNeeded() } }
    public private(set) var smartCollections: [SmartCollection] = []
    public private(set) var searchHistory: [SearchHistoryEntry] = []
    public private(set) var networkStreams: [NetworkStreamEntry] = []
    public private(set) var remoteServers: [RemoteMediaServer] = []
    public private(set) var remoteServerVideos: [VideoItem] = []
    public private(set) var isLoadingRemoteServer = false
    public private(set) var unlockedSourceIds: Set<String> = [] { didSet { rebuildDerivedListsIfNeeded() } }

    public var activeSourceId: String? { didSet { rebuildDerivedListsIfNeeded() } }
    public var viewMode: LibraryViewMode = .all { didSet { rebuildDerivedListsIfNeeded() } }
    public var historyFilter: HistoryFilter = .all { didSet { rebuildDerivedListsIfNeeded() } }
    public var layoutMode: LibraryLayoutMode = .grid
    public var quickFilter: LibraryQuickFilter = .all { didSet { rebuildDerivedListsIfNeeded() } }
    public var sortField: SortField = .createdAt { didSet { rebuildDerivedListsIfNeeded() } }
    public var sortDirection: SortDirection = .descending { didSet { rebuildDerivedListsIfNeeded() } }
    public var selectedFolderPath: String? { didSet { rebuildDerivedListsIfNeeded() } }
    public var selectedPlaylistId: String? { didSet { rebuildDerivedListsIfNeeded() } }
    public var activeSmartCollection: SmartCollection? { didSet { rebuildDerivedListsIfNeeded() } }
    public var quickLookVideo: VideoItem?
    public var pendingTrashVideos: [VideoItem] = []

    public var searchText: String = "" { didSet { rebuildDerivedListsIfNeeded() } }
    public var searchFocusRequestID = UUID()
    public private(set) var activeImageSearchPath: String? { didSet { rebuildDerivedListsIfNeeded() } }
    public private(set) var activeImageSearchLabel: String?
    public private(set) var activeSimilarVideo: VideoItem? { didSet { rebuildDerivedListsIfNeeded() } }
    public private(set) var visualHitsByVideoId: [String: VisualSearchHit] = [:] { didSet { rebuildDerivedListsIfNeeded() } }
    public private(set) var isVisualSearching = false

    // Cached derived lists so scrolling/hovering never re-filters or re-sorts on the main thread
    public private(set) var displayedVideos: [VideoItem] = []
    public private(set) var continueWatchingVideos: [VideoItem] = []
    public private(set) var folders: [FolderEntry] = []
    public private(set) var hasSubfolders = false
    public private(set) var inProgressHistoryCount = 0
    public private(set) var hasAnyWatchHistory = false

    public private(set) var isSyncing = false
    public var inspectorVideo: VideoItem?
    public private(set) var duplicateGroups: [DuplicateGroup] = []
    public private(set) var duplicateScanProgress = DuplicateScanProgress()
    public var duplicateFilterKind: DuplicateMatchKind? = nil
    public var selectedDuplicateIds: Set<String> = []
    public var isScanningDuplicates: Bool { duplicateScanProgress.isScanning }
    public var isSelectionMode = false
    public var selectedVideoIds: Set<String> = []

    public var onToast: ((String) -> Void)?
    public var onSourcesChanged: (([MediaSource]) -> Void)?

    @ObservationIgnored private var textSearchTask: Task<Void, Never>?
    @ObservationIgnored private var historyRecordTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailWarmupTask: Task<Void, Never>?
    @ObservationIgnored private var probeFlushTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightProbeIds: Set<String> = []
    @ObservationIgnored private var pendingProbes: [String: VideoMetadataProbe] = [:]
    @ObservationIgnored private var suppressDerivedRebuild = false

    public init(
        repository: LibraryRepository,
        preferences: PreferencesStore,
        indexCoordinator: VisualIndexCoordinator,
        networkMedia: NetworkMediaService,
        linkClient: VidplayerLinkClient = VidplayerLinkClient()
    ) {
        self.repository = repository
        self.preferences = preferences
        self.indexCoordinator = indexCoordinator
        self.networkMedia = networkMedia
        self.linkClient = linkClient
    }

    public func bootstrap() async {
        let prefs = await preferences.loadPreferences()
        performBatchDerivedUpdate {
            activeSourceId = prefs.activeSourceId
            viewMode = prefs.libraryViewMode
            layoutMode = prefs.libraryLayoutMode
            sortField = prefs.sortField
            sortDirection = prefs.sortDirection
        }
        smartCollections = await preferences.loadSmartCollections()
        searchHistory = await preferences.loadSearchHistory()
        networkStreams = await networkMedia.loadStreams()
        remoteServers = await networkMedia.loadServers()

        await reloadAll()
        if !sources.isEmpty {
            await syncAllSources(silent: true)
        }
    }

    public func reloadAll() async {
        let fetchedSources = await repository.db.fetchSources()
        let fetchedVideos = await repository.db.fetchAllVideos()
        let fetchedProgress = await repository.db.fetchProgressMap()
        let fetchedPlaylists = await repository.db.fetchPlaylists()
        performBatchDerivedUpdate {
            sources = fetchedSources
            if let active = activeSourceId, !fetchedSources.contains(where: { $0.id == active }) {
                activeSourceId = nil
            }
            videos = fetchedVideos
            progressMap = fetchedProgress
            playlists = fetchedPlaylists
        }
        onSourcesChanged?(sources)
        scheduleThumbnailWarmup()
    }

    public func reloadProgressAndVideos() async {
        let fetchedVideos = await repository.db.fetchAllVideos()
        let fetchedProgress = await repository.db.fetchProgressMap()
        performBatchDerivedUpdate {
            videos = fetchedVideos
            progressMap = fetchedProgress
        }
    }

    private func performBatchDerivedUpdate(_ body: () -> Void) {
        let wasSuppressed = suppressDerivedRebuild
        suppressDerivedRebuild = true
        body()
        suppressDerivedRebuild = wasSuppressed
        if !wasSuppressed {
            rebuildDerivedLists()
        }
    }

    private func rebuildDerivedListsIfNeeded() {
        guard !suppressDerivedRebuild else { return }
        rebuildDerivedLists()
    }

    private func rebuildDerivedLists() {
        let locked = lockedSourceIds
        let visibleBySource = videos.filter { video in
            guard !locked.contains(video.sourceId) else { return false }
            if let activeSourceId, video.sourceId != activeSourceId { return false }
            return true
        }

        hasSubfolders = visibleBySource.contains { !$0.folderPath.isEmpty }
        if !hasSubfolders && viewMode == .folders && !isSyncing && !sources.isEmpty {
            suppressDerivedRebuild = true
            viewMode = .all
            selectedFolderPath = nil
            suppressDerivedRebuild = false
            Task {
                _ = await preferences.updatePreferences { $0.libraryViewMode = .all }
            }
        }

        // In-progress videos (for History filter count & quick resume)
        let inProgress = visibleBySource
            .filter { video in
                progressMap[video.id]?.shouldResume == true
            }
            .sorted { a, b in
                let aDate = max(progressMap[a.id]?.updatedAt ?? .distantPast, a.lastViewedAt ?? .distantPast)
                let bDate = max(progressMap[b.id]?.updatedAt ?? .distantPast, b.lastViewedAt ?? .distantPast)
                return aDate > bDate
            }
        inProgressHistoryCount = inProgress.count
        continueWatchingVideos = Array(inProgress.prefix(16))
        hasAnyWatchHistory = visibleBySource.contains { video in
            progressMap[video.id] != nil || video.lastViewedAt != nil
        }

        // Folders overview (only computed when in folders mode at root)
        if viewMode == .folders && selectedFolderPath == nil {
            var grouped: [String: [VideoItem]] = [:]
            for v in visibleBySource {
                let folder = v.folderPath.isEmpty ? "Root" : v.folderPath
                grouped[folder, default: []].append(v)
            }
            folders = grouped.map { path, items in
                let name = URL(fileURLWithPath: path).lastPathComponent
                return FolderEntry(
                    path: path,
                    name: name.isEmpty ? "Root" : name,
                    videoCount: items.count,
                    previewThumbnailPath: items.compactMap(\.thumbnailPath).first
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } else if !folders.isEmpty {
            folders = []
        }

        // Displayed videos (filtered + sorted once per state mutation)
        displayedVideos = computeDisplayedVideos(from: visibleBySource)
    }

    private func computeDisplayedVideos(from visibleBySource: [VideoItem]) -> [VideoItem] {
        var list = applyViewModeAndQuickFilter(to: visibleBySource)

        if activeImageSearchPath != nil || activeSimilarVideo != nil || activeSmartCollection != nil {
            let hits = visualHitsByVideoId
            list = list.filter { hits[$0.id] != nil }
            return list.sorted { (hits[$0.id]?.score ?? 0) > (hits[$1.id]?.score ?? 0) }
        }

        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let queryLower = trimmed.lowercased()
            let hits = visualHitsByVideoId
            let ranked: [(video: VideoItem, textRank: Int, semanticScore: Float)] = list.compactMap { video in
                let textRank = Self.textMatchRank(for: video, queryLower: queryLower)
                let hit = hits[video.id]
                guard textRank > 0 || hit != nil else { return nil }
                return (video, textRank, hit?.score ?? -1)
            }
            return ranked.sorted { a, b in
                // Tier 1 (any text match) ALWAYS strictly precedes Tier 2 (semantic-only)
                let aIsText = a.textRank > 0
                let bIsText = b.textRank > 0
                if aIsText != bIsText { return aIsText }
                if aIsText && a.textRank != b.textRank {
                    return a.textRank > b.textRank
                }
                if a.semanticScore != b.semanticScore {
                    return a.semanticScore > b.semanticScore
                }
                return a.video.title.localizedCaseInsensitiveCompare(b.video.title) == .orderedAscending
            }.map(\.video)
        }

        return viewMode == .history ? list : sortVideos(list)
    }

    private static func textMatchRank(for video: VideoItem, queryLower: String) -> Int {
        let titleLower = video.title.lowercased()
        if titleLower == queryLower || titleLower.hasPrefix(queryLower) {
            return 3
        }
        if titleLower.contains(queryLower) {
            return 2
        }
        if video.fileName.lowercased().contains(queryLower)
            || video.relativePath.lowercased().contains(queryLower)
        {
            return 1
        }
        return 0
    }

    private func applyViewModeAndQuickFilter(to visibleBySource: [VideoItem]) -> [VideoItem] {
        var list = visibleBySource

        switch viewMode {
        case .all, .duplicates:
            break
        case .history:
            list = list
                .filter { video in
                    switch historyFilter {
                    case .all:
                        progressMap[video.id] != nil || video.lastViewedAt != nil
                    case .inProgress:
                        progressMap[video.id]?.shouldResume == true
                    }
                }
                .sorted { a, b in
                    let aDate = max(progressMap[a.id]?.updatedAt ?? .distantPast, a.lastViewedAt ?? .distantPast)
                    let bDate = max(progressMap[b.id]?.updatedAt ?? .distantPast, b.lastViewedAt ?? .distantPast)
                    return aDate > bDate
                }
        case .favorites:
            list = list.filter(\.isFavorite)
        case .folders:
            if let folder = selectedFolderPath {
                list = list.filter { ($0.folderPath.isEmpty ? "Root" : $0.folderPath) == folder }
            }
        case .playlists:
            if let pid = selectedPlaylistId, let pl = playlists.first(where: { $0.id == pid }) {
                let idSet = Set(pl.videoIds)
                let order = Dictionary(uniqueKeysWithValues: pl.videoIds.enumerated().map { ($1, $0) })
                list = list.filter { idSet.contains($0.id) }
                    .sorted { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }
                return list
            }
        }

        switch quickFilter {
        case .all:
            break
        case .unwatched:
            list = list.filter { !(progressMap[$0.id]?.isWatched ?? false) }
        case .watched:
            list = list.filter { progressMap[$0.id]?.isWatched ?? false }
        case .uhd4K:
            list = list.filter { max($0.videoWidth, $0.videoHeight) >= 3800 }
        case .hdr:
            list = list.filter(\.isHDR)
        case .longVideos:
            list = list.filter { $0.durationMs >= 10 * 60 * 1_000 }
        }
        return list
    }

    public var lockedSourceIds: Set<String> {
        Set(sources.filter { $0.isLocked && !unlockedSourceIds.contains($0.id) }.map(\.id))
    }

    public var hasActiveVisualFilter: Bool {
        activeImageSearchPath != nil || activeSimilarVideo != nil || activeSmartCollection != nil
    }

    public var hasActiveSearch: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasActiveVisualFilter
    }

    private func sortVideos(_ list: [VideoItem]) -> [VideoItem] {
        let asc = sortDirection == .ascending
        return list.sorted { a, b in
            let comparison: Bool
            switch sortField {
            case .createdAt:
                comparison = a.createdAt < b.createdAt
            case .title:
                comparison = a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
            case .size:
                comparison = a.sizeBytes < b.sizeBytes
            case .duration:
                comparison = a.durationMs < b.durationMs
            case .lastViewed:
                let ad = a.lastViewedAt ?? .distantPast
                let bd = b.lastViewedAt ?? .distantPast
                comparison = ad < bd
            }
            return asc ? comparison : !comparison
        }
    }

    // MARK: - Navigation & Preferences

    public func selectSource(_ sourceId: String?) {
        performBatchDerivedUpdate {
            activeSourceId = sourceId
            selectedFolderPath = nil
            activeSmartCollection = nil
        }
        Task {
            _ = await preferences.updatePreferences { $0.activeSourceId = sourceId }
        }
        if let sourceId, let src = sources.first(where: { $0.id == sourceId }),
           src.isLocked && !unlockedSourceIds.contains(sourceId)
        {
            Task { await unlockSource(src) }
        }
    }

    public func setViewMode(_ mode: LibraryViewMode) {
        performBatchDerivedUpdate {
            viewMode = mode
            activeSmartCollection = nil
            if mode != .folders { selectedFolderPath = nil }
            if mode != .playlists { selectedPlaylistId = nil }
        }
        Task {
            _ = await preferences.updatePreferences { $0.libraryViewMode = mode }
        }
    }

    public func setLayoutMode(_ mode: LibraryLayoutMode) {
        layoutMode = mode
        Task {
            _ = await preferences.updatePreferences { $0.libraryLayoutMode = mode }
        }
    }

    public func setSortField(_ field: SortField) {
        performBatchDerivedUpdate {
            if sortField == field {
                sortDirection = sortDirection.toggled
            } else {
                sortField = field
                sortDirection = field == .title ? .ascending : .descending
            }
        }
        let f = sortField
        let d = sortDirection
        Task {
            _ = await preferences.updatePreferences {
                $0.sortField = f
                $0.sortDirection = d
            }
        }
    }

    // MARK: - Sources & Vault

    public func addFolder() async {
        guard let picked = FolderPickerBridge.pickFolder() else { return }
        await addFolderURL(picked.url, bookmarkData: picked.bookmarkData, type: picked.sourceType)
    }

    public func addDroppedFolder(_ url: URL) async {
        let inspected = FolderPickerBridge.inspectFolderURL(url)
        await addFolderURL(inspected.url, bookmarkData: inspected.bookmarkData, type: inspected.sourceType)
    }

    private func addFolderURL(_ url: URL, bookmarkData: Data?, type: MediaSourceType) async {
        isSyncing = true
        let (source, added) = await repository.addFolder(
            url: url,
            bookmarkData: bookmarkData,
            type: type
        )
        await reloadAll()
        isSyncing = false
        onToast?("Added \(source.name) (\(source.videoCount) videos)")
        if added > 0 && indexCoordinator.modelState.status == .ready {
            indexCoordinator.startIndexing(forceReindex: false, ignorePowerConstraint: false)
        }
    }

    public func syncSource(_ source: MediaSource) async {
        isSyncing = true
        let added: Int
        if source.type == .vidsServer, let peer = linkClient.peer(forSourceId: source.id) {
            added = await syncRemotePeerSource(source, peer: peer)
        } else {
            added = await repository.syncSource(source)
        }
        await reloadAll()
        isSyncing = false
        onToast?("Synced \(source.name)\(added > 0 ? " (+\(added) new)" : "")")
        if source.type != .vidsServer && added > 0 && indexCoordinator.modelState.status == .ready {
            indexCoordinator.startIndexing(forceReindex: false, ignorePowerConstraint: false)
        }
    }

    public func syncAllSources(silent: Bool = false) async {
        guard !isSyncing else { return }
        isSyncing = true
        var added = await repository.syncAllSources()
        let remoteSources = sources.filter { $0.type == .vidsServer }
        for src in remoteSources {
            if let peer = linkClient.peer(forSourceId: src.id) {
                added += await syncRemotePeerSource(src, peer: peer)
            }
        }
        await reloadAll()
        isSyncing = false
        if !silent {
            onToast?(added > 0 ? "Found \(added) new video\(added == 1 ? "" : "s")" : "Library is up to date")
        }
        if added > 0 && indexCoordinator.modelState.status == .ready {
            indexCoordinator.startIndexing(forceReindex: false, ignorePowerConstraint: false)
        }
    }

    private func syncRemotePeerSource(_ source: MediaSource, peer: VidplayerLinkPeer) async -> Int {
        do {
            let remoteVideos = try await linkClient.fetchVideos(peer: peer)
            let added = await repository.db.replaceVideos(forSourceId: source.id, scanned: remoteVideos)
            // Two-way progress sync for this paired device
            let localProgress = await repository.db.fetchProgressMap()
            let prefix = "\(source.id)_"
            let outgoing: [LinkProgressEntryDTO] = localProgress.values.compactMap { entry in
                guard entry.videoId.hasPrefix(prefix) else { return nil }
                return LinkProgressEntryDTO(
                    videoId: String(entry.videoId.dropFirst(prefix.count)),
                    positionMs: entry.positionMs,
                    durationMs: entry.durationMs,
                    updatedAtMs: Int64(entry.updatedAt.timeIntervalSince1970 * 1_000)
                )
            }
            let merged = await linkClient.syncProgress(peer: peer, localEntries: outgoing)
            for item in merged {
                let localId = "\(source.id)_\(item.videoId)"
                let curMs = Int64((localProgress[localId]?.updatedAt.timeIntervalSince1970 ?? 0) * 1_000)
                if item.updatedAtMs > curMs {
                    await repository.db.saveProgress(videoId: localId, positionMs: item.positionMs, durationMs: item.durationMs)
                }
            }
            return added
        } catch {
            var offline = source
            offline.isAvailable = false
            await repository.db.upsertSource(offline)
            return 0
        }
    }

    public func deleteSource(_ source: MediaSource) async {
        if source.type == .vidsServer {
            linkClient.removePeer(sourceId: source.id)
        }
        await repository.db.deleteSource(id: source.id)
        unlockedSourceIds.remove(source.id)
        if activeSourceId == source.id { activeSourceId = nil }
        await reloadAll()
        let remainingIds = Set(videos.map(\.id))
        await indexCoordinator.vectorStore.pruneDeleted(validVideoIds: remainingIds)
        await indexCoordinator.refreshState()
        onToast?("Removed \(source.name)")
    }

    public func toggleSourceLock(_ source: MediaSource) async {
        let authenticated = await TouchIDVault.authenticate(
            reason: source.isLocked ? "Unlock \(source.name) in Vidplayer" : "Lock \(source.name) with Touch ID Vault"
        )
        guard authenticated else { return }
        let newLocked = !source.isLocked
        await repository.db.setSourceLocked(id: source.id, locked: newLocked)
        if newLocked {
            unlockedSourceIds.remove(source.id)
        } else {
            unlockedSourceIds.insert(source.id)
        }
        await reloadAll()
        onToast?(newLocked ? "\(source.name) locked in Vault" : "\(source.name) unlocked")
    }

    public func unlockSource(_ source: MediaSource) async {
        let ok = await TouchIDVault.authenticate(reason: "Unlock \(source.name) in Vidplayer")
        if ok {
            unlockedSourceIds.insert(source.id)
            onToast?("Unlocked \(source.name)")
        }
    }

    // MARK: - Search (Text, Image, Similar Video, Smart Collections & History)

    public func updateSearchText(_ value: String) {
        textSearchTask?.cancel()
        historyRecordTask?.cancel()

        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        performBatchDerivedUpdate {
            searchText = value
            activeImageSearchPath = nil
            activeImageSearchLabel = nil
            activeSimilarVideo = nil
            activeSmartCollection = nil
            if trimmed.count < 2 {
                visualHitsByVideoId = [:]
            }
        }

        guard trimmed.count >= 2 else {
            isVisualSearching = false
            return
        }

        let activePeer = activeSourceId.flatMap { linkClient.peer(forSourceId: $0) }
        if activePeer != nil || indexCoordinator.modelState.status == .ready {
            isVisualSearching = true
            let sourceFilter = activeSourceId
            let locked = lockedSourceIds
            textSearchTask = Task {
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled else { return }
                let hits: [VisualSearchHit]
                if let activePeer {
                    hits = await linkClient.searchText(peer: activePeer, query: trimmed)
                } else {
                    hits = await indexCoordinator.searchByText(
                        query: trimmed,
                        activeSourceId: sourceFilter,
                        lockedSourceIds: locked
                    )
                }
                guard !Task.isCancelled else { return }
                visualHitsByVideoId = Dictionary(uniqueKeysWithValues: hits.map { ($0.videoId, $0) })
                isVisualSearching = false
            }
        }

        historyRecordTask = Task {
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            let entry = SearchHistoryEntry(kind: .text, label: trimmed, queryText: trimmed)
            searchHistory = await preferences.recordSearchHistory(entry)
        }
    }

    public func clearSearch(refocus: Bool = true) {
        textSearchTask?.cancel()
        historyRecordTask?.cancel()
        performBatchDerivedUpdate {
            searchText = ""
            activeImageSearchPath = nil
            activeImageSearchLabel = nil
            activeSimilarVideo = nil
            activeSmartCollection = nil
            visualHitsByVideoId = [:]
        }
        isVisualSearching = false
        if refocus {
            searchFocusRequestID = UUID()
        }
    }

    public func pickAndSearchByImage() {
        guard let url = FolderPickerBridge.pickImageURL() else { return }
        Task { await searchByImageURL(url) }
    }

    public func searchByImageURL(_ url: URL) async {
        let activePeer = activeSourceId.flatMap { linkClient.peer(forSourceId: $0) }
        guard activePeer != nil || indexCoordinator.modelState.status == .ready else {
            onToast?("Enable AI Search in AI Hub to search by image")
            return
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else {
            onToast?("Could not decode image")
            return
        }
        await searchByCGImage(cg, label: url.lastPathComponent)
    }

    public func searchByCGImage(_ cgImage: CGImage, label: String) async {
        let activePeer = activeSourceId.flatMap { linkClient.peer(forSourceId: $0) }
        guard activePeer != nil || indexCoordinator.modelState.status == .ready else {
            onToast?("Enable AI Search in AI Hub to search by image")
            return
        }
        textSearchTask?.cancel()
        searchText = ""
        activeSimilarVideo = nil
        activeSmartCollection = nil
        activeImageSearchLabel = label
        let persistedPath = await preferences.persistHistoryImage(cgImage)
        activeImageSearchPath = persistedPath
        isVisualSearching = true

        if let persistedPath {
            let entry = SearchHistoryEntry(kind: .image, label: label, imagePath: persistedPath)
            searchHistory = await preferences.recordSearchHistory(entry)
        }

        let hits: [VisualSearchHit]
        if let activePeer {
            hits = await linkClient.searchByImage(peer: activePeer, cgImage: cgImage)
        } else {
            hits = await indexCoordinator.searchByImage(
                cgImage: cgImage,
                activeSourceId: activeSourceId,
                lockedSourceIds: lockedSourceIds
            )
        }
        visualHitsByVideoId = Dictionary(uniqueKeysWithValues: hits.map { ($0.videoId, $0) })
        isVisualSearching = false
        if hits.isEmpty {
            onToast?("No matching scenes found yet — make sure videos are indexed")
        }
    }

    public func searchSimilarToVideo(_ video: VideoItem) async {
        let remotePeer = linkClient.peer(forSourceId: video.sourceId)
        guard remotePeer != nil || indexCoordinator.modelState.status == .ready else {
            onToast?("Enable AI Search in AI Hub to find similar scenes")
            return
        }
        textSearchTask?.cancel()
        searchText = ""
        activeImageSearchPath = nil
        activeImageSearchLabel = nil
        activeSmartCollection = nil
        activeSimilarVideo = video
        isVisualSearching = true

        let entry = SearchHistoryEntry(
            kind: .video,
            label: video.title,
            imagePath: video.thumbnailPath,
            videoId: video.id
        )
        searchHistory = await preferences.recordSearchHistory(entry)

        let hits: [VisualSearchHit]
        if let remotePeer {
            hits = await linkClient.searchSimilar(peer: remotePeer, localVideoId: video.id)
        } else {
            hits = await indexCoordinator.searchSimilarToVideo(
                video,
                activeSourceId: activeSourceId,
                lockedSourceIds: lockedSourceIds
            )
        }
        visualHitsByVideoId = Dictionary(uniqueKeysWithValues: hits.map { ($0.videoId, $0) })
        isVisualSearching = false
    }

    public func replaySearchHistory(_ entry: SearchHistoryEntry) {
        switch entry.kind {
        case .text:
            if let q = entry.queryText {
                updateSearchText(q)
            }
        case .image:
            if let path = entry.imagePath, FileManager.default.fileExists(atPath: path) {
                Task { await searchByImageURL(URL(fileURLWithPath: path)) }
            }
        case .video:
            if let vid = entry.videoId, let video = videos.first(where: { $0.id == vid }) {
                Task { await searchSimilarToVideo(video) }
            }
        }
    }

    public func removeSearchHistory(_ entry: SearchHistoryEntry) {
        Task {
            searchHistory = await preferences.removeSearchHistoryEntry(id: entry.id)
        }
    }

    public func clearSearchHistory() {
        Task {
            searchHistory = await preferences.clearSearchHistory()
            onToast?("Search history cleared")
        }
    }

    public func clearWatchHistory() {
        Task {
            await repository.db.clearWatchHistory()
            historyFilter = .all
            await reloadProgressAndVideos()
            onToast?("Watch history cleared")
        }
    }

    public func clearAllHistory() {
        Task {
            await repository.db.clearWatchHistory()
            searchHistory = await preferences.clearSearchHistory()
            historyFilter = .all
            await reloadProgressAndVideos()
            onToast?("Watch and search history cleared")
        }
    }

    public func saveCurrentSearchAsSmartCollection(name: String) {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        Task {
            smartCollections = await preferences.addSmartCollection(name: name, queryText: query)
            onToast?("Saved Smart Collection “\(name.isEmpty ? query : name)”")
        }
    }

    public func activateSmartCollection(_ collection: SmartCollection) {
        guard indexCoordinator.modelState.status == .ready else {
            onToast?("Enable AI Search in AI Hub to use Smart Collections")
            return
        }
        textSearchTask?.cancel()
        searchText = ""
        activeImageSearchPath = nil
        activeSimilarVideo = nil
        activeSmartCollection = collection
        isVisualSearching = true

        Task {
            let hits = await indexCoordinator.searchByText(
                query: collection.queryText,
                activeSourceId: activeSourceId,
                lockedSourceIds: lockedSourceIds
            )
            visualHitsByVideoId = Dictionary(uniqueKeysWithValues: hits.map { ($0.videoId, $0) })
            isVisualSearching = false
        }
    }

    public func deleteSmartCollection(_ collection: SmartCollection) {
        if activeSmartCollection?.id == collection.id {
            clearSearch(refocus: false)
        }
        Task {
            smartCollections = await preferences.deleteSmartCollection(id: collection.id)
        }
    }

    // MARK: - Favorites, Playlists, Duplicates & Thumbnails

    public func toggleFavorite(_ video: VideoItem) {
        Task {
            _ = await repository.db.toggleFavorite(videoId: video.id)
            videos = await repository.db.fetchAllVideos()
        }
    }

    public func createPlaylist(name: String, initialVideoId: String? = nil) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        Task {
            _ = await repository.db.createPlaylist(name: clean, initialVideoId: initialVideoId)
            playlists = await repository.db.fetchPlaylists()
            onToast?("Created playlist “\(clean)”")
        }
    }

    public func addVideo(_ video: VideoItem, toPlaylist playlist: PlaylistItem) {
        Task {
            await repository.db.addVideoToPlaylist(playlistId: playlist.id, videoId: video.id)
            playlists = await repository.db.fetchPlaylists()
            onToast?("Added to \(playlist.name)")
        }
    }

    public func deletePlaylist(_ playlist: PlaylistItem) {
        if selectedPlaylistId == playlist.id { selectedPlaylistId = nil }
        Task {
            await repository.db.deletePlaylist(id: playlist.id)
            playlists = await repository.db.fetchPlaylists()
        }
    }

    public var filteredDuplicateGroups: [DuplicateGroup] {
        guard let kind = duplicateFilterKind else { return duplicateGroups }
        return duplicateGroups.filter { $0.kind == kind }
    }

    public var totalReclaimableBytes: Int64 {
        duplicateGroups.reduce(0) { $0 + $1.reclaimableBytes }
    }

    public var selectedDuplicatesBytes: Int64 {
        let byId = Dictionary(uniqueKeysWithValues: videos.map { ($0.id, $0) })
        return selectedDuplicateIds.reduce(0) { $0 + max(0, byId[$1]?.sizeBytes ?? 0) }
    }

    public func scanDuplicates() {
        let locked = lockedSourceIds
        let snapshot = videos.filter { !locked.contains($0.sourceId) }
        duplicateScanProgress = DuplicateScanProgress(
            isScanning: true,
            stageLabel: "Scanning for exact duplicate files…",
            processed: 0,
            total: snapshot.count
        )
        DockProgressController.shared.update(taskId: "duplicate_scan", progress: nil, active: true)
        Task { [weak self] in
            guard let self else { return }
            let groups = await indexCoordinator.findPerceptualDuplicates(videos: snapshot) { [weak self] progress in
                Task { @MainActor in
                    self?.duplicateScanProgress = progress
                    if progress.isScanning {
                        let frac: Double? = progress.total > 0 ? Double(progress.processed) / Double(progress.total) : nil
                        DockProgressController.shared.update(taskId: "duplicate_scan", progress: frac, active: true)
                    } else {
                        DockProgressController.shared.clear(taskId: "duplicate_scan")
                    }
                }
            }
            duplicateGroups = groups
            duplicateScanProgress = DuplicateScanProgress(isScanning: false, stageLabel: "Done", processed: snapshot.count, total: snapshot.count)
            DockProgressController.shared.clear(taskId: "duplicate_scan")
            // Pre-select ONLY 100% SHA-256 exact duplicate extras by default for safety
            var autoSelected: Set<String> = []
            for group in groups where group.kind == .exactHash {
                for v in group.videos where v.id != group.recommendedKeeperId {
                    autoSelected.insert(v.id)
                }
            }
            selectedDuplicateIds = autoSelected
        }
    }

    public func selectAllExactDuplicates() {
        var next = selectedDuplicateIds
        for group in duplicateGroups where group.kind == .exactHash {
            for v in group.videos where v.id != group.recommendedKeeperId {
                next.insert(v.id)
            }
        }
        selectedDuplicateIds = next
    }

    public func toggleDuplicateSelection(_ videoId: String) {
        if selectedDuplicateIds.contains(videoId) {
            selectedDuplicateIds.remove(videoId)
        } else {
            selectedDuplicateIds.insert(videoId)
        }
    }

    public func requestTrashSelectedDuplicates() {
        let ids = selectedDuplicateIds
        guard !ids.isEmpty else { return }
        pendingTrashVideos = videos.filter { ids.contains($0.id) }
    }

    public func toggleSelectionMode() {
        isSelectionMode.toggle()
        if !isSelectionMode {
            selectedVideoIds.removeAll()
        }
    }

    public func toggleSelect(videoId: String) {
        if selectedVideoIds.contains(videoId) {
            selectedVideoIds.remove(videoId)
        } else {
            selectedVideoIds.insert(videoId)
        }
    }

    public func selectAllDisplayed() {
        isSelectionMode = true
        selectedVideoIds = Set(displayedVideos.map(\.id))
    }

    public func batchToggleFavorite() {
        let ids = Array(selectedVideoIds)
        guard !ids.isEmpty else { return }
        Task {
            for id in ids {
                _ = await repository.db.toggleFavorite(videoId: id)
            }
            videos = await repository.db.fetchAllVideos()
            onToast?("Updated favorites for \(ids.count) video\(ids.count == 1 ? "" : "s")")
            isSelectionMode = false
            selectedVideoIds.removeAll()
        }
    }

    public func batchAddToPlaylist(_ playlist: PlaylistItem) {
        let ids = Array(selectedVideoIds)
        guard !ids.isEmpty else { return }
        Task {
            for id in ids {
                await repository.db.addVideoToPlaylist(playlistId: playlist.id, videoId: id)
            }
            playlists = await repository.db.fetchPlaylists()
            onToast?("Added \(ids.count) video\(ids.count == 1 ? "" : "s") to \(playlist.name)")
            isSelectionMode = false
            selectedVideoIds.removeAll()
        }
    }

    public func confirmTrashPendingVideos() {
        let targets = pendingTrashVideos
        pendingTrashVideos = []
        guard !targets.isEmpty else { return }
        Task {
            var trashedCount = 0
            for v in targets {
                if let url = v.url, url.isFileURL, FileTrashBridge.moveToTrash(url: url) {
                    trashedCount += 1
                }
            }
            if trashedCount > 0 {
                await syncAllSources(silent: true)
                let validIds = Set(videos.map(\.id))
                await indexCoordinator.vectorStore.pruneDeleted(validVideoIds: validIds)
                await indexCoordinator.refreshState()
                isSelectionMode = false
                selectedVideoIds.removeAll()
                selectedDuplicateIds.subtract(targets.map(\.id))
                if !duplicateGroups.isEmpty {
                    scanDuplicates()
                }
                onToast?("Moved \(trashedCount) video\(trashedCount == 1 ? "" : "s") to Trash")
            } else {
                onToast?("Could not move selected file(s) to Trash")
            }
        }
    }

    public func recordNetworkStream(title: String, urlString: String) async {
        networkStreams = await networkMedia.saveStream(title: title, urlString: urlString)
    }

    public func deleteNetworkStream(_ entry: NetworkStreamEntry) {
        Task {
            networkStreams = await networkMedia.deleteStream(id: entry.id)
        }
    }

    public func addRemoteServer(_ server: RemoteMediaServer) {
        Task {
            remoteServers = await networkMedia.addServer(server)
            await loadRemoteServerVideos(server)
        }
    }

    public func deleteRemoteServer(_ server: RemoteMediaServer) {
        Task {
            remoteServers = await networkMedia.deleteServer(id: server.id)
        }
    }

    public func loadRemoteServerVideos(_ server: RemoteMediaServer) async {
        isLoadingRemoteServer = true
        do {
            remoteServerVideos = try await networkMedia.fetchVideos(from: server)
            onToast?("Loaded \(remoteServerVideos.count) items from \(server.name)")
        } catch {
            onToast?("Server error: \(error.localizedDescription)")
        }
        isLoadingRemoteServer = false
    }

    public func ensureThumbnailIfNeeded(for video: VideoItem) {
        guard !video.urlString.hasPrefix("http://") && !video.urlString.hasPrefix("https://") else { return }
        guard video.thumbnailPath == nil || video.durationMs == 0 || video.videoWidth == 0 else { return }
        guard inFlightProbeIds.insert(video.id).inserted else { return }
        Task { [weak self, repository] in
            let probe = await repository.ensureThumbnail(for: video)
            self?.enqueueProbe(probe, for: video.id)
        }
    }

    private func enqueueProbe(_ probe: VideoMetadataProbe, for videoId: String) {
        inFlightProbeIds.remove(videoId)
        guard probe.thumbnailPath != nil || (probe.durationMs ?? 0) > 0 || (probe.width ?? 0) > 0 || probe.codec != nil else {
            return
        }
        pendingProbes[videoId] = probe
        if pendingProbes.count >= 16 {
            flushPendingProbes()
        } else if probeFlushTask == nil {
            probeFlushTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(240))
                self?.flushPendingProbes()
            }
        }
    }

    private func flushPendingProbes() {
        probeFlushTask?.cancel()
        probeFlushTask = nil
        guard !pendingProbes.isEmpty else { return }
        let batch = pendingProbes
        pendingProbes.removeAll(keepingCapacity: true)

        var updated = videos
        var changed = false
        for idx in updated.indices {
            let id = updated[idx].id
            guard let probe = batch[id] else { continue }
            var item = updated[idx]
            if let thumb = probe.thumbnailPath, item.thumbnailPath != thumb {
                item.thumbnailPath = thumb
                changed = true
            }
            if let dur = probe.durationMs, dur > 0, item.durationMs != dur {
                item.durationMs = dur
                changed = true
            }
            if let w = probe.width, w > 0, item.videoWidth != w {
                item.videoWidth = w
                changed = true
            }
            if let h = probe.height, h > 0, item.videoHeight != h {
                item.videoHeight = h
                changed = true
            }
            if let c = probe.codec, item.videoCodec != c {
                item.videoCodec = c
                changed = true
            }
            if let hdr = probe.isHDR, item.isHDR != hdr {
                item.isHDR = hdr
                changed = true
            }
            updated[idx] = item
        }
        if changed {
            videos = updated
        }
    }

    private func scheduleThumbnailWarmup() {
        thumbnailWarmupTask?.cancel()
        let missing = videos.filter {
            !$0.urlString.hasPrefix("http://") && !$0.urlString.hasPrefix("https://")
                && ($0.thumbnailPath == nil || $0.durationMs == 0 || $0.videoWidth == 0)
                && !inFlightProbeIds.contains($0.id)
        }
        guard !missing.isEmpty else { return }

        thumbnailWarmupTask = Task { [weak self, repository] in
            await withTaskGroup(of: (String, VideoMetadataProbe).self) { group in
                let maxConcurrent = 3
                var iterator = missing.makeIterator()
                for _ in 0 ..< maxConcurrent {
                    if let next = iterator.next() {
                        self?.inFlightProbeIds.insert(next.id)
                        group.addTask {
                            let res = await repository.ensureThumbnail(for: next)
                            return (next.id, res)
                        }
                    }
                }
                while let (videoId, probe) = await group.next() {
                    if Task.isCancelled { break }
                    self?.enqueueProbe(probe, for: videoId)
                    if let next = iterator.next() {
                        self?.inFlightProbeIds.insert(next.id)
                        group.addTask {
                            let res = await repository.ensureThumbnail(for: next)
                            return (next.id, res)
                        }
                    }
                }
            }
            self?.flushPendingProbes()
        }
    }
}
