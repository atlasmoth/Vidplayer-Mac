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
    private var uniqueVideoIds: Set<String> = []
    private var isDirty = false
    private var pendingWritesSinceFlush = 0
    private static let autoFlushBatchCount = 12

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
                self.uniqueVideoIds = Set(decoded.map(\.videoId))
            }
        }
    }

    public func stats() -> VectorIndexStats {
        VectorIndexStats(indexedVideos: uniqueVideoIds.count, totalEmbeddings: records.count)
    }

    public func titleVector(for videoId: String) -> [Float]? {
        guard let rec = records.first(where: { $0.videoId == videoId && $0.kind == .titleMetadata }) else {
            return nil
        }
        let start = rec.offset * Self.dimension
        let end = start + Self.dimension
        guard start >= 0, end <= matrix.count else { return nil }
        return Array(matrix[start ..< end])
    }

    public func passLevelByVideoId() -> [String: UInt8] {
        var out: [String: UInt8] = [:]
        out.reserveCapacity(uniqueVideoIds.count)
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

        // O(k) fast append path when this video has no existing rows to replace
        if !uniqueVideoIds.contains(videoId) {
            records.reserveCapacity(records.count + validEntries.count)
            matrix.reserveCapacity(matrix.count + validEntries.count * Self.dimension)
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
            }
            uniqueVideoIds.insert(videoId)
            markDirtyAndMaybeFlush(immediate: flushImmediately)
            return
        }

        var keptRecords: [VectorRecord] = []
        var keptMatrix: [Float] = []
        keptRecords.reserveCapacity(records.count + validEntries.count)
        keptMatrix.reserveCapacity((records.count + validEntries.count) * Self.dimension)

        for rec in records {
            let isTarget = rec.videoId == videoId
            let shouldDrop = isTarget && !(preserveSpokenQuotes && rec.kind == .spokenQuote)
            if shouldDrop { continue }
            let newOffset = keptRecords.count
            let start = rec.offset * Self.dimension
            keptMatrix.append(contentsOf: matrix[start ..< (start + Self.dimension)])
            keptRecords.append(
                VectorRecord(
                    videoId: rec.videoId,
                    sourceId: rec.sourceId,
                    timestampMs: rec.timestampMs,
                    passLevel: rec.passLevel,
                    kind: rec.kind,
                    offset: newOffset
                )
            )
        }

        for item in validEntries {
            let newOffset = keptRecords.count
            keptMatrix.append(contentsOf: Self.l2Normalize(item.vector))
            keptRecords.append(
                VectorRecord(
                    videoId: videoId,
                    sourceId: sourceId,
                    timestampMs: item.timestampMs,
                    passLevel: passLevel,
                    kind: item.kind,
                    offset: newOffset
                )
            )
        }

        records = keptRecords
        matrix = keptMatrix
        uniqueVideoIds.insert(videoId)
        markDirtyAndMaybeFlush(immediate: flushImmediately)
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

        var keptRecords: [VectorRecord] = []
        var keptMatrix: [Float] = []
        keptRecords.reserveCapacity(records.count + valid.count)
        keptMatrix.reserveCapacity((records.count + valid.count) * Self.dimension)

        for rec in records {
            if rec.videoId == videoId && rec.kind == .spokenQuote { continue }
            let newOffset = keptRecords.count
            let start = rec.offset * Self.dimension
            keptMatrix.append(contentsOf: matrix[start ..< (start + Self.dimension)])
            keptRecords.append(
                VectorRecord(
                    videoId: rec.videoId,
                    sourceId: rec.sourceId,
                    timestampMs: rec.timestampMs,
                    passLevel: rec.passLevel,
                    kind: rec.kind,
                    offset: newOffset
                )
            )
        }

        let existingPass = records.first(where: { $0.videoId == videoId })?.passLevel ?? Self.passFast
        for item in valid {
            let newOffset = keptRecords.count
            keptMatrix.append(contentsOf: Self.l2Normalize(item.vector))
            keptRecords.append(
                VectorRecord(
                    videoId: videoId,
                    sourceId: sourceId,
                    timestampMs: item.timestampMs,
                    passLevel: existingPass,
                    kind: .spokenQuote,
                    offset: newOffset
                )
            )
        }

        records = keptRecords
        matrix = keptMatrix
        uniqueVideoIds.insert(videoId)
        persist()
    }

    public func pruneDeleted(validVideoIds: Set<String>) {
        guard records.contains(where: { !validVideoIds.contains($0.videoId) }) else { return }
        var keptRecords: [VectorRecord] = []
        var keptMatrix: [Float] = []
        for rec in records where validVideoIds.contains(rec.videoId) {
            let newOffset = keptRecords.count
            let start = rec.offset * Self.dimension
            keptMatrix.append(contentsOf: matrix[start ..< (start + Self.dimension)])
            keptRecords.append(
                VectorRecord(
                    videoId: rec.videoId,
                    sourceId: rec.sourceId,
                    timestampMs: rec.timestampMs,
                    passLevel: rec.passLevel,
                    kind: rec.kind,
                    offset: newOffset
                )
            )
        }
        records = keptRecords
        matrix = keptMatrix
        uniqueVideoIds = Set(keptRecords.map(\.videoId))
        isDirty = false
        pendingWritesSinceFlush = 0
        persist()
    }

    public func clear() {
        records = []
        matrix = []
        uniqueVideoIds = []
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
        minScore: Float = 0.22,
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

        var bestByVideo: [String: VisualSearchHit] = [:]
        for i in 0 ..< rowCount {
            let score = scores[i]
            if !score.isFinite || score < minScore { continue }
            let rec = records[i]
            if rec.videoId == excludeVideoId { continue }
            if lockedSourceIds.contains(rec.sourceId) { continue }
            if let activeSourceId, rec.sourceId != activeSourceId { continue }

            let hit = VisualSearchHit(
                videoId: rec.videoId,
                score: score,
                matchedTimestampMs: rec.timestampMs,
                kind: rec.kind
            )
            if let existing = bestByVideo[rec.videoId] {
                if hit.score > existing.score {
                    bestByVideo[rec.videoId] = hit
                }
            } else {
                bestByVideo[rec.videoId] = hit
            }
        }

        return bestByVideo.values
            .sorted { $0.score > $1.score }
            .prefix(limit)
            .map { $0 }
    }

    public func searchWithinVideo(
        videoId: String,
        queryVector: [Float],
        minScore: Float = 0.20,
        limit: Int = 20
    ) -> [VisualSearchHit] {
        guard !records.isEmpty, Self.isValidVector(queryVector) else { return [] }
        let normalizedQuery = Self.l2Normalize(queryVector)
        let matchingRecords = records.filter {
            $0.videoId == videoId && ($0.kind == .deepSceneFrame || $0.kind == .spokenQuote) && $0.timestampMs >= 0
        }
        guard !matchingRecords.isEmpty else { return [] }

        var hits: [VisualSearchHit] = []
        for rec in matchingRecords {
            let start = rec.offset * Self.dimension
            var dot: Float = 0
            matrix.withUnsafeBufferPointer { matPtr in
                normalizedQuery.withUnsafeBufferPointer { qPtr in
                    vDSP_dotpr(matPtr.baseAddress! + start, 1, qPtr.baseAddress!, 1, &dot, vDSP_Length(Self.dimension))
                }
            }
            if dot.isFinite && dot >= minScore {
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
