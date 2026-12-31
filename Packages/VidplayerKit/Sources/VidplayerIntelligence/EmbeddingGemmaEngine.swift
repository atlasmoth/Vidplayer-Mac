import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VidplayerLiteRTLM
import VidplayerModels

/// Native macOS LiteRT-LM runtime for Google's **EmbeddingGemma 2 (Text-Vision 440M · 512-d)** —
/// matching Android's exact model, prompts, vision token budget, and Matryoshka 512-d vector space.
public actor EmbeddingGemmaEngine {
    public static let modelVersion = "embeddinggemma2-tv-440m-512d-v1"
    public static let modelFileName = "embeddinggemma-2-text-vision-440m.litertlm"
    public static let modelDisplayName = "EmbeddingGemma 2 (Text-Vision 440M)"
    public static let modelDownloadURL = URL(
        string: "https://huggingface.co/litert-community/embeddinggemma-2-text-vision-440m-litert-lm/resolve/main/embeddinggemma-2-text-vision-440m.litertlm"
    )!
    public static let expectedModelBytes: Int64 = 387_800_000
    public static let minValidModelBytes: Int64 = 200_000_000
    public static let embeddingDimension: Int = 512
    public static let visionTokensPerImage: Int = 70
    public static let maxImageBatchSize: Int = 8
    public static let maxTextBatchSize: Int = 16

    public let modelRoot: URL
    public let modelFileURL: URL
    public let cacheDirURL: URL
    private let legacyClipstralRoot: URL
    private let legacyClipstralIndexRoot: URL

    private var engine: LiteRTLEmbeddingEngine?
    private var activeBackendLabel: String = "Unloaded"

    private let embedOptions = LiteRTLMEmbeddingOptions(
        normalize: true,
        insertSpecialTokens: true,
        outputSize: embeddingDimension,
        visionTokensPerImage: visionTokensPerImage
    )

    public init(appSupportSubfolder: String = "Vidplayer") {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let appDir = base.appendingPathComponent(appSupportSubfolder, isDirectory: true)
        let dir = appDir.appendingPathComponent("EmbeddingGemmaModels", isDirectory: true)
        let cacheDir = dir.appendingPathComponent("cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        self.modelRoot = dir
        self.modelFileURL = dir.appendingPathComponent(Self.modelFileName)
        self.cacheDirURL = cacheDir
        self.legacyClipstralRoot = appDir.appendingPathComponent("ClipstralModels", isDirectory: true)
        self.legacyClipstralIndexRoot = appDir.appendingPathComponent("clipstral_index", isDirectory: true)
    }

    public func activeBackend() -> String {
        activeBackendLabel
    }

    public func isModelReady() -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: modelFileURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        let size = (try? fm.attributesOfItem(atPath: modelFileURL.path)[.size] as? Int64) ?? 0
        return size >= Self.minValidModelBytes
    }

    public func installedModelBytes() -> Int64 {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: modelFileURL.path),
           let sz = attrs[.size] as? Int64, sz >= Self.minValidModelBytes
        {
            return sz
        }
        let partURL = modelFileURL.appendingPathExtension("part")
        if let attrs = try? fm.attributesOfItem(atPath: partURL.path),
           let sz = attrs[.size] as? Int64, sz > 0
        {
            return sz
        }
        return 0
    }

    public func downloadModel(
        onProgress: @Sendable (Int64, Int64, String) -> Void
    ) async throws {
        if isModelReady() {
            let sz = installedModelBytes()
            onProgress(sz, sz, Self.modelFileName)
            cleanupLegacyClipstralArtifacts()
            return
        }

        try FileManager.default.createDirectory(at: modelRoot, withIntermediateDirectories: true)
        let partURL = modelFileURL.appendingPathExtension("part")
        var existingSize: Int64 = 0
        if FileManager.default.fileExists(atPath: partURL.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
           let sz = attrs[.size] as? Int64, sz > 0
        {
            existingSize = sz
        }

        var req = URLRequest(url: Self.modelDownloadURL)
        if existingSize > 0 {
            req.setValue("bytes=\(existingSize)-", forHTTPHeaderField: "Range")
        }

        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(
                domain: "EmbeddingGemmaEngine",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP response downloading EmbeddingGemma 2"]
            )
        }
        if http.statusCode == 416 {
            try? FileManager.default.removeItem(at: partURL)
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw NSError(
                domain: "EmbeddingGemmaEngine",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))"]
            )
        }

        let appendMode = http.statusCode == 206 && existingSize > 0
        let contentLength = http.expectedContentLength
        let totalBytes: Int64 = if appendMode && contentLength > 0 {
            existingSize + contentLength
        } else if contentLength > 0 {
            contentLength
        } else {
            Self.expectedModelBytes
        }

        if !appendMode {
            existingSize = 0
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
        }

        let handle = try FileHandle(forWritingTo: partURL)
        if appendMode {
            try handle.seekToEnd()
        }
        defer { try? handle.close() }

        var written = existingSize
        var buffer = Data()
        buffer.reserveCapacity(128 * 1024)
        var lastReported = Date.distantPast
        onProgress(written, max(totalBytes, written), Self.modelFileName)

        for try await byte in bytes {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                try handle.write(contentsOf: buffer)
                written += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if Date.now.timeIntervalSince(lastReported) >= 0.15 {
                    lastReported = .now
                    onProgress(written, max(totalBytes, written), Self.modelFileName)
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            written += Int64(buffer.count)
        }
        try handle.close()

        guard written >= Self.minValidModelBytes else {
            try? FileManager.default.removeItem(at: partURL)
            throw NSError(
                domain: "EmbeddingGemmaEngine",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Downloaded model file is incomplete (\(written) bytes)"]
            )
        }

        if FileManager.default.fileExists(atPath: modelFileURL.path) {
            try FileManager.default.removeItem(at: modelFileURL)
        }
        try FileManager.default.moveItem(at: partURL, to: modelFileURL)
        onProgress(written, written, Self.modelFileName)
        cleanupLegacyClipstralArtifacts()
    }

    public func deleteModel() async {
        await unload()
        try? FileManager.default.removeItem(at: modelRoot)
        try? FileManager.default.createDirectory(at: modelRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cacheDirURL, withIntermediateDirectories: true)
        cleanupLegacyClipstralArtifacts()
    }

    public func unload() async {
        if let engine {
            await engine.close()
        }
        engine = nil
        activeBackendLabel = "Unloaded"
    }

    private func cleanupLegacyClipstralArtifacts() {
        if FileManager.default.fileExists(atPath: legacyClipstralRoot.path) {
            try? FileManager.default.removeItem(at: legacyClipstralRoot)
        }
        if FileManager.default.fileExists(atPath: legacyClipstralIndexRoot.path) {
            try? FileManager.default.removeItem(at: legacyClipstralIndexRoot)
        }
    }

    // MARK: - Embedding API (Exact Android EmbeddingGemma 2 Prompts & Matryoshka 512-d)

    public nonisolated static func queryPrompt(for query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return "task: search result | query: \(trimmed)"
    }

    public nonisolated static func metadataPrompt(title: String, folderPath: String) -> String? {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let content = folderPath.isEmpty ? cleanTitle : "\(cleanTitle) (\(folderPath))"
        return "title: \(cleanTitle) | text: \(content)"
    }

    public nonisolated static func documentPrompt(title: String, text: String) -> String? {
        let cleanText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanText.isEmpty else { return nil }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanTitle.isEmpty ? "title: none | text: \(cleanText)" : "title: \(cleanTitle) | text: \(cleanText)"
    }

    public func embedQueryText(_ query: String) async throws -> [Float] {
        guard let prompt = Self.queryPrompt(for: query) else {
            throw LiteRTLMEmbeddingError.nativeFailure(operation: "embedQueryText", code: -1, message: "Empty query")
        }
        let eng = try await ensureLoaded()
        let raw = try await eng.computeEmbedding(contents: [.text(prompt)], options: embedOptions)
        guard let norm = Self.normalizeIfValid(raw) else {
            throw LiteRTLMEmbeddingError.nativeFailure(operation: "embedQueryText", code: -2, message: "Invalid embedding vector")
        }
        return norm
    }

    public func embedDocuments(_ prompts: [String]) async throws -> [[Float]?] {
        guard !prompts.isEmpty else { return [] }
        let eng = try await ensureLoaded()
        var results = [[Float]?](repeating: nil, count: prompts.count)

        for start in stride(from: 0, to: prompts.count, by: Self.maxTextBatchSize) {
            try Task.checkCancellation()
            let end = min(start + Self.maxTextBatchSize, prompts.count)
            let batchInputs: [[LiteRTLMInputContent]] = (start ..< end).map { [.text(prompts[$0])] }
            if let batchVecs = try? await eng.computeEmbeddingBatch(contentsBatch: batchInputs, options: embedOptions),
               batchVecs.count == batchInputs.count
            {
                for (j, vec) in batchVecs.enumerated() {
                    results[start + j] = Self.normalizeIfValid(vec)
                }
            } else {
                for j in 0 ..< batchInputs.count {
                    if let vec = try? await eng.computeEmbedding(contents: batchInputs[j], options: embedOptions) {
                        results[start + j] = Self.normalizeIfValid(vec)
                    }
                }
            }
        }
        return results
    }

    public func embedImage(_ image: CGImage) async throws -> [Float] {
        guard let jpeg = Self.encodeJPEG(image, maxDimension: 320, quality: 0.82) else {
            throw LiteRTLMEmbeddingError.nativeFailure(operation: "embedImage", code: -1, message: "Failed to encode JPEG")
        }
        let eng = try await ensureLoaded()
        let raw = try await eng.computeEmbedding(contents: [.imageData(jpeg)], options: embedOptions)
        guard let norm = Self.normalizeIfValid(raw) else {
            throw LiteRTLMEmbeddingError.nativeFailure(operation: "embedImage", code: -2, message: "Invalid image embedding")
        }
        return norm
    }

    public func embedImages(_ images: [CGImage]) async throws -> [[Float]?] {
        guard !images.isEmpty else { return [] }
        let jpegs = images.map { Self.encodeJPEG($0, maxDimension: 320, quality: 0.82) }
        return try await embedImageJPEGs(jpegs)
    }

    public func embedImageJPEGs(_ jpegs: [Data?]) async throws -> [[Float]?] {
        guard !jpegs.isEmpty else { return [] }
        let eng = try await ensureLoaded()
        var results = [[Float]?](repeating: nil, count: jpegs.count)

        var validIndices: [Int] = []
        var validInputs: [[LiteRTLMInputContent]] = []
        validIndices.reserveCapacity(jpegs.count)
        validInputs.reserveCapacity(jpegs.count)
        for (i, data) in jpegs.enumerated() {
            if let data, !data.isEmpty {
                validIndices.append(i)
                validInputs.append([.imageData(data)])
            }
        }
        guard !validInputs.isEmpty else { return results }

        for start in stride(from: 0, to: validInputs.count, by: Self.maxImageBatchSize) {
            try Task.checkCancellation()
            let end = min(start + Self.maxImageBatchSize, validInputs.count)
            let slice = Array(validInputs[start ..< end])
            if let batchVecs = try? await eng.computeEmbeddingBatch(contentsBatch: slice, options: embedOptions),
               batchVecs.count == slice.count
            {
                for (j, vec) in batchVecs.enumerated() {
                    results[validIndices[start + j]] = Self.normalizeIfValid(vec)
                }
            } else {
                for j in 0 ..< slice.count {
                    if let vec = try? await eng.computeEmbedding(contents: slice[j], options: embedOptions) {
                        results[validIndices[start + j]] = Self.normalizeIfValid(vec)
                    }
                }
            }
        }
        return results
    }

    /// Encodes a `CGImage` to an aspect-ratio-preserving JPEG capped at `maxDimension` (matching Android's 320px Q82).
    public nonisolated static func encodeJPEG(
        _ image: CGImage,
        maxDimension: Int = 320,
        quality: CGFloat = 0.82
    ) -> Data? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        let targetImage: CGImage
        if w > maxDimension || h > maxDimension {
            let scale = min(CGFloat(maxDimension) / CGFloat(w), CGFloat(maxDimension) / CGFloat(h))
            let nw = max(32, Int((CGFloat(w) * scale).rounded()))
            let nh = max(32, Int((CGFloat(h) * scale).rounded()))
            guard let ctx = CGContext(
                data: nil,
                width: nw,
                height: nh,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else {
                return nil
            }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: nw, height: nh))
            guard let scaled = ctx.makeImage() else { return nil }
            targetImage = scaled
        } else {
            targetImage = image
        }

        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutable as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(dest, targetImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    private func ensureLoaded() async throws -> LiteRTLEmbeddingEngine {
        if let engine, await engine.isInitialized {
            return engine
        }
        guard isModelReady() else {
            throw LiteRTLMEmbeddingError.nativeFailure(
                operation: "ensureLoaded",
                code: -1,
                message: "Download EmbeddingGemma 2 first"
            )
        }

        try? FileManager.default.createDirectory(at: cacheDirURL, withIntermediateDirectories: true)

        // Prefer Apple Silicon Metal GPU; fall back gracefully to multi-threaded CPU if unavailable.
        let gpuConfig = LiteRTLMEmbeddingConfig(
            modelPath: modelFileURL.path,
            backend: .gpu,
            visionBackend: .gpu,
            cacheDir: cacheDirURL.path,
            visionTokensPerImage: Self.visionTokensPerImage
        )
        let gpuEngine = LiteRTLEmbeddingEngine(config: gpuConfig)
        if (try? await gpuEngine.initialize()) != nil {
            self.engine = gpuEngine
            self.activeBackendLabel = "Metal GPU"
            return gpuEngine
        }

        let threads = max(4, min(8, ProcessInfo.processInfo.activeProcessorCount))
        let cpuConfig = LiteRTLMEmbeddingConfig(
            modelPath: modelFileURL.path,
            backend: .cpu(threadCount: threads),
            visionBackend: .cpu(threadCount: threads),
            cacheDir: cacheDirURL.path,
            visionTokensPerImage: Self.visionTokensPerImage
        )
        let cpuEngine = LiteRTLEmbeddingEngine(config: cpuConfig)
        try await cpuEngine.initialize()
        self.engine = cpuEngine
        self.activeBackendLabel = "CPU (\(threads)T)"
        return cpuEngine
    }

    private nonisolated static func normalizeIfValid(_ raw: [Float]) -> [Float]? {
        guard raw.count == embeddingDimension else { return nil }
        var sumSq: Float = 0
        for v in raw {
            if !v.isFinite { return nil }
            sumSq += v * v
        }
        let norm = sqrtf(sumSq)
        guard norm > 1e-8 else { return nil }
        var invNorm = 1.0 / norm
        var out = [Float](repeating: 0, count: raw.count)
        vDSP_vsmul(raw, 1, &invNorm, &out, 1, vDSP_Length(raw.count))
        return out
    }
}
