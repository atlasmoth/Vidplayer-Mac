import Accelerate
import Foundation
import VidplayerModels

public struct VectorRecord: Codable, Sendable {
    public let videoId: String
    public let sourceId: String
    public let timestampMs: Int64
    public let passLevel: UInt8
    public let kind: VectorKind
    public let offset: Int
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
    public static let passFast: UInt8 = 1
    public static let passDeep: UInt8 = 2

    private let metaURL: URL
    private let matrixURL: URL
    private var records: [VectorRecord] = []
    private var matrix: [Float] = []
    private var offsetsByVideoId: [String: [Int]] = [:]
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
        self.metaURL = dir.appendingPathComponent("records.json")
        self.matrixURL = dir.appendingPathComponent("vectors.f32")

        if let metaData = try? Data(contentsOf: metaURL),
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
                    index[rec.videoId, default: []].append(rec.offset)
                }
                self.offsetsByVideoId = index
            }
        }
    }

    public func stats() -> VectorIndexStats {
        VectorIndexStats(indexedVideos: offsetsByVideoId.count, totalEmbeddings: records.count)
    }

    public func titleVector(for videoId: String) -> [Float]? {
        guard let offsets = offsetsByVideoId[videoId] else { return nil }
        for off in offsets where off < records.count && records[off].kind == .titleMetadata {
            let start = off * Self.dimension
            let end = start + Self.dimension
            if start >= 0 && end <= matrix.count {
                return Array(matrix[start ..< end])
            }
        }
        return nil
    }

    public func passLevelByVideoId() -> [String: UInt8] {
        var out: [String: UInt8] = [:]
        out.reserveCapacity(offsetsByVideoId.count)
        for rec in records {
            out[rec.videoId] = max(out[rec.videoId] ?? 0, rec.passLevel)
        }
        return out
    }

    public func upsert(
        videoId: String,
        sourceId: String,
        passLevel: UInt8,
        entries: [(timestampMs: Int64, kind: VectorKind, vector: [Float])],
        preserveSpokenQuotes: Bool = true,
        flushImmediately: Bool = true
    ) {
        let validEntries = entries.filter { Self.isValidVector($0.vector) }
        guard !validEntries.isEmpty else { return }

        // O(k) swap-remove of only this video's stale rows (no full-matrix O(N) copy!)
        if let existingOffsets = offsetsByVideoId[videoId], !existingOffsets.isEmpty {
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
        var vidOffsets = offsetsByVideoId[videoId] ?? []
        vidOffsets.reserveCapacity(vidOffsets.count + validEntries.count)
        for item in validEntries {
            let newOffset = records.count
            matrix.append(contentsOf: Self.l2Normalize(item.vector))
            records.append(
                VectorRecord(
                    videoId: videoId,
                    sourceId: sourceId,
                    timestampMs: item.timestampMs,
                    passLevel: passLevel,
                    kind: item.kind,
                    offset: newOffset
                )
            )
            vidOffsets.append(newOffset)
        }
        offsetsByVideoId[videoId] = vidOffsets
        markDirtyAndMaybeFlush(immediate: flushImmediately)
    }

    private func removeRowsSwapLast(offsets: [Int]) {
        let sortedDesc = offsets.sorted(by: >)
        for idx in sortedDesc {
            guard idx >= 0 && idx < records.count else { continue }
            let removedVideoId = records[idx].videoId
            let lastIdx = records.count - 1
            if idx != lastIdx {
                let moved = records[lastIdx]
                records[idx] = VectorRecord(
                    videoId: moved.videoId,
                    sourceId: moved.sourceId,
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
                if var movedOffsets = offsetsByVideoId[moved.videoId] {
                    if let pos = movedOffsets.firstIndex(of: lastIdx) {
                        movedOffsets[pos] = idx
                    }
                    offsetsByVideoId[moved.videoId] = movedOffsets
                }
            }
            records.removeLast()
            matrix.removeLast(Self.dimension)
            if var remOffsets = offsetsByVideoId[removedVideoId] {
                remOffsets.removeAll { $0 == idx }
                if remOffsets.isEmpty {
                    offsetsByVideoId.removeValue(forKey: removedVideoId)
                } else {
                    offsetsByVideoId[removedVideoId] = remOffsets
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

        if let existing = offsetsByVideoId[videoId] {
            let staleQuotes = existing.filter { $0 < records.count && records[$0].kind == .spokenQuote }
            if !staleQuotes.isEmpty {
                removeRowsSwapLast(offsets: staleQuotes)
            }
        }

        let existingPass = offsetsByVideoId[videoId]?.first.flatMap { $0 < records.count ? records[$0].passLevel : nil } ?? Self.passFast
        var vidOffsets = offsetsByVideoId[videoId] ?? []
        for item in valid {
            let newOffset = records.count
            matrix.append(contentsOf: Self.l2Normalize(item.vector))
            records.append(
                VectorRecord(
                    videoId: videoId,
                    sourceId: sourceId,
                    timestampMs: item.timestampMs,
                    passLevel: existingPass,
                    kind: .spokenQuote,
                    offset: newOffset
                )
            )
            vidOffsets.append(newOffset)
        }
        offsetsByVideoId[videoId] = vidOffsets
        isDirty = false
        pendingWritesSinceFlush = 0
        persist()
    }

    public func pruneDeleted(validVideoIds: Set<String>) {
        let staleVideoIds = offsetsByVideoId.keys.filter { !validVideoIds.contains($0) }
        guard !staleVideoIds.isEmpty else { return }
        var toRemove: [Int] = []
        for vid in staleVideoIds {
            if let offs = offsetsByVideoId[vid] {
                toRemove.append(contentsOf: offs)
            }
        }
        removeRowsSwapLast(offsets: toRemove)
        isDirty = false
        pendingWritesSinceFlush = 0
        persist()
    }

    public func clear() {
        records = []
        matrix = []
        offsetsByVideoId = [:]
        isDirty = false
        pendingWritesSinceFlush = 0
        try? FileManager.default.removeItem(at: metaURL)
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

        // Exact batched cosine similarity via Apple Accelerate BLAS (AMX-accelerated on Apple Silicon)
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

        // Separate visual, spoken-quote, and title modalities so Clipstral's text-to-text cosine
        // band (0.45-0.85) never drowns out text-to-image scene matches (0.14-0.34) or erases timestamps.
        struct VideoAcc {
            var bestVisualScore: Float = -.infinity
            var bestVisualTimestampMs: Int64 = 0
            var bestVisualKind: VectorKind = .deepSceneFrame
            var bestSpokenScore: Float = -.infinity
            var bestSpokenTimestampMs: Int64 = 0
            var bestTitleScore: Float = -.infinity
        }

        var accByVideo: [String: VideoAcc] = [:]
        accByVideo.reserveCapacity(min(rowCount, limit * 4))

        for i in 0 ..< rowCount {
            let score = scores[i]
            if !score.isFinite { continue }
            let rec = records[i]
            if rec.videoId == excludeVideoId { continue }
            if lockedSourceIds.contains(rec.sourceId) { continue }
            if let activeSourceId, rec.sourceId != activeSourceId { continue }

            var acc = accByVideo[rec.videoId] ?? VideoAcc()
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
            accByVideo[rec.videoId] = acc
        }

        let spokenMinThreshold: Float = 0.56
        let titleOnlyMinThreshold: Float = 0.62

        var results: [VisualSearchHit] = []
        results.reserveCapacity(accByVideo.count)

        for (videoId, acc) in accByVideo {
            if !queryIsText {
                guard acc.bestVisualScore >= minScore else { continue }
                results.append(
                    VisualSearchHit(
                        videoId: videoId,
                        score: min(max(acc.bestVisualScore, 0), 1),
                        matchedTimestampMs: acc.bestVisualTimestampMs,
                        kind: acc.bestVisualKind
                    )
                )
                continue
            }

            let hasVisual = acc.bestVisualScore >= minScore
            let hasSpoken = acc.bestSpokenScore >= spokenMinThreshold
            let hasStrongTitle = acc.bestTitleScore >= titleOnlyMinThreshold

            guard hasVisual || hasSpoken || hasStrongTitle else { continue }

            let calibratedSpoken: Float = hasSpoken
                ? 0.20 + min(max((acc.bestSpokenScore - spokenMinThreshold) / 0.34, 0), 1) * 0.18
                : -.infinity

            let titleBoost: Float = acc.bestTitleScore > 0.48
                ? min(max((acc.bestTitleScore - 0.48) / 0.37, 0), 1) * 0.035
                : 0

            if hasVisual {
                let visualFinal = acc.bestVisualScore + titleBoost
                if calibratedSpoken > visualFinal + 0.03 {
                    results.append(
                        VisualSearchHit(
                            videoId: videoId,
                            score: min(max(calibratedSpoken, 0), 1),
                            matchedTimestampMs: acc.bestSpokenTimestampMs,
                            kind: .spokenQuote
                        )
                    )
                } else {
                    results.append(
                        VisualSearchHit(
                            videoId: videoId,
                            score: min(max(visualFinal, 0), 1),
                            matchedTimestampMs: acc.bestVisualTimestampMs,
                            kind: acc.bestVisualKind
                        )
                    )
                }
            } else if hasSpoken {
                results.append(
                    VisualSearchHit(
                        videoId: videoId,
                        score: min(max(calibratedSpoken, 0), 1),
                        matchedTimestampMs: acc.bestSpokenTimestampMs,
                        kind: .spokenQuote
                    )
                )
            } else if hasStrongTitle {
                let calibratedTitle = 0.14 + min(max((acc.bestTitleScore - titleOnlyMinThreshold) / 0.33, 0), 1) * 0.08
                results.append(
                    VisualSearchHit(
                        videoId: videoId,
                        score: min(max(calibratedTitle, 0), 1),
                        matchedTimestampMs: -1,
                        kind: .titleMetadata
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
        let candidateOffsets = offsetsByVideoId[videoId] ?? []
        let matchingRecords = candidateOffsets.compactMap { off -> VectorRecord? in
            guard off < records.count else { return nil }
            let rec = records[off]
            guard (rec.kind == .deepSceneFrame || rec.kind == .spokenQuote) && rec.timestampMs >= 0 else { return nil }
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
                            videoId: rec.videoId,
                            score: calibrated,
                            matchedTimestampMs: rec.timestampMs,
                            kind: rec.kind
                        )
                    )
                }
            } else if dot >= minScore {
                hits.append(
                    VisualSearchHit(
                        videoId: rec.videoId,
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
        let preferred = records.first { $0.videoId == videoId && $0.kind == .temporalClip }
            ?? records.first { $0.videoId == videoId && $0.kind == .thumbnail }
            ?? records.first { $0.videoId == videoId && $0.kind == .deepSceneFrame }
        guard let rec = preferred else { return nil }
        let start = rec.offset * Self.dimension
        return Array(matrix[start ..< (start + Self.dimension)])
    }

    public func extractVisualSceneChapters(videoId: String, durationMs: Int64) -> [ChapterMarker] {
        let frames = records
            .filter { $0.videoId == videoId && $0.kind == .deepSceneFrame && $0.timestampMs >= 0 }
            .sorted { $0.timestampMs < $1.timestampMs }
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
        var seen: Set<String> = []
        for rec in records where validVideoIds.contains(rec.videoId) {
            if rec.kind == .thumbnail || rec.kind == .temporalClip {
                if seen.insert(rec.videoId).inserted {
                    repByVideo.append((rec.videoId, rec.offset))
                }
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
                let sim = cosineAt(offsetA: repByVideo[i].offset, offsetB: repByVideo[j].offset)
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
        for rec in records where rec.kind == .deepSceneFrame && durationsByVideoId[rec.videoId] != nil {
            scenesByVideo[rec.videoId, default: []].append(rec.offset)
        }
        let candidates = scenesByVideo.filter { $0.value.count >= 2 }
        guard candidates.count >= 2 else { return [] }

        let sortedByDuration = candidates.keys.sorted {
            (durationsByVideoId[$0] ?? 0) > (durationsByVideoId[$1] ?? 0)
        }

        var pairs: [(String, String, Float)] = []
        for i in 0 ..< sortedByDuration.count {
            let longId = sortedByDuration[i]
            let longDur = durationsByVideoId[longId] ?? 0
            guard longDur >= 10_000, let longOffsets = candidates[longId] else { continue }

            for j in (i + 1) ..< sortedByDuration.count {
                let shortId = sortedByDuration[j]
                let shortDur = durationsByVideoId[shortId] ?? 0
                guard shortDur >= 2_000, Double(shortDur) <= Double(longDur) * 0.78,
                      let shortOffsets = candidates[shortId]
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
        if let metaData = try? JSONEncoder().encode(records) {
            try? metaData.write(to: metaURL, options: .atomic)
        }
        let vecData = matrix.withUnsafeBufferPointer { Data(buffer: $0) }
        try? vecData.write(to: matrixURL, options: .atomic)
    }
}
