import Accelerate
import Foundation
import VidplayerModels

public struct VectorRecord: Codable, Sendable {
    /// Shared content fingerprint (e.g. `fp_<size>_<partialSha256>`) or fallback `videoId`.
    public let contentKey: String
    public let timestampMs: Int64
    public let passLevel: UInt8
    public let kind: VectorKind
    public let offset: Int

    public init(
        contentKey: String,
        timestampMs: Int64,
        passLevel: UInt8,
        kind: VectorKind,
        offset: Int
    ) {
        self.contentKey = contentKey
        self.timestampMs = timestampMs
        self.passLevel = passLevel
        self.kind = kind
        self.offset = offset
    }
}

public struct VideoVectorBinding: Codable, Hashable, Sendable {
    public let videoId: String
    public let sourceId: String
    public let contentKey: String

    public init(videoId: String, sourceId: String, contentKey: String) {
        self.videoId = videoId
        self.sourceId = sourceId
        self.contentKey = contentKey
    }
}

private struct VectorIndexSchemaHeader: Codable, Sendable {
    let schemaVersion: Int
    let dimension: Int
}

public struct VectorIndexStats: Hashable, Sendable {
    public let indexedVideos: Int
    public let totalEmbeddings: Int

    public init(indexedVideos: Int = 0, totalEmbeddings: Int = 0) {
        self.indexedVideos = indexedVideos
        self.totalEmbeddings = totalEmbeddings
    }
}

public actor VectorIndexActor {
    public static let dimension = 1024
    /// Version 2: content-fingerprint shared vectors + uniform 448px `.keepRatio` scene-aware Clipstral sampling.
    public static let currentSchemaVersion = 2
    public static let passFast: UInt8 = 1
    public static let passDeep: UInt8 = 2

    private let schemaURL: URL
    private let metaURL: URL
    private let bindingsURL: URL
    private let matrixURL: URL

    private var records: [VectorRecord] = []
    private var matrix: [Float] = []
    private var offsetsByContentKey: [String: [Int]] = [:]
    private var bindingsByVideoId: [String: VideoVectorBinding] = [:]
    private var videoIdsByContentKey: [String: Set<String>] = [:]

    private var isDirty = false
    private var pendingWritesSinceFlush = 0
    private static let autoFlushBatchCount = 16

    public init(appSupportSubfolder: String = "Vidplayer", directory: URL? = nil) {
        let dir: URL
        if let directory {
            dir = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            dir = base
                .appendingPathComponent(appSupportSubfolder, isDirectory: true)
                .appendingPathComponent("clipstral_index", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.schemaURL = dir.appendingPathComponent("schema.json")
        self.metaURL = dir.appendingPathComponent("records.json")
        self.bindingsURL = dir.appendingPathComponent("bindings.json")
        self.matrixURL = dir.appendingPathComponent("vectors.f32")

        // Only load disk state matching currentSchemaVersion; legacy v1 (336px / .centerCrop ANE)
        // indexes are cleanly discarded so macOS performs a one-time high-accuracy re-index.
        if let schemaData = try? Data(contentsOf: schemaURL),
           let header = try? JSONDecoder().decode(VectorIndexSchemaHeader.self, from: schemaData),
           header.schemaVersion == Self.currentSchemaVersion,
           header.dimension == Self.dimension,
           let metaData = try? Data(contentsOf: metaURL),
           let decoded = try? JSONDecoder().decode([VectorRecord].self, from: metaData),
           decoded.enumerated().allSatisfy({ $0.element.offset == $0.offset }),
           let vecData = try? Data(contentsOf: matrixURL),
           vecData.count == decoded.count * Self.dimension * MemoryLayout<Float>.size
        {
            let loadedFloats = vecData.withUnsafeBytes { raw in
                Array(raw.bindMemory(to: Float.self))
            }
            if !loadedFloats.contains(where: { !$0.isFinite }) {
                self.records = decoded
                self.matrix = loadedFloats
                var index: [String: [Int]] = [:]
                for rec in decoded {
                    index[rec.contentKey, default: []].append(rec.offset)
                }
                self.offsetsByContentKey = index

                if let bindData = try? Data(contentsOf: bindingsURL),
                   let loadedBindings = try? JSONDecoder().decode([VideoVectorBinding].self, from: bindData)
                {
                    var byVid: [String: VideoVectorBinding] = [:]
                    var byKey: [String: Set<String>] = [:]
                    byVid.reserveCapacity(loadedBindings.count)
                    for b in loadedBindings {
                        byVid[b.videoId] = b
                        byKey[b.contentKey, default: []].insert(b.videoId)
                    }
                    self.bindingsByVideoId = byVid
                    self.videoIdsByContentKey = byKey
                }
            }
        } else {
            // Remove stale v1 files cleanly if present so disk space is reclaimed immediately.
            try? FileManager.default.removeItem(at: metaURL)
            try? FileManager.default.removeItem(at: bindingsURL)
            try? FileManager.default.removeItem(at: matrixURL)
        }
    }

    public func stats() -> VectorIndexStats {
        var indexedCount = 0
        for (_, binding) in bindingsByVideoId {
            if let offs = offsetsByContentKey[binding.contentKey], !offs.isEmpty {
                indexedCount += 1
            }
        }
        return VectorIndexStats(indexedVideos: indexedCount, totalEmbeddings: records.count)
    }

    public func uniqueIndexedContentCount() -> Int {
        offsetsByContentKey.count
    }

    public func contentKey(for videoId: String) -> String {
        bindingsByVideoId[videoId]?.contentKey ?? videoId
    }

    public func titleVector(for videoId: String) -> [Float]? {
        titleVector(forContentKey: contentKey(for: videoId))
    }

    public func titleVector(forContentKey contentKey: String) -> [Float]? {
        guard let offsets = offsetsByContentKey[contentKey] else { return nil }
        for off in offsets where off < records.count && records[off].kind == .titleMetadata {
            let start = off * Self.dimension
            let end = start + Self.dimension
            if start >= 0 && end <= matrix.count {
                return Array(matrix[start ..< end])
            }
        }
        return nil
    }

    public func passLevelByContentKey() -> [String: UInt8] {
        var out: [String: UInt8] = [:]
        out.reserveCapacity(offsetsByContentKey.count)
        for rec in records {
            out[rec.contentKey] = max(out[rec.contentKey] ?? 0, rec.passLevel)
        }
        return out
    }

    public func passLevelByVideoId() -> [String: UInt8] {
        let byKey = passLevelByContentKey()
        var out: [String: UInt8] = [:]
        out.reserveCapacity(bindingsByVideoId.count)
        for (videoId, binding) in bindingsByVideoId {
            if let level = byKey[binding.contentKey] {
                out[videoId] = level
            }
        }
        return out
    }

    /// Associates a `videoId` (within `sourceId`) with a shared `contentKey`.
    /// When the same file appears in multiple sources or is moved between folders,
    /// binding reuses existing vectors with zero decoding and zero duplicate storage.
    public func bindVideos(
        _ newBindings: [VideoVectorBinding],
        flushImmediately: Bool = false
    ) {
        guard !newBindings.isEmpty else { return }
        var changed = false
        for binding in newBindings {
            if let old = bindingsByVideoId[binding.videoId] {
                if old == binding { continue }
                videoIdsByContentKey[old.contentKey]?.remove(binding.videoId)
                if videoIdsByContentKey[old.contentKey]?.isEmpty == true {
                    videoIdsByContentKey.removeValue(forKey: old.contentKey)
                }
            }
            bindingsByVideoId[binding.videoId] = binding
            videoIdsByContentKey[binding.contentKey, default: []].insert(binding.videoId)
            changed = true
        }
        if changed {
            markDirtyAndMaybeFlush(immediate: flushImmediately)
        }
    }

    /// Backwards-compatible upsert keyed by `videoId` (treats `contentKey = videoId`).
    public func upsert(
        videoId: String,
        sourceId: String,
        passLevel: UInt8,
        entries: [(timestampMs: Int64, kind: VectorKind, vector: [Float])],
        preserveSpokenQuotes: Bool = true,
        flushImmediately: Bool = true
    ) {
        let key = bindingsByVideoId[videoId]?.contentKey ?? videoId
        upsert(
            contentKey: key,
            videoId: videoId,
            sourceId: sourceId,
            passLevel: passLevel,
            entries: entries,
            preserveSpokenQuotes: preserveSpokenQuotes,
            flushImmediately: flushImmediately
        )
    }

    public func upsert(
        contentKey: String,
        videoId: String,
        sourceId: String,
        passLevel: UInt8,
        entries: [(timestampMs: Int64, kind: VectorKind, vector: [Float])],
        preserveSpokenQuotes: Bool = true,
        flushImmediately: Bool = true
    ) {
        let validEntries = entries.filter { Self.isValidVector($0.vector) }
        guard !validEntries.isEmpty else { return }

        bindVideos([VideoVectorBinding(videoId: videoId, sourceId: sourceId, contentKey: contentKey)], flushImmediately: false)

        // O(k) swap-remove of only this contentKey's stale rows
        if let existingOffsets = offsetsByContentKey[contentKey], !existingOffsets.isEmpty {
            let toRemove = existingOffsets.filter { off in
                off < records.count && !(preserveSpokenQuotes && records[off].kind == .spokenQuote)
            }
            if !toRemove.isEmpty {
                removeRowsSwapLast(offsets: toRemove)
            }
        }

        // O(k) contiguous append
        records.reserveCapacity(records.count + validEntries.count)
        matrix.reserveCapacity(matrix.count + validEntries.count * Self.dimension)
        var keyOffsets = offsetsByContentKey[contentKey] ?? []
        keyOffsets.reserveCapacity(keyOffsets.count + validEntries.count)
        for item in validEntries {
            let newOffset = records.count
            matrix.append(contentsOf: Self.l2Normalize(item.vector))
            records.append(
                VectorRecord(
                    contentKey: contentKey,
                    timestampMs: item.timestampMs,
                    passLevel: passLevel,
                    kind: item.kind,
                    offset: newOffset
                )
            )
            keyOffsets.append(newOffset)
        }
        offsetsByContentKey[contentKey] = keyOffsets
        markDirtyAndMaybeFlush(immediate: flushImmediately)
    }

    private func removeRowsSwapLast(offsets: [Int]) {
        let sortedDesc = offsets.sorted(by: >)
        for idx in sortedDesc {
            guard idx >= 0 && idx < records.count else { continue }
            let removedKey = records[idx].contentKey
            let lastIdx = records.count - 1
            if idx != lastIdx {
                let moved = records[lastIdx]
                records[idx] = VectorRecord(
                    contentKey: moved.contentKey,
                    timestampMs: moved.timestampMs,
                    passLevel: moved.passLevel,
                    kind: moved.kind,
                    offset: idx
                )
                let dstStart = idx * Self.dimension
                let srcStart = lastIdx * Self.dimension
                for d in 0 ..< Self.dimension {
                    matrix[dstStart + d] = matrix[srcStart + d]
                }
                if var movedOffsets = offsetsByContentKey[moved.contentKey] {
                    if let pos = movedOffsets.firstIndex(of: lastIdx) {
                        movedOffsets[pos] = idx
                    }
                    offsetsByContentKey[moved.contentKey] = movedOffsets
                }
            }
            records.removeLast()
            matrix.removeLast(Self.dimension)
            if var remOffsets = offsetsByContentKey[removedKey] {
                remOffsets.removeAll { $0 == idx }
                if remOffsets.isEmpty {
                    offsetsByContentKey.removeValue(forKey: removedKey)
                } else {
                    offsetsByContentKey[removedKey] = remOffsets
                }
            }
        }
    }

    public func flush() {
        guard isDirty else { return }
        persist()
        isDirty = false
        pendingWritesSinceFlush = 0
    }

    private func markDirtyAndMaybeFlush(immediate: Bool) {
        isDirty = true
        pendingWritesSinceFlush += 1
        if immediate || pendingWritesSinceFlush >= Self.autoFlushBatchCount {
            flush()
        }
    }

    public func appendSpokenQuotes(
        videoId: String,
        sourceId: String,
        entries: [(timestampMs: Int64, vector: [Float])]
    ) {
        let valid = entries.filter { Self.isValidVector($0.vector) }
        guard !valid.isEmpty else { return }

        let key = bindingsByVideoId[videoId]?.contentKey ?? videoId
        bindVideos([VideoVectorBinding(videoId: videoId, sourceId: sourceId, contentKey: key)], flushImmediately: false)

        if let existing = offsetsByContentKey[key] {
            let staleQuotes = existing.filter { $0 < records.count && records[$0].kind == .spokenQuote }
            if !staleQuotes.isEmpty {
                removeRowsSwapLast(offsets: staleQuotes)
            }
        }

        let existingPass = offsetsByContentKey[key]?.first.flatMap { $0 < records.count ? records[$0].passLevel : nil } ?? Self.passFast
        var keyOffsets = offsetsByContentKey[key] ?? []
        for item in valid {
            let newOffset = records.count
            matrix.append(contentsOf: Self.l2Normalize(item.vector))
            records.append(
                VectorRecord(
                    contentKey: key,
                    timestampMs: item.timestampMs,
                    passLevel: existingPass,
                    kind: .spokenQuote,
                    offset: newOffset
                )
            )
            keyOffsets.append(newOffset)
        }
        offsetsByContentKey[key] = keyOffsets
        isDirty = false
        pendingWritesSinceFlush = 0
        persist()
    }

    /// Prunes bindings for deleted `videoId`s and only removes underlying vector rows
    /// for a `contentKey` once zero active `videoId` bindings still reference it.
    public func pruneDeleted(validVideoIds: Set<String>) {
        var changed = false
        let staleVideoIds = bindingsByVideoId.keys.filter { !validVideoIds.contains($0) }
        for vid in staleVideoIds {
            if let removed = bindingsByVideoId.removeValue(forKey: vid) {
                videoIdsByContentKey[removed.contentKey]?.remove(vid)
                if videoIdsByContentKey[removed.contentKey]?.isEmpty == true {
                    videoIdsByContentKey.removeValue(forKey: removed.contentKey)
                }
                changed = true
            }
        }

        let orphanedKeys = offsetsByContentKey.keys.filter { key in
            guard let vids = videoIdsByContentKey[key] else { return true }
            return vids.isEmpty
        }
        if !orphanedKeys.isEmpty {
            var toRemove: [Int] = []
            for key in orphanedKeys {
                if let offs = offsetsByContentKey[key] {
                    toRemove.append(contentsOf: offs)
                }
            }
            removeRowsSwapLast(offsets: toRemove)
            changed = true
        }

        if changed {
            isDirty = false
            pendingWritesSinceFlush = 0
            persist()
        }
    }

    public func clear() {
        records = []
        matrix = []
        offsetsByContentKey = [:]
        bindingsByVideoId = [:]
        videoIdsByContentKey = [:]
        isDirty = false
        pendingWritesSinceFlush = 0
        try? FileManager.default.removeItem(at: schemaURL)
        try? FileManager.default.removeItem(at: metaURL)
        try? FileManager.default.removeItem(at: bindingsURL)
        try? FileManager.default.removeItem(at: matrixURL)
    }

    public func search(
        queryVector: [Float],
        activeSourceId: String?,
        lockedSourceIds: Set<String>,
        excludeVideoId: String? = nil,
        queryIsText: Bool = true,
        minScore: Float = 0.15,
        limit: Int = 60
    ) -> [VisualSearchHit] {
        guard !records.isEmpty, Self.isValidVector(queryVector) else { return [] }
        let normalizedQuery = Self.l2Normalize(queryVector)
        let rowCount = records.count
        var scores = [Float](repeating: 0, count: rowCount)

        // Exact batched cosine similarity via Apple Accelerate BLAS over deduplicated matrix
        matrix.withUnsafeBufferPointer { matPtr in
            normalizedQuery.withUnsafeBufferPointer { qPtr in
                scores.withUnsafeMutableBufferPointer { outPtr in
                    cblas_sgemv(
                        CblasRowMajor,
                        CblasNoTrans,
                        Int32(rowCount),
                        Int32(Self.dimension),
                        1.0,
                        matPtr.baseAddress!,
                        Int32(Self.dimension),
                        qPtr.baseAddress!,
                        1,
                        0.0,
                        outPtr.baseAddress!,
                        1
                    )
                }
            }
        }

        // Pre-resolve allowed bindings per contentKey (strict Locked Vault & activeSource isolation)
        let excludedContentKey = excludeVideoId.flatMap { bindingsByVideoId[$0]?.contentKey }
        var allowedBindingsByKey: [String: [VideoVectorBinding]] = [:]
        allowedBindingsByKey.reserveCapacity(videoIdsByContentKey.count)
        for (key, vids) in videoIdsByContentKey {
            if let excludedContentKey, key == excludedContentKey, excludeVideoId != nil {
                // If searching similar to a video, skip identical copies of that same content
                // so "Find Similar" returns genuinely different videos.
                continue
            }
            var allowed: [VideoVectorBinding] = []
            for vid in vids {
                guard vid != excludeVideoId, let b = bindingsByVideoId[vid] else { continue }
                if lockedSourceIds.contains(b.sourceId) { continue }
                if let activeSourceId, b.sourceId != activeSourceId { continue }
                allowed.append(b)
            }
            if !allowed.isEmpty {
                allowedBindingsByKey[key] = allowed
            }
        }
        guard !allowedBindingsByKey.isEmpty else { return [] }

        struct ContentAcc {
            var bestVisualScore: Float = -.infinity
            var bestVisualTimestampMs: Int64 = 0
            var bestVisualKind: VectorKind = .deepSceneFrame
            var bestSpokenScore: Float = -.infinity
            var bestSpokenTimestampMs: Int64 = 0
            var bestTitleScore: Float = -.infinity
        }

        var accByKey: [String: ContentAcc] = [:]
        accByKey.reserveCapacity(min(allowedBindingsByKey.count, limit * 4))

        for i in 0 ..< rowCount {
            let score = scores[i]
            if !score.isFinite { continue }
            let rec = records[i]
            guard allowedBindingsByKey[rec.contentKey] != nil else { continue }

            var acc = accByKey[rec.contentKey] ?? ContentAcc()
            switch rec.kind {
            case .deepSceneFrame, .thumbnail, .temporalClip:
                let better = score > acc.bestVisualScore + 0.005
                    || (rec.kind == .deepSceneFrame && acc.bestVisualKind != .deepSceneFrame && score >= acc.bestVisualScore - 0.01)
                if better {
                    acc.bestVisualScore = score
                    acc.bestVisualTimestampMs = rec.timestampMs
                    acc.bestVisualKind = rec.kind
                }
            case .spokenQuote:
                if queryIsText && score > acc.bestSpokenScore {
                    acc.bestSpokenScore = score
                    acc.bestSpokenTimestampMs = rec.timestampMs
                }
            case .titleMetadata:
                if queryIsText && score > acc.bestTitleScore {
                    acc.bestTitleScore = score
                }
            }
            accByKey[rec.contentKey] = acc
        }

        let spokenMinThreshold: Float = 0.56
        let titleOnlyMinThreshold: Float = 0.62

        var results: [VisualSearchHit] = []
        results.reserveCapacity(accByKey.count)

        for (contentKey, acc) in accByKey {
            guard let targets = allowedBindingsByKey[contentKey] else { continue }

            let resolved: (score: Float, timestampMs: Int64, kind: VectorKind)?
            if !queryIsText {
                if acc.bestVisualScore >= minScore {
                    resolved = (min(max(acc.bestVisualScore, 0), 1), acc.bestVisualTimestampMs, acc.bestVisualKind)
                } else {
                    resolved = nil
                }
            } else {
                let hasVisual = acc.bestVisualScore >= minScore
                let hasSpoken = acc.bestSpokenScore >= spokenMinThreshold
                let hasStrongTitle = acc.bestTitleScore >= titleOnlyMinThreshold

                if !hasVisual && !hasSpoken && !hasStrongTitle {
                    resolved = nil
                } else {
                    let calibratedSpoken: Float = hasSpoken
                        ? 0.20 + min(max((acc.bestSpokenScore - spokenMinThreshold) / 0.34, 0), 1) * 0.18
                        : -.infinity

                    let titleBoost: Float = acc.bestTitleScore > 0.48
                        ? min(max((acc.bestTitleScore - 0.48) / 0.37, 0), 1) * 0.035
                        : 0

                    if hasVisual {
                        let visualFinal = acc.bestVisualScore + titleBoost
                        if calibratedSpoken > visualFinal + 0.03 {
                            resolved = (min(max(calibratedSpoken, 0), 1), acc.bestSpokenTimestampMs, .spokenQuote)
                        } else {
                            resolved = (min(max(visualFinal, 0), 1), acc.bestVisualTimestampMs, acc.bestVisualKind)
                        }
                    } else if hasSpoken {
                        resolved = (min(max(calibratedSpoken, 0), 1), acc.bestSpokenTimestampMs, .spokenQuote)
                    } else {
                        let calibratedTitle = 0.14 + min(max((acc.bestTitleScore - titleOnlyMinThreshold) / 0.33, 0), 1) * 0.08
                        resolved = (min(max(calibratedTitle, 0), 1), -1, .titleMetadata)
                    }
                }
            }

            guard let resolved else { continue }
            for binding in targets {
                results.append(
                    VisualSearchHit(
                        videoId: binding.videoId,
                        score: resolved.score,
                        matchedTimestampMs: resolved.timestampMs,
                        kind: resolved.kind
                    )
                )
            }
        }

        return results
            .sorted { $0.score > $1.score }
            .prefix(limit)
            .map { $0 }
    }

    public func searchWithinVideo(
        videoId: String,
        queryVector: [Float],
        minScore: Float = 0.14,
        limit: Int = 20
    ) -> [VisualSearchHit] {
        guard !records.isEmpty, Self.isValidVector(queryVector) else { return [] }
        let normalizedQuery = Self.l2Normalize(queryVector)
        let key = contentKey(for: videoId)
        let candidateOffsets = offsetsByContentKey[key] ?? []
        let matchingRecords = candidateOffsets.compactMap { off -> VectorRecord? in
            guard off < records.count else { return nil }
            let rec = records[off]
            guard (rec.kind == .deepSceneFrame || rec.kind == .temporalClip || rec.kind == .spokenQuote) && rec.timestampMs >= 0 else { return nil }
            return rec
        }
        guard !matchingRecords.isEmpty else { return [] }

        let spokenMin: Float = 0.55
        var hits: [VisualSearchHit] = []
        for rec in matchingRecords {
            let start = rec.offset * Self.dimension
            var dot: Float = 0
            matrix.withUnsafeBufferPointer { matPtr in
                normalizedQuery.withUnsafeBufferPointer { qPtr in
                    vDSP_dotpr(matPtr.baseAddress! + start, 1, qPtr.baseAddress!, 1, &dot, vDSP_Length(Self.dimension))
                }
            }
            guard dot.isFinite else { continue }
            if rec.kind == .spokenQuote {
                if dot >= spokenMin {
                    let calibrated = 0.20 + min(max((dot - spokenMin) / 0.35, 0), 1) * 0.18
                    hits.append(
                        VisualSearchHit(
                            videoId: videoId,
                            score: calibrated,
                            matchedTimestampMs: rec.timestampMs,
                            kind: rec.kind
                        )
                    )
                }
            } else if dot >= minScore {
                hits.append(
                    VisualSearchHit(
                        videoId: videoId,
                        score: dot,
                        matchedTimestampMs: rec.timestampMs,
                        kind: rec.kind
                    )
                )
            }
        }
        return hits.sorted { $0.score > $1.score }.prefix(limit).map { $0 }
    }

    public func representativeVector(for videoId: String) -> [Float]? {
        let key = contentKey(for: videoId)
        let offsets = offsetsByContentKey[key] ?? []
        var recs: [VectorRecord] = []
        recs.reserveCapacity(offsets.count)
        for off in offsets where off >= 0 && off < records.count {
            recs.append(records[off])
        }
        let preferred = recs.first { $0.kind == .temporalClip }
            ?? recs.first { $0.kind == .thumbnail }
            ?? recs.first { $0.kind == .deepSceneFrame }
        guard let rec = preferred else { return nil }
        let start = rec.offset * Self.dimension
        return Array(matrix[start ..< (start + Self.dimension)])
    }

    public func extractVisualSceneChapters(videoId: String, durationMs: Int64) -> [ChapterMarker] {
        let key = contentKey(for: videoId)
        let offsets = offsetsByContentKey[key] ?? []
        var frames: [VectorRecord] = []
        frames.reserveCapacity(offsets.count)
        for off in offsets where off >= 0 && off < records.count {
            let rec = records[off]
            if rec.kind == .deepSceneFrame && rec.timestampMs >= 0 {
                frames.append(rec)
            }
        }
        frames.sort { $0.timestampMs < $1.timestampMs }
        guard frames.count >= 3 else { return [] }

        var chapters: [ChapterMarker] = [ChapterMarker(startMs: 0, title: "Scene 1", isAIGenerated: true)]
        var prevOffset = frames[0].offset
        var lastBoundaryMs: Int64 = 0

        for idx in 1 ..< frames.count {
            let cur = frames[idx]
            let sim = cosineAt(offsetA: prevOffset, offsetB: cur.offset)
            if sim < 0.78 && (cur.timestampMs - lastBoundaryMs) >= 12_000 && (durationMs <= 0 || cur.timestampMs < durationMs - 5_000) {
                chapters.append(
                    ChapterMarker(
                        startMs: cur.timestampMs,
                        title: "Scene \(chapters.count + 1)",
                        isAIGenerated: true
                    )
                )
                lastBoundaryMs = cur.timestampMs
            }
            prevOffset = cur.offset
        }
        return chapters.count >= 2 ? chapters : []
    }

    public func findPerceptualDuplicates(
        validVideoIds: Set<String>,
        minSimilarity: Float = 0.96
    ) -> [(videoIds: [String], similarity: Float)] {
        var repByVideo: [(videoId: String, offset: Int)] = []
        var seenVideos: Set<String> = []
        for vid in validVideoIds {
            guard seenVideos.insert(vid).inserted else { continue }
            let key = contentKey(for: vid)
            guard let offsets = offsetsByContentKey[key] else { continue }
            var rep: VectorRecord?
            for off in offsets where off >= 0 && off < records.count {
                let rec = records[off]
                if rec.kind == .thumbnail || rec.kind == .temporalClip || rec.kind == .deepSceneFrame {
                    rep = rec
                    break
                }
            }
            if let rep {
                repByVideo.append((vid, rep.offset))
            }
        }
        guard repByVideo.count >= 2 else { return [] }

        var parent = Array(0 ..< repByVideo.count)
        func find(_ x: Int) -> Int {
            var cur = x
            while parent[cur] != cur {
                parent[cur] = parent[parent[cur]]
                cur = parent[cur]
            }
            return cur
        }

        var maxSimForRoot: [Int: Float] = [:]
        for i in 0 ..< repByVideo.count {
            for j in (i + 1) ..< repByVideo.count {
                let sim = repByVideo[i].offset == repByVideo[j].offset
                    ? 1.0
                    : cosineAt(offsetA: repByVideo[i].offset, offsetB: repByVideo[j].offset)
                if sim >= minSimilarity {
                    let ri = find(i)
                    let rj = find(j)
                    if ri != rj {
                        parent[rj] = ri
                    }
                    let root = find(i)
                    maxSimForRoot[root] = max(maxSimForRoot[root] ?? sim, sim)
                }
            }
        }

        var groups: [Int: [String]] = [:]
        for idx in 0 ..< repByVideo.count {
            groups[find(idx), default: []].append(repByVideo[idx].videoId)
        }
        return groups.compactMap { root, ids in
            guard ids.count >= 2 else { return nil }
            return (ids, maxSimForRoot[root] ?? minSimilarity)
        }.sorted { $0.similarity > $1.similarity }
    }

    /// Detects shorter clips whose indexed scene frames are contained inside a longer video.
    public func findContainedClipPairs(
        durationsByVideoId: [String: Int64],
        minFrameSimilarity: Float = 0.94,
        minContainmentFraction: Double = 0.78
    ) -> [(longerVideoId: String, shorterVideoId: String, similarity: Float)] {
        var scenesByVideo: [String: [Int]] = [:]
        for vid in durationsByVideoId.keys {
            let key = contentKey(for: vid)
            let offs = (offsetsByContentKey[key] ?? []).filter { $0 < records.count && records[$0].kind == .deepSceneFrame }
            if offs.count >= 2 {
                scenesByVideo[vid] = offs
            }
        }
        guard scenesByVideo.count >= 2 else { return [] }

        let sortedByDuration = scenesByVideo.keys.sorted {
            (durationsByVideoId[$0] ?? 0) > (durationsByVideoId[$1] ?? 0)
        }

        var pairs: [(String, String, Float)] = []
        for i in 0 ..< sortedByDuration.count {
            let longId = sortedByDuration[i]
            let longDur = durationsByVideoId[longId] ?? 0
            guard longDur >= 10_000, let longOffsets = scenesByVideo[longId] else { continue }

            for j in (i + 1) ..< sortedByDuration.count {
                let shortId = sortedByDuration[j]
                let shortDur = durationsByVideoId[shortId] ?? 0
                guard shortDur >= 2_000, Double(shortDur) <= Double(longDur) * 0.78,
                      let shortOffsets = scenesByVideo[shortId]
                else { continue }

                var matched = 0
                var simSum: Float = 0
                for sOff in shortOffsets {
                    var best: Float = -1
                    for lOff in longOffsets {
                        let sim = cosineAt(offsetA: sOff, offsetB: lOff)
                        if sim > best { best = sim }
                    }
                    if best >= minFrameSimilarity {
                        matched += 1
                        simSum += best
                    }
                }
                let frac = Double(matched) / Double(shortOffsets.count)
                if frac >= minContainmentFraction && matched >= 2 {
                    pairs.append((longId, shortId, simSum / Float(matched)))
                }
            }
        }
        return pairs
    }

    public static func isValidVector(_ v: [Float]) -> Bool {
        guard v.count == Self.dimension else { return false }
        var sumSq: Float = 0
        for x in v {
            if !x.isFinite { return false }
            sumSq += x * x
        }
        return sumSq.isFinite && sumSq > 1e-12
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count && !a.isEmpty else { return 0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return dot
    }

    public static func l2Normalize(_ v: [Float]) -> [Float] {
        guard !v.isEmpty else { return v }
        var sumSq: Float = 0
        vDSP_svesq(v, 1, &sumSq, vDSP_Length(v.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-8 else { return v }
        var inv = 1.0 / norm
        var out = [Float](repeating: 0, count: v.count)
        vDSP_vsmul(v, 1, &inv, &out, 1, vDSP_Length(v.count))
        return out
    }

    private func cosineAt(offsetA: Int, offsetB: Int) -> Float {
        let aStart = offsetA * Self.dimension
        let bStart = offsetB * Self.dimension
        var dot: Float = 0
        matrix.withUnsafeBufferPointer { ptr in
            vDSP_dotpr(ptr.baseAddress! + aStart, 1, ptr.baseAddress! + bStart, 1, &dot, vDSP_Length(Self.dimension))
        }
        return dot
    }

    private func persist() {
        let header = VectorIndexSchemaHeader(schemaVersion: Self.currentSchemaVersion, dimension: Self.dimension)
        if let schemaData = try? JSONEncoder().encode(header) {
            try? schemaData.write(to: schemaURL, options: .atomic)
        }
        if let metaData = try? JSONEncoder().encode(records) {
            try? metaData.write(to: metaURL, options: .atomic)
        }
        let sortedBindings = Array(bindingsByVideoId.values)
        if let bindData = try? JSONEncoder().encode(sortedBindings) {
            try? bindData.write(to: bindingsURL, options: .atomic)
        }
        let vecData = matrix.withUnsafeBufferPointer { Data(buffer: $0) }
        try? vecData.write(to: matrixURL, options: .atomic)
    }
}
