import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import VidplayerData
import VidplayerModels
import VidplayerPlatform

@MainActor
@Observable
public final class VisualIndexCoordinator {
    public let engine: ClipstralEngine
    public let vectorStore: VectorIndexActor
    private let repository: LibraryRepository
    private let preferences: PreferencesStore

    public private(set) var modelState = ClipstralModelState()
    public private(set) var indexProgress = VisualIndexProgress()
    public var isMainPlayerActive = false
    public var isInteractiveSearchActive = false

    private var downloadTask: Task<Void, Never>?
    private var indexTask: Task<Void, Never>?

    public init(
        engine: ClipstralEngine = ClipstralEngine(),
        vectorStore: VectorIndexActor = VectorIndexActor(),
        repository: LibraryRepository,
        preferences: PreferencesStore
    ) {
        self.engine = engine
        self.vectorStore = vectorStore
        self.repository = repository
        self.preferences = preferences
        Task { await refreshState() }
    }

    public func refreshState() async {
        let prefs = await preferences.loadPreferences()
        let ready = await engine.isVariantReady(prefs.clipstralVariantID)
        let aneReady = await engine.isANEVisionReady()
        let stats = await vectorStore.stats()
        let total = await repository.db.fetchAllVideos().count

        if downloadTask == nil {
            modelState = ClipstralModelState(
                status: ready ? .ready : .notDownloaded,
                variantID: prefs.clipstralVariantID,
                aneVisionInstalled: aneReady,
                downloadedBytes: ready ? 1_638_000_000 : 0,
                totalBytes: prefs.clipstralVariantID == "gpu-fp16" ? 2_606_000_000 : 1_638_000_000
            )
        }
        indexProgress.indexedVideos = min(stats.indexedVideos, total)
        indexProgress.totalVideos = total
        indexProgress.totalEmbeddings = stats.totalEmbeddings
    }

    public func downloadModelAndIndex(variantID: String? = nil, includeANEVision: Bool = false) {
        downloadTask?.cancel()
        downloadTask = Task { [weak self] in
            guard let self else { return }
            let prefs = await preferences.loadPreferences()
            let chosenVariant = variantID ?? prefs.clipstralVariantID
            modelState = ClipstralModelState(
                status: .downloading,
                variantID: chosenVariant,
                aneVisionInstalled: includeANEVision,
                downloadedBytes: 0,
                totalBytes: chosenVariant == "gpu-fp16" ? 2_606_000_000 : 1_638_000_000
            )
            do {
                try await engine.downloadVariant(
                    variantID: chosenVariant,
                    includeANEVision: includeANEVision
                ) { [weak self] done, total, asset in
                    Task { @MainActor in
                        self?.modelState.downloadedBytes = done
                        self?.modelState.totalBytes = total
                        self?.modelState.activeAssetName = asset
                    }
                }
                _ = await preferences.updatePreferences {
                    $0.clipstralVariantID = chosenVariant
                    if includeANEVision { $0.preferNeuralEngineVision = true }
                }
                downloadTask = nil
                await refreshState()
                startIndexing(forceReindex: false, ignorePowerConstraint: true)
            } catch is CancellationError {
                downloadTask = nil
                await refreshState()
            } catch {
                downloadTask = nil
                modelState.status = .failed
                modelState.errorMessage = error.localizedDescription
            }
        }
    }

    public func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        Task { await refreshState() }
    }

    public func deleteModelAndIndex() {
        downloadTask?.cancel()
        indexTask?.cancel()
        downloadTask = nil
        indexTask = nil
        Task {
            await engine.deleteAllModels()
            await vectorStore.clear()
            await refreshState()
        }
    }

    public func startIndexing(forceReindex: Bool = false, ignorePowerConstraint: Bool = false) {
        if forceReindex { indexTask?.cancel() }
        guard indexTask == nil || indexTask?.isCancelled == true else { return }

        indexTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.indexProgress.isRunning = false
                self.indexProgress.currentVideoTitle = nil
                self.indexProgress.pausedForPlayback = false
                self.indexProgress.thermalThrottled = false
                self.indexTask = nil
            }
            let prefs = await preferences.loadPreferences()
            guard await engine.isVariantReady(prefs.clipstralVariantID) else { return }
            if forceReindex { await vectorStore.clear() }

            let allVideos = await repository.db.fetchAllVideos()
            guard !allVideos.isEmpty else {
                await refreshState()
                return
            }

            await vectorStore.pruneDeleted(validVideoIds: Set(allVideos.map(\.id)))
            let passLevels = forceReindex ? [:] : await vectorStore.passLevelByVideoId()
            let stage1Pending = allVideos.filter { (passLevels[$0.id] ?? 0) < VectorIndexActor.passFast }
            let stage2Pending = allVideos.filter { (passLevels[$0.id] ?? 0) < VectorIndexActor.passDeep }

            indexProgress.isRunning = true
            indexProgress.totalVideos = allVideos.count
            indexProgress.lastError = nil

            do {
                // Stage 1: Fast Thumbnail + Title/Folder Metadata Pass
                if !stage1Pending.isEmpty {
                    indexProgress.stageLabel = "Fast pass (thumbnails & titles)"
                    for video in stage1Pending {
                        try Task.checkCancellation()
                        await waitForResources(title: video.title)
                        indexProgress.currentVideoTitle = video.title

                        var entries: [(Int64, VectorKind, [Float])] = []
                        let metaPrompt = video.folderPath.isEmpty
                            ? video.title
                            : "\(video.title) (\(video.folderPath))"
                        if let titleVec = try? await engine.embedText(
                            metaPrompt,
                            variantID: prefs.clipstralVariantID,
                            preferANE: prefs.preferNeuralEngineVision
                        ) {
                            entries.append((-1, .titleMetadata, titleVec))
                        }

                        let thumbPath: String? = if let existing = video.thumbnailPath {
                            existing
                        } else {
                            await repository.ensureThumbnail(for: video).thumbnailPath
                        }
                        if let thumbPath, let cg = loadCGImage(path: thumbPath),
                           let imgVec = try? await engine.embedImage(
                               cg,
                               size: 336,
                               variantID: prefs.clipstralVariantID,
                               preferANE: prefs.preferNeuralEngineVision
                           )
                        {
                            entries.append((0, .thumbnail, imgVec))
                        }

                        if !entries.isEmpty {
                            await vectorStore.upsert(
                                videoId: video.id,
                                sourceId: video.sourceId,
                                passLevel: VectorIndexActor.passFast,
                                entries: entries
                            )
                        }
                        await updateCounts(total: allVideos.count)
                    }
                }

                // Stage 2: Deep Multi-Frame Scenes + Spatio-Temporal Video Clip Pass
                let allowStage2 = ignorePowerConstraint || !prefs.indexStage2PluggedInOnly || PowerThermalMonitor.isPluggedIn
                if allowStage2 && !stage2Pending.isEmpty {
                    indexProgress.stageLabel = "Deep scenes & video clips"
                    for video in stage2Pending {
                        try Task.checkCancellation()
                        await waitForResources(title: video.title)
                        indexProgress.currentVideoTitle = video.title

                        var entries: [(Int64, VectorKind, [Float])] = []
                        let metaPrompt = video.folderPath.isEmpty
                            ? video.title
                            : "\(video.title) (\(video.folderPath))"
                        if let titleVec = try? await engine.embedText(
                            metaPrompt,
                            variantID: prefs.clipstralVariantID,
                            preferANE: prefs.preferNeuralEngineVision
                        ) {
                            entries.append((-1, .titleMetadata, titleVec))
                        }

                        if let videoURL = video.url {
                            let sampledFrames = await Self.extractUniformKeyframes(
                                url: videoURL,
                                maxCount: prefs.indexDensity.maxFramesPerVideo
                            )
                            var lastAccepted: [Float]?
                            for (tsMs, cg) in sampledFrames {
                                try Task.checkCancellation()
                                await waitForResources(title: video.title)
                                if let vec = try? await engine.embedImage(
                                    cg,
                                    size: 336,
                                    variantID: prefs.clipstralVariantID,
                                    preferANE: prefs.preferNeuralEngineVision
                                ) {
                                    if let prev = lastAccepted, VectorIndexActor.cosine(prev, vec) > 0.94 {
                                        continue
                                    }
                                    lastAccepted = vec
                                    entries.append((tsMs, .deepSceneFrame, vec))
                                }
                            }

                            // Clipstral native 16-frame spatio-temporal clip embedding
                            if let clipVec = try? await engine.embedVideoClip(
                                url: videoURL,
                                frameCount: 16,
                                size: 224,
                                variantID: prefs.clipstralVariantID,
                                preferANE: prefs.preferNeuralEngineVision
                            ) {
                                entries.append((0, .temporalClip, clipVec))
                            }
                        }

                        if !entries.isEmpty {
                            await vectorStore.upsert(
                                videoId: video.id,
                                sourceId: video.sourceId,
                                passLevel: VectorIndexActor.passDeep,
                                entries: entries
                            )
                        }
                        await updateCounts(total: allVideos.count)
                        if PowerThermalMonitor.isModerateThermal {
                            try? await Task.sleep(for: .milliseconds(450))
                        }
                    }
                }
            } catch is CancellationError {
                // Clean user pause
            } catch {
                indexProgress.lastError = error.localizedDescription
            }
            await refreshState()
        }
    }

    public func pauseIndexing() {
        indexTask?.cancel()
        indexTask = nil
    }

    public func searchByText(
        query: String,
        activeSourceId: String?,
        lockedSourceIds: Set<String>
    ) async -> [VisualSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, modelState.status == .ready else { return [] }
        isInteractiveSearchActive = true
        defer { isInteractiveSearchActive = false }
        let prefs = await preferences.loadPreferences()
        guard let vec = try? await engine.embedText(
            trimmed,
            variantID: prefs.clipstralVariantID,
            preferANE: prefs.preferNeuralEngineVision
        ) else { return [] }
        return await vectorStore.search(
            queryVector: vec,
            activeSourceId: activeSourceId,
            lockedSourceIds: lockedSourceIds,
            minScore: 0.22
        )
    }

    public func searchWithinVideo(videoId: String, query: String) async -> [VisualSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, modelState.status == .ready else { return [] }
        isInteractiveSearchActive = true
        defer { isInteractiveSearchActive = false }
        let prefs = await preferences.loadPreferences()
        guard let vec = try? await engine.embedText(
            trimmed,
            variantID: prefs.clipstralVariantID,
            preferANE: prefs.preferNeuralEngineVision
        ) else { return [] }
        return await vectorStore.searchWithinVideo(videoId: videoId, queryVector: vec, minScore: 0.20, limit: 20)
    }

    public func searchByImage(
        cgImage: CGImage,
        activeSourceId: String?,
        lockedSourceIds: Set<String>,
        excludeVideoId: String? = nil
    ) async -> [VisualSearchHit] {
        guard modelState.status == .ready else { return [] }
        isInteractiveSearchActive = true
        defer { isInteractiveSearchActive = false }
        let prefs = await preferences.loadPreferences()
        guard let vec = try? await engine.embedImage(
            cgImage,
            size: 448,
            variantID: prefs.clipstralVariantID,
            preferANE: prefs.preferNeuralEngineVision
        ) else { return [] }
        return await vectorStore.search(
            queryVector: vec,
            activeSourceId: activeSourceId,
            lockedSourceIds: lockedSourceIds,
            excludeVideoId: excludeVideoId,
            minScore: 0.26
        )
    }

    public func searchByImageURL(
        _ url: URL,
        activeSourceId: String?,
        lockedSourceIds: Set<String>
    ) async -> [VisualSearchHit] {
        guard let cg = loadCGImage(path: url.path) else { return [] }
        return await searchByImage(cgImage: cg, activeSourceId: activeSourceId, lockedSourceIds: lockedSourceIds)
    }

    public func searchSimilarToVideo(
        _ video: VideoItem,
        activeSourceId: String?,
        lockedSourceIds: Set<String>
    ) async -> [VisualSearchHit] {
        guard modelState.status == .ready else { return [] }
        if let stored = await vectorStore.representativeVector(for: video.id) {
            return await vectorStore.search(
                queryVector: stored,
                activeSourceId: activeSourceId,
                lockedSourceIds: lockedSourceIds,
                excludeVideoId: video.id,
                minScore: 0.28
            )
        }
        if let thumb = video.thumbnailPath, let cg = loadCGImage(path: thumb) {
            return await searchByImage(
                cgImage: cg,
                activeSourceId: activeSourceId,
                lockedSourceIds: lockedSourceIds,
                excludeVideoId: video.id
            )
        }
        return []
    }

    public func extractSceneChapters(videoId: String, durationMs: Int64) async -> [ChapterMarker] {
        await vectorStore.extractVisualSceneChapters(videoId: videoId, durationMs: durationMs)
    }

    public func findPerceptualDuplicates(videos: [VideoItem]) async -> [DuplicateGroup] {
        let byId = Dictionary(uniqueKeysWithValues: videos.map { ($0.id, $0) })
        let groups = await vectorStore.findPerceptualDuplicates(validVideoIds: Set(byId.keys), minSimilarity: 0.96)
        return groups.compactMap { ids, sim in
            let items = ids.compactMap { byId[$0] }.sorted { $0.sizeBytes > $1.sizeBytes }
            guard items.count >= 2 else { return nil }
            let exact = Set(items.map(\.sizeBytes)).count == 1
            return DuplicateGroup(videos: items, similarity: sim, isExactByteMatch: exact)
        }
    }

    private func waitForResources(title: String) async {
        while isMainPlayerActive || isInteractiveSearchActive || PowerThermalMonitor.isSevereThermal {
            indexProgress.pausedForPlayback = isMainPlayerActive
            indexProgress.thermalThrottled = PowerThermalMonitor.isSevereThermal
            indexProgress.currentVideoTitle = title
            try? await Task.sleep(for: .milliseconds(PowerThermalMonitor.isSevereThermal ? 3_500 : 350))
            if Task.isCancelled { break }
        }
        indexProgress.pausedForPlayback = false
        indexProgress.thermalThrottled = false
    }

    private func updateCounts(total: Int) async {
        let stats = await vectorStore.stats()
        indexProgress.indexedVideos = min(stats.indexedVideos, total)
        indexProgress.totalVideos = total
        indexProgress.totalEmbeddings = stats.totalEmbeddings
    }

    private func loadCGImage(path: String) -> CGImage? {
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private static func extractUniformKeyframes(url: URL, maxCount: Int) async -> [(Int64, CGImage)] {
        let asset = AVURLAsset(url: url)
        guard let dur = try? await asset.load(.duration), dur.isNumeric && dur.seconds.isFinite && dur.seconds > 0.5 else {
            return []
        }
        let totalSecs = dur.seconds
        let count = max(2, min(maxCount, Int(ceil(totalSecs / 8.0))))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let tol = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tol
        generator.requestedTimeToleranceAfter = tol

        var results: [(Int64, CGImage)] = []
        for i in 0 ..< count {
            let frac = Double(i + 1) / Double(count + 1)
            let sec = totalSecs * frac
            let t = CMTime(seconds: sec, preferredTimescale: 600)
            if let cg = try? await generator.image(at: t).image {
                results.append((Int64(sec * 1_000), cg))
            }
        }
        return results
    }
}
