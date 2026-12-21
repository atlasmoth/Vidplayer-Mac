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
    public let duplicateFinder: DuplicateFinderService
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
        self.duplicateFinder = DuplicateFinderService(vectorStore: vectorStore)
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
                // Stage 1: Batched Fast Thumbnail + Title/Folder Metadata Pass
                if !stage1Pending.isEmpty {
                    indexProgress.stageLabel = "Fast pass (thumbnails & titles)"
                    let chunkSize = 16
                    for chunkStart in stride(from: 0, to: stage1Pending.count, by: chunkSize) {
                        try Task.checkCancellation()
                        let chunk = Array(stage1Pending[chunkStart ..< min(chunkStart + chunkSize, stage1Pending.count)])
                        await waitForResources(title: chunk.first?.title ?? "")
                        indexProgress.currentVideoTitle = chunk.first?.title

                        let prompts = chunk.map { video in
                            video.folderPath.isEmpty ? video.title : "\(video.title) (\(video.folderPath))"
                        }
                        let titleVecs = (try? await engine.embedTexts(
                            prompts,
                            variantID: prefs.clipstralVariantID,
                            preferANE: prefs.preferNeuralEngineVision
                        )) ?? []

                        // Decode thumbnails concurrently off-main-thread
                        var thumbCGs: [Int: CGImage] = [:]
                        await withTaskGroup(of: (Int, CGImage?).self) { group in
                            for (i, video) in chunk.enumerated() {
                                group.addTask { [repository] in
                                    let thumbPath: String? = if let existing = video.thumbnailPath {
                                        existing
                                    } else {
                                        await repository.ensureThumbnail(for: video).thumbnailPath
                                    }
                                    guard let thumbPath else { return (i, nil) }
                                    return (i, Self.loadScaledCGImage(path: thumbPath, maxPixelSize: 320))
                                }
                            }
                            for await (idx, cg) in group {
                                if let cg { thumbCGs[idx] = cg }
                            }
                        }

                        let orderedThumbIndices = thumbCGs.keys.sorted()
                        let orderedThumbImages = orderedThumbIndices.compactMap { thumbCGs[$0] }
                        let imgVecs = (try? await engine.embedImages(
                            orderedThumbImages,
                            size: 224,
                            variantID: prefs.clipstralVariantID,
                            preferANE: prefs.preferNeuralEngineVision
                        )) ?? []
                        var imgVecByIdx: [Int: [Float]] = [:]
                        for (j, origIdx) in orderedThumbIndices.enumerated() where j < imgVecs.count {
                            imgVecByIdx[origIdx] = imgVecs[j]
                        }

                        for (i, video) in chunk.enumerated() {
                            var entries: [(Int64, VectorKind, [Float])] = []
                            if i < titleVecs.count {
                                entries.append((-1, .titleMetadata, titleVecs[i]))
                            }
                            if let imgVec = imgVecByIdx[i] {
                                entries.append((0, .thumbnail, imgVec))
                            }
                            if !entries.isEmpty {
                                await vectorStore.upsert(
                                    videoId: video.id,
                                    sourceId: video.sourceId,
                                    passLevel: VectorIndexActor.passFast,
                                    entries: entries,
                                    flushImmediately: false
                                )
                            }
                        }
                        await vectorStore.flush()
                        await updateCounts(total: allVideos.count)
                    }
                }

                // Stage 2: Pipelined Deep Multi-Frame Scenes + Zero-Redecode Spatio-Temporal Video Clip Pass
                let allowStage2 = ignorePowerConstraint || !prefs.indexStage2PluggedInOnly || PowerThermalMonitor.isPluggedIn
                if allowStage2 && !stage2Pending.isEmpty {
                    indexProgress.stageLabel = "Deep scenes & video clips"
                    let maxFrames = prefs.indexDensity.maxFramesPerVideo

                    // Prefetch next video's keyframes on a background task while GPU embeds current video
                    var nextDecodeTask: Task<[(Int64, CGImage)], Never>? = stage2Pending.first?.url.map { url in
                        Task.detached(priority: .utility) {
                            await Self.extractUniformKeyframes(url: url, maxCount: maxFrames)
                        }
                    }
                    defer { nextDecodeTask?.cancel() }

                    for idx in stage2Pending.indices {
                        try Task.checkCancellation()
                        let video = stage2Pending[idx]
                        await waitForResources(title: video.title)
                        indexProgress.currentVideoTitle = video.title

                        let sampledFrames: [(Int64, CGImage)] = if let currentTask = nextDecodeTask {
                            await currentTask.value
                        } else {
                            []
                        }

                        // Immediately kick off decoding for the NEXT video so VideoToolbox overlaps with GPU inference!
                        if idx + 1 < stage2Pending.count, let nextURL = stage2Pending[idx + 1].url {
                            nextDecodeTask = Task.detached(priority: .utility) {
                                await Self.extractUniformKeyframes(url: nextURL, maxCount: maxFrames)
                            }
                        } else {
                            nextDecodeTask = nil
                        }

                        try Task.checkCancellation()
                        var entries: [(Int64, VectorKind, [Float])] = []

                        // Reuse Stage 1 title embedding if already stored
                        if let cachedTitle = await vectorStore.titleVector(for: video.id) {
                            entries.append((-1, .titleMetadata, cachedTitle))
                        } else {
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
                        }

                        if !sampledFrames.isEmpty {
                            // Single ComputeStream-pipelined batch call at 224px (2.5x faster than serial 336px!)
                            let frameImages = sampledFrames.map(\.1)
                            if let frameVecs = try? await engine.embedImages(
                                frameImages,
                                size: 224,
                                variantID: prefs.clipstralVariantID,
                                preferANE: prefs.preferNeuralEngineVision
                            ) {
                                var lastAccepted: [Float]?
                                for (fIdx, vec) in frameVecs.enumerated() where fIdx < sampledFrames.count {
                                    if let prev = lastAccepted, VectorIndexActor.cosine(prev, vec) > 0.94 {
                                        continue
                                    }
                                    lastAccepted = vec
                                    entries.append((sampledFrames[fIdx].0, .deepSceneFrame, vec))
                                }
                            }

                            // Reuse up to 16 evenly spaced ALREADY-decoded frames for Clipstral temporal clip embedding (0 extra decode!)
                            let clipFrames = Self.selectUniformSubset(frameImages, maxCount: 16)
                            if clipFrames.count >= 2,
                               let clipVec = try? await engine.embedVideoFrames(
                                   clipFrames,
                                   size: 224,
                                   variantID: prefs.clipstralVariantID,
                                   preferANE: prefs.preferNeuralEngineVision
                               )
                            {
                                entries.append((0, .temporalClip, clipVec))
                            }
                        }

                        if !entries.isEmpty {
                            await vectorStore.upsert(
                                videoId: video.id,
                                sourceId: video.sourceId,
                                passLevel: VectorIndexActor.passDeep,
                                entries: entries,
                                flushImmediately: false
                            )
                        }
                        await updateCounts(total: allVideos.count)
                        if PowerThermalMonitor.isModerateThermal {
                            try? await Task.sleep(for: .milliseconds(250))
                        }
                    }
                    nextDecodeTask?.cancel()
                }
            } catch is CancellationError {
                // Clean user pause
            } catch {
                indexProgress.lastError = error.localizedDescription
            }
            await vectorStore.flush()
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

    public func findPerceptualDuplicates(
        videos: [VideoItem],
        onProgress: @escaping @Sendable (DuplicateScanProgress) -> Void = { _ in }
    ) async -> [DuplicateGroup] {
        await duplicateFinder.scan(videos: videos, onProgress: onProgress)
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
        Self.loadScaledCGImage(path: path, maxPixelSize: 640)
    }

    private nonisolated static func loadScaledCGImage(path: String, maxPixelSize: Int) -> CGImage? {
        let url = URL(fileURLWithPath: path)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private nonisolated static func selectUniformSubset<T>(_ items: [T], maxCount: Int) -> [T] {
        guard items.count > maxCount, maxCount > 1 else { return items }
        var out: [T] = []
        out.reserveCapacity(maxCount)
        let last = Double(items.count - 1)
        let denom = Double(maxCount - 1)
        for i in 0 ..< maxCount {
            let idx = Int((Double(i) / denom * last).rounded())
            out.append(items[min(max(0, idx), items.count - 1)])
        }
        return out
    }

    private nonisolated static func extractUniformKeyframes(url: URL, maxCount: Int) async -> [(Int64, CGImage)] {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        guard let dur = try? await asset.load(.duration), dur.isNumeric && dur.seconds.isFinite && dur.seconds > 0.5 else {
            return []
        }
        let totalSecs = dur.seconds
        let count = max(2, min(maxCount, Int(ceil(totalSecs / 10.0))))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 384, height: 384)
        // Instant I-frame snapping (avoids decoding entire P/B-frame GOPs per timestamp!)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity

        var times: [CMTime] = []
        times.reserveCapacity(count)
        for i in 0 ..< count {
            let frac = Double(i + 1) / Double(count + 1)
            times.append(CMTime(seconds: totalSecs * frac, preferredTimescale: 600))
        }

        var results: [(Int64, CGImage)] = []
        results.reserveCapacity(count)
        for await result in generator.images(for: times) {
            if Task.isCancelled { break }
            if let img = try? result.image {
                let actual = (try? result.actualTime) ?? result.requestedTime
                let tsMs = Int64(max(0, actual.seconds) * 1_000)
                results.append((tsMs, img))
            }
        }
        return results
    }
}
