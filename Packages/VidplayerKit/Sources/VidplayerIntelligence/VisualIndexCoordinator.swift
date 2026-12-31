import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import MistralMultimodalEmbed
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
            DockProgressController.shared.update(taskId: "clipstral_download", progress: 0, active: true)
            defer {
                DockProgressController.shared.clear(taskId: "clipstral_download")
            }
            do {
                try await engine.downloadVariant(
                    variantID: chosenVariant,
                    includeANEVision: includeANEVision
                ) { [weak self] done, total, asset in
                    Task { @MainActor in
                        self?.modelState.downloadedBytes = done
                        self?.modelState.totalBytes = total
                        self?.modelState.activeAssetName = asset
                        let frac: Double? = total > 0 ? Double(done) / Double(total) : nil
                        DockProgressController.shared.update(taskId: "clipstral_download", progress: frac, active: true)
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
        DockProgressController.shared.clear(taskId: "clipstral_download")
        Task { await refreshState() }
    }

    public func deleteModelAndIndex() {
        downloadTask?.cancel()
        indexTask?.cancel()
        downloadTask = nil
        indexTask = nil
        DockProgressController.shared.clear(taskId: "clipstral_download")
        DockProgressController.shared.clear(taskId: "visual_index")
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
                DockProgressController.shared.clear(taskId: "visual_index")
            }
            let prefs = await preferences.loadPreferences()
            guard await engine.isVariantReady(prefs.clipstralVariantID) else { return }
            if forceReindex { await vectorStore.clear() }

            let allSources = await repository.db.fetchSources()
            let remoteSourceIds = Set(allSources.filter { $0.type == .vidsServer }.map(\.id))
            let allVideos = await repository.db.fetchAllVideos().filter { !remoteSourceIds.contains($0.sourceId) }
            guard !allVideos.isEmpty else {
                await refreshState()
                return
            }

            // Compute fast 3-point partial SHA-256 content fingerprints in parallel (8 concurrent I/O workers
            // + persistent disk cache keyed by path/size/mtime) and bind ALL videos BEFORE pruning so duplicate
            // files across sources or moved folders reuse existing embeddings with zero re-inference.
            indexProgress.stageLabel = "Checking content fingerprints…"
            let cacheURL = Self.fingerprintCacheURL()
            let resolvedBindings = await Self.resolveContentBindingsInParallel(
                videos: allVideos,
                cacheURL: cacheURL,
                concurrency: 8
            )

            await vectorStore.bindVideos(resolvedBindings, flushImmediately: false)
            await vectorStore.pruneDeleted(validVideoIds: Set(allVideos.map(\.id)))

            let contentKeyByVideoId = Dictionary(uniqueKeysWithValues: resolvedBindings.map { ($0.videoId, $0.contentKey) })
            let passLevelsByKey = forceReindex ? [:] : await vectorStore.passLevelByContentKey()

            // Deduplicate pending work by contentKey so identical files imported across multiple
            // sources are decoded and embedded only ONCE.
            var seenPendingKeys: Set<String> = []
            var pendingWork: [(video: VideoItem, contentKey: String)] = []
            for video in allVideos {
                let key = contentKeyByVideoId[video.id] ?? video.id
                if (passLevelsByKey[key] ?? 0) >= VectorIndexActor.passDeep { continue }
                if seenPendingKeys.insert(key).inserted {
                    pendingWork.append((video, key))
                }
            }
            guard !pendingWork.isEmpty else {
                await vectorStore.flush()
                await refreshState()
                return
            }

            let allowIndexing = ignorePowerConstraint || !prefs.indexStage2PluggedInOnly || PowerThermalMonitor.isPluggedIn
            guard allowIndexing else {
                await vectorStore.flush()
                await refreshState()
                return
            }

            indexProgress.isRunning = true
            indexProgress.totalVideos = allVideos.count
            indexProgress.lastError = nil
            let initialFraction: Double? = allVideos.count > 0
                ? Double(indexProgress.indexedVideos) / Double(allVideos.count)
                : nil
            DockProgressController.shared.update(taskId: "visual_index", progress: initialFraction, active: true)

            do {
                let maxFrames = prefs.indexDensity.maxFramesPerVideo
                let candidateFrames = prefs.indexDensity.candidateFramesPerVideo
                // Dual-engine GPU + ANE at 448px .keepRatio with ZERO cropping:
                // ane-fp16/vision.aimodel ships exact 252x448 (16:9), 448x252 (9:16), and 448x448 (1:1)
                // buckets (~0.99984 cosine vs GPU). Non-matching aspect ratios route cleanly to GPU.
                let (gpuActor, aneActor) = try await engine.acquireDualVisionActors(
                    variantID: prefs.clipstralVariantID,
                    enableDualANE: true
                )
                let aneSupportedBuckets: Set<Int>
                if let aneActor {
                    let manifest = await aneActor.manifest
                    let rawBuckets = manifest.variant(id: "ane-fp16")?.visionBuckets
                        ?? [[224, 224], [336, 336], [448, 448], [252, 448], [448, 252]]
                    aneSupportedBuckets = Set(rawBuckets.compactMap { pair in
                        pair.count == 2 ? Self.packBucketKey(height: pair[0], width: pair[1]) : nil
                    })
                } else {
                    aneSupportedBuckets = []
                }

                // Scale VideoToolbox producer pool to 6–8 concurrent decoders so tight ±0.5s seeks
                // never starve the Apple Silicon GPU+ANE pipeline. When only 1–3 long videos are
                // pending, shard each video's timeline across multiple decoders instead.
                let activeCores = ProcessInfo.processInfo.activeProcessorCount
                let maxDecoders = min(8, max(6, activeCores / 2))
                let pendingSnapshot = pendingWork
                let decoderCount = min(maxDecoders, max(1, pendingSnapshot.count))
                let perVideoShards = pendingSnapshot.count <= 3 ? min(4, max(1, maxDecoders / max(1, pendingSnapshot.count))) : 1

                let decodedBuffer = BoundedAsyncQueue<DecodedVideoBatchItem>(capacity: 12)
                let workIndex = AtomicCounter()

                // Launch decoders IMMEDIATELY so VideoToolbox fills decodedBuffer in parallel while
                // the GPU runs the upfront title-embedding pass (eliminates startup stall).
                let producerTask = Task.detached(priority: .utility) { [repository] in
                    await withTaskGroup(of: Void.self) { group in
                        for _ in 0 ..< decoderCount {
                            group.addTask {
                                while !Task.isCancelled {
                                    let i = workIndex.next()
                                    guard i < pendingSnapshot.count else { break }
                                    let (video, contentKey) = pendingSnapshot[i]
                                    var frames: [(Int64, CGImage)] = if let url = video.url {
                                        await Self.extractSceneAwareKeyframes(
                                            url: url,
                                            candidateCount: candidateFrames,
                                            maxScenes: maxFrames,
                                            shardCount: perVideoShards
                                        )
                                    } else {
                                        []
                                    }
                                    if frames.isEmpty {
                                        let thumbPath: String? = if let existing = video.thumbnailPath {
                                            existing
                                        } else {
                                            await repository.ensureThumbnail(for: video).thumbnailPath
                                        }
                                        if let thumbPath, let cg = Self.loadScaledCGImage(path: thumbPath, maxPixelSize: 448) {
                                            frames = [(0, cg)]
                                        }
                                    }
                                    let pushed = await decodedBuffer.push(
                                        DecodedVideoBatchItem(video: video, contentKey: contentKey, frames: frames)
                                    )
                                    if !pushed { break }
                                }
                            }
                        }
                    }
                    await decodedBuffer.finish()
                }
                defer {
                    producerTask.cancel()
                    Task { await decodedBuffer.finish() }
                }

                // Overlapped title batching: runs on GPU while 6–8 decoders fill decodedBuffer!
                indexProgress.stageLabel = "Preparing titles & decoding scenes…"
                var titleVecByKey: [String: [Float]] = [:]
                titleVecByKey.reserveCapacity(pendingWork.count)
                var missingTitleItems: [(video: VideoItem, contentKey: String)] = []
                for item in pendingWork {
                    if let cached = await vectorStore.titleVector(forContentKey: item.contentKey) {
                        titleVecByKey[item.contentKey] = cached
                    } else {
                        missingTitleItems.append(item)
                    }
                }
                for chunkStart in stride(from: 0, to: missingTitleItems.count, by: 32) {
                    try Task.checkCancellation()
                    let chunk = Array(missingTitleItems[chunkStart ..< min(chunkStart + 32, missingTitleItems.count)])
                    let prompts = chunk.map { item in
                        item.video.folderPath.isEmpty ? item.video.title : "\(item.video.title) (\(item.video.folderPath))"
                    }
                    if let vecs = try? await gpuActor.embed(texts: prompts) {
                        for (i, item) in chunk.enumerated() where i < vecs.count {
                            titleVecByKey[item.contentKey] = vecs[i]
                        }
                    }
                }

                let engineLabel = aneActor != nil ? "GPU+ANE" : "GPU"
                indexProgress.stageLabel = "Indexing scenes (448px · \(engineLabel) · \(decoderCount)x decode)"

                // Async writer queue decouples VectorIndexActor upserts + JSON/f32 disk flushes
                // from the Metal GPU+ANE hot loop so inference runs back-to-back with zero I/O stalls.
                let writeQueue = BoundedAsyncQueue<PendingVectorWrite>(capacity: 24)
                let totalVideoCount = allVideos.count
                let writerTask = Task.detached(priority: .utility) { [weak self, vectorStore] in
                    var writtenSinceUI = 0
                    while let item = await writeQueue.pop() {
                        await vectorStore.upsert(
                            contentKey: item.contentKey,
                            videoId: item.videoId,
                            sourceId: item.sourceId,
                            passLevel: VectorIndexActor.passDeep,
                            entries: item.entries,
                            flushImmediately: false
                        )
                        writtenSinceUI += 1
                        if writtenSinceUI >= 2 {
                            writtenSinceUI = 0
                            await self?.updateCounts(total: totalVideoCount)
                        }
                    }
                    await vectorStore.flush()
                    await self?.updateCounts(total: totalVideoCount)
                }
                defer {
                    Task { await writeQueue.finish() }
                }

                let titleCacheSnapshot = titleVecByKey
                let maxBatchFrames = aneActor != nil ? 48 : 28

                struct FrameRef: @unchecked Sendable {
                    let batchIdx: Int
                    let frameIdx: Int
                    let image: CGImage
                }

                // Cross-video dual-engine micro-batching: drain ready videos up to ~48 frames (GPU+ANE)
                // or ~28 frames (GPU-only), split ANE-compatible .keepRatio frames (~47%) to ANE while
                // GPU processes the rest in parallel, and scatter embeddings back per video.
                while true {
                    let batch = await decodedBuffer.popBatch(maxItems: 8, maxFrameCost: maxBatchFrames) { max(1, $0.frames.count) }
                    if batch.isEmpty { break }
                    try Task.checkCancellation()

                    if let firstTitle = batch.first?.video.title {
                        await self.waitForResources(title: firstTitle)
                        self.indexProgress.currentVideoTitle = batch.last?.video.title ?? firstTitle
                    }

                    var aneEligible: [FrameRef] = []
                    var gpuOnly: [FrameRef] = []
                    for (bIdx, item) in batch.enumerated() {
                        for (fIdx, (_, cg)) in item.frames.enumerated() {
                            let ref = FrameRef(batchIdx: bIdx, frameIdx: fIdx, image: cg)
                            if aneActor != nil && Self.isANEKeepRatioBucketSupported(
                                width: cg.width,
                                height: cg.height,
                                maxSize: 448,
                                supportedBuckets: aneSupportedBuckets
                            ) {
                                aneEligible.append(ref)
                            } else {
                                gpuOnly.append(ref)
                            }
                        }
                    }

                    let totalFrames = aneEligible.count + gpuOnly.count
                    let targetANE: Int
                    if aneActor != nil && !aneEligible.isEmpty {
                        let desired = Int((Double(totalFrames) * 0.47).rounded())
                        targetANE = min(aneEligible.count, max(totalFrames >= 2 ? 1 : 0, desired))
                    } else {
                        targetANE = 0
                    }
                    let aneAssigned = Array(aneEligible.prefix(targetANE))
                    let gpuAssigned = gpuOnly + Array(aneEligible.dropFirst(targetANE))

                    var gpuBuckets: [Int: [FrameRef]] = [:]
                    for ref in gpuAssigned {
                        let bucket = Self.aspectBucket(width: ref.image.width, height: ref.image.height)
                        gpuBuckets[bucket, default: []].append(ref)
                    }
                    var aneBuckets: [Int: [FrameRef]] = [:]
                    for ref in aneAssigned {
                        let bucket = Self.aspectBucket(width: ref.image.width, height: ref.image.height)
                        aneBuckets[bucket, default: []].append(ref)
                    }

                    let gpuWork = gpuBuckets
                    let aneWork = aneBuckets

                    async let gpuResultsTask: [(Int, Int, [Float])] = {
                        var out: [(Int, Int, [Float])] = []
                        out.reserveCapacity(gpuAssigned.count)
                        for (_, refs) in gpuWork {
                            for start in stride(from: 0, to: refs.count, by: 28) {
                                if Task.isCancelled { break }
                                let slice = Array(refs[start ..< min(start + 28, refs.count)])
                                if let vecs = try? await gpuActor.embed(
                                    images: slice.map(\.image),
                                    size: 448,
                                    transform: .keepRatio,
                                    resampler: .area
                                ) {
                                    for (k, vec) in vecs.enumerated() where k < slice.count {
                                        out.append((slice[k].batchIdx, slice[k].frameIdx, vec))
                                    }
                                }
                            }
                        }
                        return out
                    }()

                    async let aneResultsTask: ([(Int, Int, [Float])], [FrameRef]) = {
                        guard let aneActor, !aneWork.isEmpty else { return ([], []) }
                        var out: [(Int, Int, [Float])] = []
                        var failed: [FrameRef] = []
                        out.reserveCapacity(aneAssigned.count)
                        for (_, refs) in aneWork {
                            for start in stride(from: 0, to: refs.count, by: 28) {
                                if Task.isCancelled { break }
                                let slice = Array(refs[start ..< min(start + 28, refs.count)])
                                if let vecs = try? await aneActor.embed(
                                    images: slice.map(\.image),
                                    size: 448,
                                    transform: .keepRatio,
                                    resampler: .area
                                ) {
                                    for (k, vec) in vecs.enumerated() where k < slice.count {
                                        out.append((slice[k].batchIdx, slice[k].frameIdx, vec))
                                    }
                                    if vecs.count < slice.count {
                                        failed.append(contentsOf: slice[vecs.count...])
                                    }
                                } else {
                                    failed.append(contentsOf: slice)
                                }
                            }
                        }
                        return (out, failed)
                    }()

                    let (gpuResults, (aneResults, aneFailed)) = await (gpuResultsTask, aneResultsTask)
                    try Task.checkCancellation()

                    var vectorsByVideo: [[Int: [Float]]] = Array(repeating: [:], count: batch.count)
                    for (bIdx, fIdx, vec) in gpuResults {
                        vectorsByVideo[bIdx][fIdx] = vec
                    }
                    for (bIdx, fIdx, vec) in aneResults {
                        vectorsByVideo[bIdx][fIdx] = vec
                    }

                    // Defensive fallback: if ANE declined any frame, embed it seamlessly on GPU.
                    if !aneFailed.isEmpty {
                        for start in stride(from: 0, to: aneFailed.count, by: 28) {
                            try Task.checkCancellation()
                            let slice = Array(aneFailed[start ..< min(start + 28, aneFailed.count)])
                            if let vecs = try? await gpuActor.embed(
                                images: slice.map(\.image),
                                size: 448,
                                transform: .keepRatio,
                                resampler: .area
                            ) {
                                for (k, vec) in vecs.enumerated() where k < slice.count {
                                    vectorsByVideo[slice[k].batchIdx][slice[k].frameIdx] = vec
                                }
                            }
                        }
                    }

                    for (bIdx, item) in batch.enumerated() {
                        var entries: [(Int64, VectorKind, [Float])] = []
                        if let titleVec = titleCacheSnapshot[item.contentKey] {
                            entries.append((-1, .titleMetadata, titleVec))
                        }

                        let vecMap = vectorsByVideo[bIdx]
                        var acceptedFrames: [(Int64, CGImage, [Float])] = []
                        var lastAccepted: [Float]?
                        for fIdx in item.frames.indices {
                            guard let vec = vecMap[fIdx] else { continue }
                            if let prev = lastAccepted, VectorIndexActor.cosine(prev, vec) > 0.96 {
                                continue
                            }
                            lastAccepted = vec
                            acceptedFrames.append((item.frames[fIdx].0, item.frames[fIdx].1, vec))
                            entries.append((item.frames[fIdx].0, .deepSceneFrame, vec))
                        }

                        // Whole-video summary vector via instant L2-normalized mean pooling over all
                        // 448px scene vectors (eliminates ~4.4s/video of redundant 224px temporal re-encoding
                        // while preserving Find Similar & whole-video semantic matching).
                        if let pooled = Self.meanPoolNormalized(acceptedFrames.map(\.2)) {
                            let anchorTs = acceptedFrames[acceptedFrames.count / 2].0
                            entries.append((anchorTs, .temporalClip, pooled))
                        }

                        if !entries.isEmpty {
                            _ = await writeQueue.push(
                                PendingVectorWrite(
                                    contentKey: item.contentKey,
                                    videoId: item.video.id,
                                    sourceId: item.video.sourceId,
                                    entries: entries
                                )
                            )
                        }
                    }

                    if PowerThermalMonitor.isModerateThermal {
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
                producerTask.cancel()
                await writeQueue.finish()
                await writerTask.value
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
        DockProgressController.shared.clear(taskId: "visual_index")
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
            queryIsText: true,
            minScore: 0.15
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
        return await vectorStore.searchWithinVideo(videoId: videoId, queryVector: vec, minScore: 0.14, limit: 20)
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
            queryIsText: false,
            minScore: 0.32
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
                queryIsText: false,
                minScore: 0.34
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
        if indexProgress.isRunning {
            let frac: Double? = total > 0 ? Double(indexProgress.indexedVideos) / Double(total) : nil
            DockProgressController.shared.update(taskId: "visual_index", progress: frac, active: true)
        }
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

    private nonisolated static func meanPoolNormalized(_ vectors: [[Float]]) -> [Float]? {
        guard !vectors.isEmpty else { return nil }
        if vectors.count == 1 { return vectors[0] }
        let dim = vectors[0].count
        guard dim > 0 else { return nil }
        var sum = [Float](repeating: 0, count: dim)
        for vec in vectors where vec.count == dim {
            for i in 0 ..< dim { sum[i] += vec[i] }
        }
        return VectorIndexActor.l2Normalize(sum)
    }

    public nonisolated static func computeContentKey(for video: VideoItem) -> String {
        if let url = video.url, url.isFileURL,
           let digest = DuplicateFinderService.partialSHA256(url: url)
        {
            return "fp_\(video.sizeBytes)_\(digest)"
        }
        return video.id
    }

    public nonisolated static func aspectBucket(width: Int, height: Int) -> Int {
        guard width > 0 && height > 0 else { return 0 }
        return Int((Double(width) / Double(height) * 20.0).rounded())
    }

    private struct CachedFingerprintEntry: Codable, Sendable {
        let sizeBytes: Int64
        let modifiedAtSecs: Int64
        let contentKey: String
    }

    private nonisolated static func fingerprintCacheURL(appSupportSubfolder: String = "Vidplayer") -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base
            .appendingPathComponent(appSupportSubfolder, isDirectory: true)
            .appendingPathComponent("clipstral_index", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("fingerprints.json")
    }

    /// Resolves content fingerprints across `concurrency` parallel I/O workers backed by a persistent
    /// `(path, sizeBytes, modifiedAt)` disk cache so unchanged files require 0 disk reads on repeat runs.
    public nonisolated static func resolveContentBindingsInParallel(
        videos: [VideoItem],
        cacheURL: URL,
        concurrency: Int = 8
    ) async -> [VideoVectorBinding] {
        guard !videos.isEmpty else { return [] }
        let existingCache: [String: CachedFingerprintEntry] = (try? Data(contentsOf: cacheURL))
            .flatMap { try? JSONDecoder().decode([String: CachedFingerprintEntry].self, from: $0) }
            ?? [:]

        let workCounter = AtomicCounter()
        let workerCount = min(max(1, concurrency), videos.count)

        let workerResults = await withTaskGroup(of: [(VideoVectorBinding, String?, CachedFingerprintEntry?)].self) { group in
            for _ in 0 ..< workerCount {
                group.addTask {
                    var local: [(VideoVectorBinding, String?, CachedFingerprintEntry?)] = []
                    while !Task.isCancelled {
                        let idx = workCounter.next()
                        guard idx < videos.count else { break }
                        let video = videos[idx]
                        let mtime = Int64(video.modifiedAt.timeIntervalSince1970)
                        if let url = video.url, url.isFileURL {
                            let path = url.path
                            if let hit = existingCache[path],
                               hit.sizeBytes == video.sizeBytes,
                               hit.modifiedAtSecs == mtime
                            {
                                local.append((
                                    VideoVectorBinding(videoId: video.id, sourceId: video.sourceId, contentKey: hit.contentKey),
                                    nil,
                                    nil
                                ))
                                continue
                            }
                            let key = Self.computeContentKey(for: video)
                            let entry = CachedFingerprintEntry(sizeBytes: video.sizeBytes, modifiedAtSecs: mtime, contentKey: key)
                            local.append((
                                VideoVectorBinding(videoId: video.id, sourceId: video.sourceId, contentKey: key),
                                path,
                                entry
                            ))
                        } else {
                            local.append((
                                VideoVectorBinding(videoId: video.id, sourceId: video.sourceId, contentKey: video.id),
                                nil,
                                nil
                            ))
                        }
                    }
                    return local
                }
            }
            var merged: [(VideoVectorBinding, String?, CachedFingerprintEntry?)] = []
            merged.reserveCapacity(videos.count)
            for await chunk in group {
                merged.append(contentsOf: chunk)
            }
            return merged
        }

        var bindings: [VideoVectorBinding] = []
        bindings.reserveCapacity(workerResults.count)
        var updatedCache = existingCache
        var cacheDirty = false
        for (binding, path, entry) in workerResults {
            bindings.append(binding)
            if let path, let entry {
                updatedCache[path] = entry
                cacheDirty = true
            }
        }
        if cacheDirty {
            let activePaths = Set(videos.compactMap { $0.url?.isFileURL == true ? $0.url?.path : nil })
            updatedCache = updatedCache.filter { activePaths.contains($0.key) }
            if let data = try? JSONEncoder().encode(updatedCache) {
                try? data.write(to: cacheURL, options: .atomic)
            }
        }
        return bindings
    }

    public struct FrameQualityProbe: Sendable {
        public let meanLuma: Float
        public let lumaStd: Float
        public let sharpness: Float
        public let dHash: UInt64
        public let rgbHist: [Float] // 24-bin L1-normalized (8 R + 8 G + 8 B)

        public var isDarkOrFlat: Bool {
            (meanLuma < 14 && lumaStd < 10) || lumaStd < 6.5
        }
    }

    /// Computes luma stats, edge sharpness, 64-bit dHash, and a 24-bin RGB histogram in a single
    /// tiny 48x27 RGBA pass (~0.2ms on CPU) directly on an already-decoded 448px CGImage.
    public nonisolated static func analyzeFrame(_ image: CGImage) -> FrameQualityProbe? {
        let w = 48
        let h = 27
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let pixelCount = w * h
        var luma = [Float](repeating: 0, count: pixelCount)
        var hist = [Float](repeating: 0, count: 24)
        var lumaSum: Float = 0

        for idx in 0 ..< pixelCount {
            let p = idx * 4
            let r = rgba[p]
            let g = rgba[p + 1]
            let b = rgba[p + 2]
            let y = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
            luma[idx] = y
            lumaSum += y
            hist[Int(r >> 5)] += 1
            hist[8 + Int(g >> 5)] += 1
            hist[16 + Int(b >> 5)] += 1
        }

        let invPixels = 1.0 / Float(pixelCount)
        let mean = lumaSum * invPixels
        var varSum: Float = 0
        for y in luma {
            let d = y - mean
            varSum += d * d
        }
        let std = sqrt(varSum * invPixels)

        // Normalize RGB histogram to unit L1 per channel (sum = 3.0 -> divide by 3*pixelCount for [0..2] L1)
        let invHist = 1.0 / Float(pixelCount * 3)
        for i in 0 ..< 24 { hist[i] *= invHist }

        // Edge sharpness via fast horizontal + vertical Sobel-like gradient magnitude
        var gradSum: Float = 0
        for row in 1 ..< (h - 1) {
            let rowBase = row * w
            for col in 1 ..< (w - 1) {
                let gx = abs(luma[rowBase + col + 1] - luma[rowBase + col - 1])
                let gy = abs(luma[rowBase + w + col] - luma[rowBase - w + col])
                gradSum += gx + gy
            }
        }
        let sharpness = gradSum / Float((w - 2) * (h - 2))

        // 9x8 dHash computed directly from our 48x27 luma buffer (zero second CGContext draw!)
        var hash: UInt64 = 0
        var bit: UInt64 = 0
        for r in 0 ..< 8 {
            let sy = min(h - 1, (r * h) / 8 + 1)
            let rowOff = sy * w
            for c in 0 ..< 8 {
                let sx0 = min(w - 1, (c * w) / 9)
                let sx1 = min(w - 1, ((c + 1) * w) / 9)
                if luma[rowOff + sx0] > luma[rowOff + sx1] {
                    hash |= (1 << bit)
                }
                bit += 1
            }
        }

        return FrameQualityProbe(
            meanLuma: mean,
            lumaStd: std,
            sharpness: sharpness,
            dHash: hash,
            rgbHist: hist
        )
    }

    public nonisolated static func histogramL1Distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 1.0 }
        var sum: Float = 0
        for i in 0 ..< a.count {
            sum += abs(a[i] - b[i])
        }
        return sum
    }

    private nonisolated static func buildTemporalWindows(
        _ frames: [(Int64, CGImage, [Float])],
        windowSize: Int,
        maxWindows: Int
    ) -> [(Int64, [CGImage])] {
        guard frames.count >= windowSize else {
            let mid = frames[frames.count / 2].0
            return [(mid, frames.map(\.1))]
        }
        let maxStart = frames.count - windowSize
        let count = min(maxWindows, max(1, (frames.count + windowSize - 2) / max(1, windowSize - 1)))
        var out: [(Int64, [CGImage])] = []
        out.reserveCapacity(count)
        for i in 0 ..< count {
            let startIdx = count == 1 ? 0 : Int((Double(i) / Double(count - 1) * Double(maxStart)).rounded())
            let endIdx = min(frames.count, startIdx + windowSize)
            let slice = frames[startIdx ..< endIdx]
            let midTs = slice[slice.startIndex + slice.count / 2].0
            out.append((midTs, slice.map(\.1)))
        }
        return out
    }

    /// Single-pass 448px scene-aware sampler with optional intra-video timeline sharding:
    /// 1. Tight timestamp tolerance (±0.5s) prevents long-GOP infinite I-frame snapping collapse.
    /// 2. When indexing 1–3 long videos (`shardCount > 1`), shards candidate timestamps across
    ///    concurrent `AVAssetImageGenerator` tasks so a single movie decodes ~3–4x faster.
    /// 3. Inline CPU analysis rejects near-black/flat fades, detects scene cuts via dHash + RGB
    ///    histogram deltas, and retains the sharpest frame per distinct scene in O(1) extra decode cost.
    private nonisolated static func extractSceneAwareKeyframes(
        url: URL,
        candidateCount: Int,
        maxScenes: Int,
        shardCount: Int = 1
    ) async -> [(Int64, CGImage)] {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        guard let dur = try? await asset.load(.duration), dur.isNumeric && dur.seconds.isFinite && dur.seconds > 0.5 else {
            return []
        }
        let totalSecs = dur.seconds
        // Adaptive candidate density: ~1 candidate every 2.5s on short clips, capped at candidateCount on long movies
        let desiredCandidates = max(3, min(candidateCount, Int(ceil(totalSecs / 2.5))))
        let toleranceSecs = min(0.5, max(0.15, totalSecs / Double(desiredCandidates * 4)))
        let tol = CMTime(seconds: toleranceSecs, preferredTimescale: 600)

        let startSec = totalSecs * 0.03
        let endSec = max(startSec + 0.1, totalSecs * 0.97)
        let span = max(0.1, endSec - startSec)
        var times: [CMTime] = []
        times.reserveCapacity(desiredCandidates)
        for i in 0 ..< desiredCandidates {
            let frac = desiredCandidates == 1 ? 0.5 : Double(i) / Double(desiredCandidates - 1)
            times.append(CMTime(seconds: startSec + span * frac, preferredTimescale: 600))
        }

        struct DecodedCandidate: Sendable {
            let tsMs: Int64
            let image: CGImage
            let probe: FrameQualityProbe
        }

        let effectiveShards = desiredCandidates >= 16 ? max(1, min(shardCount, 4)) : 1
        let decodedCandidates: [DecodedCandidate]

        if effectiveShards > 1 {
            let chunkSize = (times.count + effectiveShards - 1) / effectiveShards
            decodedCandidates = await withTaskGroup(of: (Int, [DecodedCandidate]).self) { group in
                for shardIdx in 0 ..< effectiveShards {
                    let s = shardIdx * chunkSize
                    guard s < times.count else { break }
                    let e = min(times.count, s + chunkSize)
                    let shardTimes = Array(times[s ..< e])
                    group.addTask {
                        let shardAsset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
                        let gen = AVAssetImageGenerator(asset: shardAsset)
                        gen.appliesPreferredTrackTransform = true
                        gen.maximumSize = CGSize(width: 448, height: 448)
                        gen.requestedTimeToleranceBefore = tol
                        gen.requestedTimeToleranceAfter = tol
                        var out: [DecodedCandidate] = []
                        out.reserveCapacity(shardTimes.count)
                        for await res in gen.images(for: shardTimes) {
                            if Task.isCancelled { break }
                            guard let img = try? res.image, let probe = analyzeFrame(img) else { continue }
                            let actual = (try? res.actualTime) ?? res.requestedTime
                            let tsMs = Int64(max(0, actual.seconds) * 1_000)
                            out.append(DecodedCandidate(tsMs: tsMs, image: img, probe: probe))
                        }
                        return (shardIdx, out)
                    }
                }
                var shards: [(Int, [DecodedCandidate])] = []
                for await pair in group { shards.append(pair) }
                shards.sort { $0.0 < $1.0 }
                return shards.flatMap(\.1)
            }
        } else {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 448, height: 448)
            generator.requestedTimeToleranceBefore = tol
            generator.requestedTimeToleranceAfter = tol
            var out: [DecodedCandidate] = []
            out.reserveCapacity(times.count)
            for await result in generator.images(for: times) {
                if Task.isCancelled { break }
                guard let img = try? result.image, let probe = analyzeFrame(img) else { continue }
                let actual = (try? result.actualTime) ?? result.requestedTime
                let tsMs = Int64(max(0, actual.seconds) * 1_000)
                out.append(DecodedCandidate(tsMs: tsMs, image: img, probe: probe))
            }
            decodedCandidates = out
        }

        struct SceneBest {
            let tsMs: Int64
            let image: CGImage
            let probe: FrameQualityProbe
            let novelty: Float
        }

        var scenes: [SceneBest] = []
        scenes.reserveCapacity(maxScenes + 8)
        var fallbackDark: (Int64, CGImage, Float)?

        for cand in decodedCandidates {
            let tsMs = cand.tsMs
            let img = cand.image
            let probe = cand.probe
            if probe.isDarkOrFlat {
                if fallbackDark == nil || probe.lumaStd > fallbackDark!.2 {
                    fallbackDark = (tsMs, img, probe.lumaStd)
                }
                continue
            }

            if let prev = scenes.last {
                if abs(tsMs - prev.tsMs) < 350 {
                    if probe.sharpness > prev.probe.sharpness {
                        scenes[scenes.count - 1] = SceneBest(tsMs: tsMs, image: img, probe: probe, novelty: prev.novelty)
                    }
                    continue
                }
                let hamming = DuplicateFinderService.hammingDistance(prev.probe.dHash, probe.dHash)
                let histDist = histogramL1Distance(prev.probe.rgbHist, probe.rgbHist)
                let isNewScene = hamming >= 9 || histDist >= 0.28
                if !isNewScene {
                    if probe.sharpness > prev.probe.sharpness {
                        scenes[scenes.count - 1] = SceneBest(tsMs: tsMs, image: img, probe: probe, novelty: prev.novelty)
                    }
                } else {
                    let novelty = Float(hamming) / 64.0 + histDist
                    scenes.append(SceneBest(tsMs: tsMs, image: img, probe: probe, novelty: novelty))
                }
            } else {
                scenes.append(SceneBest(tsMs: tsMs, image: img, probe: probe, novelty: 1.0))
            }
        }

        if scenes.isEmpty {
            if let fallbackDark {
                return [(fallbackDark.0, fallbackDark.1)]
            }
            return []
        }

        if scenes.count <= maxScenes {
            return scenes.map { ($0.tsMs, $0.image) }
        }

        let selected = Self.selectUniformSubset(scenes, maxCount: maxScenes)
        return selected.map { ($0.tsMs, $0.image) }
    }

    nonisolated static func packBucketKey(height: Int, width: Int) -> Int {
        (height << 16) | width
    }

    /// Returns `true` when `ImagePreprocessor.keepRatioSize` at `maxSize` lands cleanly on one
    /// of the ANE model's exact compiled buckets (e.g. `252x448` for 16:9, `448x252` for 9:16,
    /// `448x448` for 1:1), guaranteeing zero cropping and ~0.99984 cosine parity with GPU.
    nonisolated static func isANEKeepRatioBucketSupported(
        width: Int,
        height: Int,
        maxSize: Int = 448,
        supportedBuckets: Set<Int>
    ) -> Bool {
        guard width > 0, height > 0, !supportedBuckets.isEmpty else { return false }
        let (targetH, targetW) = ImagePreprocessor.keepRatioSize(height: height, width: width, maxSize: maxSize)
        return supportedBuckets.contains(packBucketKey(height: targetH, width: targetW))
    }
}

private struct DecodedVideoBatchItem: Sendable {
    let video: VideoItem
    let contentKey: String
    let frames: [(Int64, CGImage)]
}

private struct PendingVectorWrite: Sendable {
    let contentKey: String
    let videoId: String
    let sourceId: String
    let entries: [(Int64, VectorKind, [Float])]
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            let current = value
            value += 1
            return current
        }
    }
}

private actor BoundedAsyncQueue<Element: Sendable> {
    private let capacity: Int
    private var buffer: [Element] = []
    private var isFinished = false
    private var popWaiters: [CheckedContinuation<Element?, Never>] = []
    private var pushWaiters: [(Element, CheckedContinuation<Bool, Never>)] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    func push(_ item: Element) async -> Bool {
        if isFinished { return false }
        if !popWaiters.isEmpty {
            let waiter = popWaiters.removeFirst()
            waiter.resume(returning: item)
            return true
        }
        if buffer.count < capacity {
            buffer.append(item)
            return true
        }
        return await withCheckedContinuation { continuation in
            pushWaiters.append((item, continuation))
        }
    }

    func pop() async -> Element? {
        if !buffer.isEmpty {
            let item = buffer.removeFirst()
            if !pushWaiters.isEmpty {
                let (nextItem, pushCont) = pushWaiters.removeFirst()
                buffer.append(nextItem)
                pushCont.resume(returning: true)
            }
            return item
        }
        if !pushWaiters.isEmpty {
            let (item, pushCont) = pushWaiters.removeFirst()
            pushCont.resume(returning: true)
            return item
        }
        if isFinished { return nil }
        return await withCheckedContinuation { continuation in
            popWaiters.append(continuation)
        }
    }

    /// Blocks only for the first element, then greedily drains any additional buffered items
    /// up to `maxItems` or `maxFrameCost` with zero artificial wait — ideal for cross-video GPU batching.
    func popBatch(
        maxItems: Int,
        maxFrameCost: Int,
        cost: @Sendable (Element) -> Int
    ) async -> [Element] {
        guard let first = await pop() else { return [] }
        var out: [Element] = [first]
        var totalCost = cost(first)
        while out.count < maxItems && !buffer.isEmpty {
            let nextCost = cost(buffer[0])
            if totalCost + nextCost > maxFrameCost { break }
            let item = buffer.removeFirst()
            if !pushWaiters.isEmpty {
                let (waitingItem, pushCont) = pushWaiters.removeFirst()
                buffer.append(waitingItem)
                pushCont.resume(returning: true)
            }
            out.append(item)
            totalCost += nextCost
        }
        return out
    }

    func finish() {
        isFinished = true
        while !popWaiters.isEmpty {
            popWaiters.removeFirst().resume(returning: nil)
        }
        while !pushWaiters.isEmpty {
            pushWaiters.removeFirst().1.resume(returning: false)
        }
    }
}
