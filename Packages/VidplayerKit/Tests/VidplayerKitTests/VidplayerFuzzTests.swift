import CoreGraphics
import Foundation
@preconcurrency import MediaPlayer
import SwiftData
import Testing
@testable import VidplayerData
@testable import VidplayerIntelligence
@testable import VidplayerModels
@testable import VidplayerPlayback

@Suite("Vidplayer Fuzz & Edge-Case Suite")
struct VidplayerFuzzTests {

    @Test("SubtitleParser handles malformed, adversarial, and boundary inputs")
    func fuzzSubtitleParser() {
        let adversarialInputs: [String] = [
            "",
            "\u{FEFF}WEBVTT\n\n00:00:01.000 --> 00:00:03.500\n<b>Hello</b> <i>World</i>\n",
            "1\r\n00:00:02,000 --> 00:00:01,000\r\nReversed timestamps\r\n\r\n",
            "garbage\n-->\nnot:a:time --> still:bad\nline",
            "1\n99:99:99,999 --> 100:00:00,000\nHuge timestamps\n\n",
            "1\n99999999999999:00:00,000 --> 99999999999999:00:01,000\nOverflow hours\n\n",
            "1\n00:00:nan --> 00:00:inf\nNaN Inf seconds\n\n",
            "1\n-00:00:05,000 --> 00:00:05,000\nNegative timestamp\n\n",
            String(repeating: "00:01.000 --> 00:02.000\nCue\n\n", count: 200),
            "1\n00:00:01,000 --> 00:00:02,000\n" + String(repeating: "A", count: 50_000),
            "1\n00:00:00,000 --> 00:00:00,000\nZero length\n\n",
            "\0\0\0\n-->\n\u{0001}\u{0002}",
        ]

        for raw in adversarialInputs {
            let cues = SubtitleParser.parse(text: raw)
            for probe in [Int64.min, -100, 0, 1_000, 2_000, 10_000, Int64.max] {
                _ = SubtitleParser.activeCue(in: cues, atMs: probe)
            }
        }

        // Verify valid SRT + VTT parsing accuracy
        let validSrt = """
        1
        00:00:01,500 --> 00:00:04,000
        <i>First</i> line

        2
        00:00:05,000 --> 00:00:08,250
        Second line
        """
        let cues = SubtitleParser.parse(text: validSrt)
        #expect(cues.count == 2)
        #expect(SubtitleParser.activeCue(in: cues, atMs: 2_000)?.text == "First line")
        #expect(SubtitleParser.activeCue(in: cues, atMs: 4_500) == nil)
        #expect(SubtitleParser.activeCue(in: cues, atMs: 6_000)?.text == "Second line")

        // Verify overlapping cues do not get dropped by binary search
        let overlapping = """
        1
        00:00:01,000 --> 00:00:10,000
        Long narration

        2
        00:00:02,000 --> 00:00:04,000
        Quick interjection
        """
        let ovCues = SubtitleParser.parse(text: overlapping)
        #expect(SubtitleParser.activeCue(in: ovCues, atMs: 7_000)?.text == "Long narration")
    }

    @Test("VectorIndexActor survives NaN/Inf/zero/dimension-mismatch vectors and concurrent races")
    func fuzzVectorIndexActor() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidplayer_fuzz_vec_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = VectorIndexActor(directory: tempDir)

        // Adversarial vectors
        let nanVec = [Float](repeating: .nan, count: 1024)
        let infVec = [Float](repeating: .infinity, count: 1024)
        let zeroVec = [Float](repeating: 0, count: 1024)
        let shortVec = [Float](repeating: 0.5, count: 128)
        var validA = [Float](repeating: 0, count: 1024)
        validA[0] = 1.0
        var validB = [Float](repeating: 0, count: 1024)
        validB[1] = 1.0

        await store.upsert(
            videoId: "v_bad",
            sourceId: "s1",
            passLevel: VectorIndexActor.passDeep,
            entries: [
                (timestampMs: 0, kind: VectorKind.deepSceneFrame, vector: nanVec),
                (timestampMs: 1000, kind: VectorKind.deepSceneFrame, vector: infVec),
                (timestampMs: 2000, kind: VectorKind.deepSceneFrame, vector: zeroVec),
                (timestampMs: 3000, kind: VectorKind.deepSceneFrame, vector: shortVec),
                (timestampMs: 4000, kind: VectorKind.deepSceneFrame, vector: validA),
            ]
        )

        let queryA = validA
        // Concurrent read/write fuzz
        await withTaskGroup(of: Void.self) { group in
            for i in 0 ..< 25 {
                group.addTask {
                    var vec = [Float](repeating: 0, count: 1024)
                    vec[i % 1024] = 1.0
                    await store.upsert(
                        videoId: "v_\(i)",
                        sourceId: i % 2 == 0 ? "s1" : "s2",
                        passLevel: VectorIndexActor.passDeep,
                        entries: [
                            (timestampMs: Int64(i * 15_000), kind: VectorKind.deepSceneFrame, vector: vec),
                            (timestampMs: 0, kind: VectorKind.thumbnail, vector: vec),
                        ]
                    )
                }
                group.addTask {
                    _ = await store.search(
                        queryVector: queryA,
                        activeSourceId: nil,
                        lockedSourceIds: ["s2"],
                        minScore: 0.1
                    )
                    _ = await store.searchWithinVideo(videoId: "v_0", queryVector: queryA, minScore: 0.1)
                }
            }
        }

        // Query with NaN/Inf/short should never crash or return bogus scores
        let badHits = await store.search(queryVector: shortVec, activeSourceId: nil, lockedSourceIds: [])
        #expect(badHits.isEmpty)

        let nanHits = await store.search(queryVector: nanVec, activeSourceId: nil, lockedSourceIds: [])
        #expect(nanHits.isEmpty)

        // Locked source must be excluded
        let s2Hits = await store.search(queryVector: validB, activeSourceId: nil, lockedSourceIds: ["s2"], minScore: 0.1)
        #expect(s2Hits.allSatisfy { $0.videoId != "v_1" })

        // Corrupt persistence recovery test
        try Data("NOT VALID JSON {{{".utf8).write(to: tempDir.appendingPathComponent("records.json"))
        try Data([0xFF, 0x00, 0x13]).write(to: tempDir.appendingPathComponent("vectors.f32"))
        let recovered = VectorIndexActor(directory: tempDir)
        let stats = await recovered.stats()
        #expect(stats.totalEmbeddings == 0)
    }

    @Test("PreferencesStore enforces LRU caps and clean search history eviction")
    func fuzzPreferencesStore() async {
        let sub = "VidplayerFuzzPrefs_\(UUID().uuidString)"
        let store = PreferencesStore(appSupportSubfolder: sub)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(sub)
        defer { try? FileManager.default.removeItem(at: base) }

        // Test >600 track selections cap
        for i in 0 ..< 625 {
            await store.saveTrackSelection(for: "vid_\(i)") { sel in
                sel.audioTrackId = "a_\(i)"
                sel.subtitleExplicit = true
                sel.subtitleDisabled = (i % 2 == 0)
            }
        }
        let latest = await store.trackSelection(for: "vid_624")
        #expect(latest?.audioTrackId == "a_624")

        // Test >25 search history cap + clear
        for i in 0 ..< 40 {
            _ = await store.recordSearchHistory(SearchHistoryEntry(kind: .text, label: "query_\(i)", queryText: "query_\(i)"))
        }
        let hist = await store.loadSearchHistory()
        #expect(hist.count <= 25)
        let cleared = await store.clearSearchHistory()
        #expect(cleared.isEmpty)
    }

    @Test("Formatting and domain model edge cases never overflow or crash")
    func fuzzFormattingAndModels() {
        for dur in [Int64.min, -5000, -1, 0, 999, 1000, 65_000, 3_661_000, 999_999_999_000] {
            let s = VideoFormatting.duration(dur)
            #expect(!s.isEmpty)
        }
        for b in [Int64.min, -100, 0, 1024, 1_000_000_000] {
            let s = VideoFormatting.bytes(b)
            #expect(!s.isEmpty)
        }
        for name in ["", ".", "...", "___", "/a/b/c.mp4", "🎬_Movie.2026.4K.HDR.mkv"] {
            let t = VideoFormatting.title(from: name)
            _ = t
        }

        let v4k = VideoItem(id: "1", sourceId: "s", fileName: "a.mkv", title: "A", urlString: "file:///a.mkv", videoWidth: 3840, videoHeight: 2160)
        #expect(v4k.resolutionBadge == "4K")
        #expect(v4k.prefersMpvBackend)

        let v1080 = VideoItem(id: "2", sourceId: "s", fileName: "b.mp4", title: "B", urlString: "file:///b.mp4", videoWidth: 1920, videoHeight: 1080)
        #expect(v1080.resolutionBadge == "1080p")
        #expect(!v1080.prefersMpvBackend)

        let pWatched = PlaybackProgress(videoId: "1", positionMs: 95_000, durationMs: 100_000)
        #expect(pWatched.isWatched)
        #expect(!pWatched.shouldResume)

        let pMid = PlaybackProgress(videoId: "1", positionMs: 45_000, durationMs: 100_000)
        #expect(!pMid.isWatched)
        #expect(pMid.shouldResume)
    }

    @Test("SwiftData LibraryRepository handles missing folders, empty folders, and concurrent DB operations")
    func fuzzLibraryRepository() async throws {
        let schema = Schema([
            SDMediaSource.self,
            SDVideoItem.self,
            SDPlaybackProgress.self,
            SDPlaylist.self,
            SDVideoBookmark.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let repo = LibraryRepository(container: container)

        // Non-existent folder
        let ghostURL = URL(fileURLWithPath: "/tmp/vidplayer_nonexistent_\(UUID().uuidString)")
        let (ghostSource, ghostAdded) = await repo.addFolder(url: ghostURL, bookmarkData: nil, type: .localFolder)
        #expect(ghostAdded == 0)
        #expect(!ghostSource.isAvailable)

        // Real temp folder with valid & invalid files
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vidplayer_scan_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("fake".utf8).write(to: dir.appendingPathComponent("clip_01.mp4"))
        try Data("fake".utf8).write(to: dir.appendingPathComponent("movie.MKV"))
        try Data("not a video".utf8).write(to: dir.appendingPathComponent("notes.txt"))

        let (src, added) = await repo.addFolder(url: dir, bookmarkData: nil, type: .localFolder)
        #expect(added == 2)
        #expect(src.videoCount == 2)

        let videos = await repo.db.fetchAllVideos()
        #expect(videos.count == 2)
        if let first = videos.first {
            let fav = await repo.db.toggleFavorite(videoId: first.id)
            #expect(fav)
            await repo.db.saveProgress(videoId: first.id, positionMs: 12_000, durationMs: 60_000)
            let map = await repo.db.fetchProgressMap()
            #expect(map[first.id]?.positionMs == 12_000)
        }
    }

    @Test("DuplicateFinderService detects exact partial SHA-256 copies, rejects middle-byte diffs, ranks quality, and guards durations")
    func fuzzDuplicateFinderService() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidplayer_dupe_fuzz_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build two 300 KB identical files and one 300 KB file differing ONLY by 1 byte in the middle
        var payload = Data(count: 300_000)
        for i in 0 ..< payload.count { payload[i] = UInt8(i & 0xFF) }
        var diffPayload = payload
        diffPayload[150_000] ^= 0xFF

        let f1 = dir.appendingPathComponent("copy_a.mp4")
        let f2 = dir.appendingPathComponent("copy_b.mp4")
        let f3 = dir.appendingPathComponent("different_mid.mp4")
        let empty = dir.appendingPathComponent("empty.mp4")
        try payload.write(to: f1)
        try payload.write(to: f2)
        try diffPayload.write(to: f3)
        try Data().write(to: empty)

        let h1 = DuplicateFinderService.partialSHA256(url: f1)
        let h2 = DuplicateFinderService.partialSHA256(url: f2)
        let h3 = DuplicateFinderService.partialSHA256(url: f3)
        #expect(h1 != nil && h1 == h2)
        #expect(h1 != h3)
        #expect(DuplicateFinderService.partialSHA256(url: empty) == nil)
        #expect(DuplicateFinderService.partialSHA256(url: dir.appendingPathComponent("missing.mp4")) == nil)

        // Duration compatibility guard prevents short teaser matching full movie
        #expect(DuplicateFinderService.durationsAreCompatible(120_000, 122_000))
        #expect(!DuplicateFinderService.durationsAreCompatible(10_000, 120_000))

        // Quality ranking prefers 4K HDR over 1080p SDR
        let low = VideoItem(id: "low", sourceId: "s", fileName: "a.mp4", title: "A", urlString: f1.absoluteString, sizeBytes: 300_000, durationMs: 60_000, videoWidth: 1920, videoHeight: 1080, isHDR: false)
        let high = VideoItem(id: "high", sourceId: "s", fileName: "b.mp4", title: "B", urlString: f2.absoluteString, sizeBytes: 300_000, durationMs: 60_000, videoWidth: 3840, videoHeight: 2160, isHDR: true)
        let diff = VideoItem(id: "diff", sourceId: "s", fileName: "c.mp4", title: "C", urlString: f3.absoluteString, sizeBytes: 300_000, durationMs: 60_000, videoWidth: 1920, videoHeight: 1080, isHDR: false)
        let ranked = DuplicateFinderService.rankBestFirst([low, high])
        #expect(ranked.first?.id == "high")

        // End-to-end Tier 1 exact duplicate scan
        let vecDir = dir.appendingPathComponent("vecs", isDirectory: true)
        let store = VectorIndexActor(directory: vecDir)
        let finder = DuplicateFinderService(vectorStore: store)
        let groups = await finder.scan(videos: [low, high, diff]) { _ in }
        #expect(groups.count == 1)
        #expect(groups.first?.kind == .exactHash)
        #expect(groups.first?.recommendedKeeperId == "high")
        #expect(groups.first?.videos.count == 2)
        #expect(groups.first?.reclaimableBytes == 300_000)

        // dHash Hamming sanity
        #expect(DuplicateFinderService.hammingDistance(0xFFFFFFFFFFFFFFFF, 0) == 64)
        #expect(DuplicateFinderService.fingerprintSimilarity([0x1234], [0x1234]) == 1.0)
    }

    @Test("NowPlayingBridge artwork handler runs safely on a non-main MediaPlayer background queue")
    func nowPlayingArtworkBackgroundQueueSafety() async {
        let artwork = NowPlayingBridge.makeArtwork(imageData: Data(), boundsSize: CGSize(width: 120, height: 68))
        let resolvedSize: CGSize = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let img = artwork.image(at: CGSize(width: 120, height: 68))
                continuation.resume(returning: img?.size ?? .zero)
            }
        }
        #expect(resolvedSize.width == 120 && resolvedSize.height == 68)
    }

    @Test("ClipstralEngine expands .aimodel bundles into their inner files")
    func clipstralRemoteFilePaths() {
        let base = ClipstralEngine.remoteFilePaths(variantID: "gpu-int8-block32", includeANEVision: false)
        #expect(base.count == 11)
        #expect(base.contains("manifest.json"))
        #expect(base.contains("tokenizer.json"))
        #expect(base.contains("gpu-int8-block32/text.aimodel/main.mlirb"))
        #expect(base.contains("gpu-int8-block32/vision.aimodel/main.hash"))
        #expect(base.contains("gpu-int8-block32/temporal.aimodel/metadata.json"))
        #expect(!base.contains("gpu-int8-block32/text.aimodel"))

        let withANE = ClipstralEngine.remoteFilePaths(variantID: "gpu-fp16", includeANEVision: true)
        #expect(withANE.count == 14)
        #expect(withANE.contains("ane-fp16/vision.aimodel/main.mlirb"))
    }

    @Test("VectorIndexActor O(1) swap-remove Stage 1 -> Stage 2 upgrades and disk reload preserve exact vectors")
    func vectorIndexSwapRemoveInvariant() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidplayer_vec_swap_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = VectorIndexActor(directory: dir)
        func basis(_ idx: Int) -> [Float] {
            var v = [Float](repeating: 0, count: VectorIndexActor.dimension)
            v[idx % VectorIndexActor.dimension] = 1.0
            return v
        }

        // Stage 1: insert 30 videos with title + thumbnail
        for i in 0 ..< 30 {
            await store.upsert(
                videoId: "v\(i)",
                sourceId: "s1",
                passLevel: VectorIndexActor.passFast,
                entries: [(-1, .titleMetadata, basis(i)), (0, .thumbnail, basis(i + 100))],
                flushImmediately: false
            )
        }
        await store.flush()
        #expect(await store.stats().indexedVideos == 30)
        #expect(await store.stats().totalEmbeddings == 60)

        // Stage 2: upgrade every even video in random order while reusing cached title vector
        for i in stride(from: 0, to: 30, by: 2).reversed() {
            let cachedTitle = await store.titleVector(for: "v\(i)")
            #expect(cachedTitle != nil)
            await store.upsert(
                videoId: "v\(i)",
                sourceId: "s1",
                passLevel: VectorIndexActor.passDeep,
                entries: [
                    (-1, .titleMetadata, cachedTitle!),
                    (1_000, .deepSceneFrame, basis(i + 200)),
                    (5_000, .deepSceneFrame, basis(i + 300)),
                ],
                flushImmediately: false
            )
        }
        await store.pruneDeleted(validVideoIds: Set((0 ..< 25).map { "v\($0)" }))
        await store.flush()

        // Reload fresh instance from disk and verify exact retrieval for upgraded and non-upgraded videos
        let reloaded = VectorIndexActor(directory: dir)
        #expect(await reloaded.stats().indexedVideos == 25)
        let hitUpgraded = await reloaded.search(queryVector: basis(4 + 300), activeSourceId: nil, lockedSourceIds: [])
        #expect(hitUpgraded.first?.videoId == "v4")
        #expect(hitUpgraded.first?.matchedTimestampMs == 5_000)

        let hitUntouched = await reloaded.search(queryVector: basis(7 + 100), activeSourceId: nil, lockedSourceIds: [])
        #expect(hitUntouched.first?.videoId == "v7")

        let hitPruned = await reloaded.search(queryVector: basis(28 + 300), activeSourceId: nil, lockedSourceIds: [])
        #expect(!hitPruned.contains(where: { $0.videoId == "v28" }))
    }

    @Test("VectorIndexActor modality separation prevents Clipstral title cosine from hijacking visual timestamps")
    func clipstralModalitySeparation() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidplayer_modality_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = VectorIndexActor(directory: dir)
        var query = [Float](repeating: 0, count: VectorIndexActor.dimension)
        query[0] = 1.0

        func vecWithCosine(_ c: Float) -> [Float] {
            var v = [Float](repeating: 0, count: VectorIndexActor.dimension)
            v[0] = c
            v[1] = sqrt(max(0, 1 - c * c))
            return v
        }

        // Video A: real visual scene match at 12s (cos=0.25) AND a mediocre title (cos=0.52)
        await store.upsert(
            videoId: "visual_win",
            sourceId: "s1",
            passLevel: VectorIndexActor.passDeep,
            entries: [
                (-1, .titleMetadata, vecWithCosine(0.52)),
                (12_000, .deepSceneFrame, vecWithCosine(0.25)),
            ]
        )

        // Video B: weak noise title (cos=0.50), zero visual match (cos=0.05) — must NOT show up!
        await store.upsert(
            videoId: "title_noise",
            sourceId: "s1",
            passLevel: VectorIndexActor.passDeep,
            entries: [
                (-1, .titleMetadata, vecWithCosine(0.50)),
                (3_000, .deepSceneFrame, vecWithCosine(0.05)),
            ]
        )

        // Video C: subtle Clipstral scene match at 25s (cos=0.17) — must be returned (not cut off by 0.22!)
        await store.upsert(
            videoId: "subtle_scene",
            sourceId: "s1",
            passLevel: VectorIndexActor.passDeep,
            entries: [
                (25_000, .deepSceneFrame, vecWithCosine(0.17)),
            ]
        )

        let hits = await store.search(queryVector: query, activeSourceId: nil, lockedSourceIds: [], queryIsText: true, minScore: 0.15)
        #expect(hits.first?.videoId == "visual_win")
        #expect(hits.first?.matchedTimestampMs == 12_000)
        #expect(hits.first?.kind == .deepSceneFrame)
        #expect(hits.contains(where: { $0.videoId == "subtle_scene" && $0.matchedTimestampMs == 25_000 }))
        #expect(!hits.contains(where: { $0.videoId == "title_noise" }))
    }

    @Test("VidplayerLinkHostServer + VidplayerLinkClient pair, reject bad PIN, stream byte ranges, and relay remote commands")
    @MainActor
    func vidplayerLinkRoundTrip() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidplayer_link_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sampleVideo = tmpDir.appendingPathComponent("sample.mp4")
        let sampleBytes = Data((0..<4096).map { UInt8($0 & 0xFF) })
        try sampleBytes.write(to: sampleVideo)

        let schema = Schema([
            SDMediaSource.self,
            SDVideoItem.self,
            SDPlaybackProgress.self,
            SDPlaylist.self,
            SDVideoBookmark.self,
        ])
        let modelContainer = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let repo = LibraryRepository(container: modelContainer)
        let src = MediaSource(id: "src1", name: "Test", urlString: tmpDir.absoluteString, type: .localFolder)
        await repo.db.upsertSource(src)
        let vid = VideoItem(
            id: "v1",
            sourceId: "src1",
            fileName: "sample.mp4",
            title: "Sample Clip",
            urlString: sampleVideo.absoluteString,
            sizeBytes: Int64(sampleBytes.count),
            durationMs: 12_000,
            fileExtension: "mp4"
        )
        _ = await repo.db.replaceVideos(forSourceId: "src1", scanned: [vid])

        let sub = "VidplayerLinkTest_\(UUID().uuidString.prefix(8))"
        let host = VidplayerLinkHostServer(repository: repo, appSupportSubfolder: sub)
        host.setDelegate(
            VidplayerLinkHostDelegate(
                getInfo: {
                    LinkInfoDTO(deviceId: "test", deviceName: "TestMac", platform: "macos", videoCount: 1, aiSearchReady: true, indexedVideos: 1)
                },
                searchText: { query, _ in
                    [LinkSearchHitDTO(videoId: "v1", score: 0.88, matchedTimestampMs: 4_500, kind: "visual")]
                },
                searchImage: { _ in [] },
                searchSimilar: { _ in [] },
                searchInVideo: { _, _ in
                    [LinkSearchHitDTO(videoId: "v1", score: 0.91, matchedTimestampMs: 7_000, kind: "visual")]
                },
                handleHandoff: { _ in true },
                getRemoteState: {
                    LinkRemotePlaybackStateDTO(isActive: true, videoId: "v1", title: "Sample Clip", isPlaying: true, positionMs: 3_000, durationMs: 12_000)
                },
                handleRemoteCommand: { cmd in
                    LinkRemotePlaybackStateDTO(isActive: true, videoId: "v1", title: "Sample Clip", isPlaying: cmd.action != "pause", positionMs: 8_000, durationMs: 12_000)
                }
            )
        )
        host.start()
        defer { host.stop() }

        for _ in 0..<30 where !host.state.isRunning {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(host.state.isRunning)
        let baseUrl = "http://127.0.0.1:\(host.state.port)"

        let client = VidplayerLinkClient(appSupportSubfolder: sub)
        let health = try await client.fetchHealth(baseUrl: baseUrl)
        #expect(health.ok && health.platform == "macos")

        // Bad PIN must fail with 401
        var rejectedBadPin = false
        do {
            _ = try await client.pair(baseUrl: baseUrl, pin: "000000")
        } catch {
            rejectedBadPin = true
        }
        #expect(rejectedBadPin)

        // Valid PIN pairs and returns videos, remote AI search, remote control, and HTTP 206 byte range!
        let peer = try await client.pair(baseUrl: baseUrl, pin: host.state.pairingPin)
        let videos = try await client.fetchVideos(peer: peer)
        #expect(videos.count == 1 && videos.first?.title == "Sample Clip")

        let searchHits = await client.searchText(peer: peer, query: "sunset")
        #expect(searchHits.first?.matchedTimestampMs == 4_500)

        let cmdState = await client.sendRemoteCommand(peer: peer, action: "pause")
        #expect(cmdState?.isPlaying == false && cmdState?.positionMs == 8_000)

        // Verify HTTP 206 Partial Content byte-range streaming
        var rangeReq = URLRequest(url: URL(string: videos[0].urlString)!)
        rangeReq.setValue("bytes=100-199", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await URLSession.shared.data(for: rangeReq)
        let httpResp = rangeResp as? HTTPURLResponse
        #expect(httpResp?.statusCode == 206)
        #expect(rangeData.count == 100)
        #expect(rangeData == sampleBytes.subdata(in: 100..<200))
    }

    @Test("VectorIndexActor shares embeddings across sources by contentKey with strict Locked Vault isolation and ref-counted pruning")
    func contentFingerprintVectorSharing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vidplayer_shared_vec_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = VectorIndexActor(directory: dir)
        var sceneVec = [Float](repeating: 0, count: VectorIndexActor.dimension)
        sceneVec[42] = 1.0

        let sharedKey = "fp_123456_abcdef0123456789"
        await store.upsert(
            contentKey: sharedKey,
            videoId: "srcA_vid1",
            sourceId: "srcA",
            passLevel: VectorIndexActor.passDeep,
            entries: [(12_500, .deepSceneFrame, sceneVec)]
        )
        // Second source imports the exact same file -> bind without duplicating vectors
        await store.bindVideos([
            VideoVectorBinding(videoId: "srcB_vid1", sourceId: "srcB", contentKey: sharedKey),
        ], flushImmediately: true)

        let stats = await store.stats()
        #expect(stats.indexedVideos == 2)
        #expect(stats.totalEmbeddings == 1)
        #expect(await store.uniqueIndexedContentCount() == 1)

        // Reload from disk and verify bindings + shared vectors survive intact
        let reloaded = VectorIndexActor(directory: dir)
        let allHits = await reloaded.search(queryVector: sceneVec, activeSourceId: nil, lockedSourceIds: [], queryIsText: true, minScore: 0.15)
        #expect(Set(allHits.map(\.videoId)) == Set(["srcA_vid1", "srcB_vid1"]))
        #expect(allHits.allSatisfy { $0.matchedTimestampMs == 12_500 })

        // Locking srcB hides srcB while srcA still resolves
        let unlockedHits = await reloaded.search(queryVector: sceneVec, activeSourceId: nil, lockedSourceIds: ["srcB"], queryIsText: true, minScore: 0.15)
        #expect(unlockedHits.map(\.videoId) == ["srcA_vid1"])

        // Locking both hides everything
        let lockedHits = await reloaded.search(queryVector: sceneVec, activeSourceId: nil, lockedSourceIds: ["srcA", "srcB"], queryIsText: true, minScore: 0.15)
        #expect(lockedHits.isEmpty)

        // Moving/deleting srcA preserves vectors for srcB
        await reloaded.pruneDeleted(validVideoIds: Set(["srcB_vid1"]))
        let afterPartialDelete = await reloaded.stats()
        #expect(afterPartialDelete.indexedVideos == 1)
        #expect(afterPartialDelete.totalEmbeddings == 1)

        // Deleting last remaining reference prunes the orphaned contentKey vectors
        await reloaded.pruneDeleted(validVideoIds: Set())
        let afterFullDelete = await reloaded.stats()
        #expect(afterFullDelete.indexedVideos == 0)
        #expect(afterFullDelete.totalEmbeddings == 0)
    }

    @Test("Scene-aware frame analyzer rejects dark/flat frames, prefers sharp frames, and detects scene cuts")
    func sceneAwareFrameAnalyzer() throws {
        func makeSolidImage(r: UInt8, g: UInt8, b: UInt8) -> CGImage {
            let w = 64, h = 36
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            for i in 0 ..< (w * h) {
                buf[i * 4] = r
                buf[i * 4 + 1] = g
                buf[i * 4 + 2] = b
                buf[i * 4 + 3] = 255
            }
            let ctx = CGContext(
                data: &buf,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }

        func makeCheckerImage(bright: UInt8, dark: UInt8, tintBlue: Bool) -> CGImage {
            let w = 64, h = 36
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            for y in 0 ..< h {
                for x in 0 ..< w {
                    let isLight = ((x / 4) + (y / 4)) % 2 == 0
                    let v = isLight ? bright : dark
                    let i = (y * w + x) * 4
                    buf[i] = tintBlue ? dark : v
                    buf[i + 1] = v
                    buf[i + 2] = tintBlue ? v : dark
                    buf[i + 3] = 255
                }
            }
            let ctx = CGContext(
                data: &buf,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            return ctx.makeImage()!
        }

        let blackProbe = try #require(VisualIndexCoordinator.analyzeFrame(makeSolidImage(r: 4, g: 4, b: 4)))
        #expect(blackProbe.isDarkOrFlat)

        let smoothProbe = try #require(VisualIndexCoordinator.analyzeFrame(makeCheckerImage(bright: 145, dark: 120, tintBlue: false)))
        let sharpProbe = try #require(VisualIndexCoordinator.analyzeFrame(makeCheckerImage(bright: 245, dark: 20, tintBlue: false)))
        #expect(!sharpProbe.isDarkOrFlat)
        #expect(sharpProbe.sharpness > smoothProbe.sharpness * 3.0)

        let blueSceneProbe = try #require(VisualIndexCoordinator.analyzeFrame(makeCheckerImage(bright: 245, dark: 20, tintBlue: true)))
        let histDist = VisualIndexCoordinator.histogramL1Distance(sharpProbe.rgbHist, blueSceneProbe.rgbHist)
        #expect(histDist >= 0.28)
    }

    @Test("Parallel content fingerprinting deduplicates identical files across sources and hits disk cache on repeat runs")
    func parallelContentFingerprintingAndCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vidplayer_fp_parallel_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var bytes = [UInt8](repeating: 0, count: 200 * 1024)
        for i in bytes.indices { bytes[i] = UInt8((i * 17 + 3) & 0xFF) }
        let payload = Data(bytes)
        let fileA = root.appendingPathComponent("a.mp4")
        let fileB = root.appendingPathComponent("b_copy.mp4")
        let fileC = root.appendingPathComponent("c_unique.mp4")
        try payload.write(to: fileA)
        try payload.write(to: fileB)
        var diffPayload = payload
        diffPayload[payload.count / 2] ^= 0xFF
        try diffPayload.write(to: fileC)

        let now = Date()
        let videos = [
            VideoItem(id: "s1_a", sourceId: "s1", fileName: "a.mp4", title: "A", urlString: fileA.absoluteString, sizeBytes: Int64(payload.count), modifiedAt: now),
            VideoItem(id: "s2_b", sourceId: "s2", fileName: "b_copy.mp4", title: "B", urlString: fileB.absoluteString, sizeBytes: Int64(payload.count), modifiedAt: now),
            VideoItem(id: "s1_c", sourceId: "s1", fileName: "c_unique.mp4", title: "C", urlString: fileC.absoluteString, sizeBytes: Int64(diffPayload.count), modifiedAt: now),
        ]

        let cacheURL = root.appendingPathComponent("fingerprints.json")
        let firstPass = await VisualIndexCoordinator.resolveContentBindingsInParallel(
            videos: videos,
            cacheURL: cacheURL,
            concurrency: 8
        )
        #expect(firstPass.count == 3)
        let byId: [String: String] = Dictionary(uniqueKeysWithValues: firstPass.map { ($0.videoId, $0.contentKey) })
        #expect(byId["s1_a"] == byId["s2_b"])
        #expect(byId["s1_a"] != byId["s1_c"])
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))

        // Second pass hits the disk cache cleanly and returns identical keys
        let secondPass = await VisualIndexCoordinator.resolveContentBindingsInParallel(
            videos: videos,
            cacheURL: cacheURL,
            concurrency: 8
        )
        let byId2: [String: String] = Dictionary(uniqueKeysWithValues: secondPass.map { ($0.videoId, $0.contentKey) })
        #expect(byId2 == byId)

        // Aspect bucket groups matching 16:9 ratios and separates portrait 9:16
        #expect(VisualIndexCoordinator.aspectBucket(width: 448, height: 252) == VisualIndexCoordinator.aspectBucket(width: 1920, height: 1080))
        #expect(VisualIndexCoordinator.aspectBucket(width: 448, height: 252) != VisualIndexCoordinator.aspectBucket(width: 252, height: 448))
    }

    @Test("ANE keepRatio exact-bucket routing matches 16:9, 9:16, and 1:1 with zero cropping and routes 4:3/21:9 to GPU")
    func aneKeepRatioBucketRouting() {
        let aneBuckets: Set<Int> = [
            VisualIndexCoordinator.packBucketKey(height: 224, width: 224),
            VisualIndexCoordinator.packBucketKey(height: 336, width: 336),
            VisualIndexCoordinator.packBucketKey(height: 448, width: 448),
            VisualIndexCoordinator.packBucketKey(height: 252, width: 448),
            VisualIndexCoordinator.packBucketKey(height: 448, width: 252),
        ]

        // 16:9 landscape, 9:16 portrait, and 1:1 square hit exact ANE buckets
        #expect(VisualIndexCoordinator.isANEKeepRatioBucketSupported(width: 1920, height: 1080, supportedBuckets: aneBuckets))
        #expect(VisualIndexCoordinator.isANEKeepRatioBucketSupported(width: 1080, height: 1920, supportedBuckets: aneBuckets))
        #expect(VisualIndexCoordinator.isANEKeepRatioBucketSupported(width: 1080, height: 1080, supportedBuckets: aneBuckets))

        // 4:3 (336x448) and 21:9 ultrawide (196x448) are NOT in ane-fp16 buckets -> route to GPU
        #expect(!VisualIndexCoordinator.isANEKeepRatioBucketSupported(width: 1440, height: 1080, supportedBuckets: aneBuckets))
        #expect(!VisualIndexCoordinator.isANEKeepRatioBucketSupported(width: 2560, height: 1080, supportedBuckets: aneBuckets))
        #expect(!VisualIndexCoordinator.isANEKeepRatioBucketSupported(width: 0, height: 1080, supportedBuckets: aneBuckets))
    }
}
