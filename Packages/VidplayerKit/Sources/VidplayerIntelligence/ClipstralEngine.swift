import CoreGraphics
import Foundation
import MistralMultimodalEmbed
import VidplayerModels

public actor ClipstralEngine {
    public static let repoID = "harshav/Mistral-Multimodal-Embed-1B-CoreAI"
    public static let defaultVariantID = "gpu-int8-block32"

    public let bundleRoot: URL
    private var loadedModel: MistralMultimodalEmbed?
    private var loadedVariantID: String?
    private var loadedUseANE: Bool = false
    private var loadedANEHelper: MistralMultimodalEmbed?

    public init(appSupportSubfolder: String = "Vidplayer") {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base
            .appendingPathComponent(appSupportSubfolder, isDirectory: true)
            .appendingPathComponent("ClipstralModels", isDirectory: true)
            .appendingPathComponent("Mistral-Multimodal-Embed-1B-CoreAI", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.bundleRoot = dir
    }

    public static let aimodelInnerFiles: [String] = [
        "main.hash",
        "main.mlirb",
        "metadata.json",
    ]

    public static func remoteFilePaths(
        variantID: String = defaultVariantID,
        includeANEVision: Bool = false
    ) -> [String] {
        var files: [String] = [
            "manifest.json",
            "tokenizer.json",
        ]
        var assets = [
            "\(variantID)/text.aimodel",
            "\(variantID)/vision.aimodel",
            "\(variantID)/temporal.aimodel",
        ]
        if includeANEVision {
            assets.append("ane-fp16/vision.aimodel")
        }
        for asset in assets {
            for inner in aimodelInnerFiles {
                files.append("\(asset)/\(inner)")
            }
        }
        return files
    }

    public func isVariantReady(_ variantID: String = defaultVariantID) -> Bool {
        let fm = FileManager.default
        let required = Self.remoteFilePaths(variantID: variantID, includeANEVision: false)
        return required.allSatisfy { rel in
            let path = bundleRoot.appendingPathComponent(rel).path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return false }
            let size = (try? fm.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
            return size > 0
        }
    }

    public func isANEVisionReady() -> Bool {
        let fm = FileManager.default
        return Self.aimodelInnerFiles.allSatisfy { inner in
            let path = bundleRoot.appendingPathComponent("ane-fp16/vision.aimodel/\(inner)").path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return false }
            let size = (try? fm.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
            return size > 0
        }
    }

    public func downloadVariant(
        variantID: String = defaultVariantID,
        includeANEVision: Bool = false,
        onProgress: @Sendable (Int64, Int64, String) -> Void
    ) async throws {
        let files = Self.remoteFilePaths(variantID: variantID, includeANEVision: includeANEVision)
        let estimatedTotal: Int64 = (variantID == "gpu-fp16" ? 2_606_000_000 : 1_620_000_000) + (includeANEVision ? 858_000_000 : 0)
        var completedBytes: Int64 = 0

        for remotePath in files {
            try Task.checkCancellation()
            let dest = bundleRoot.appendingPathComponent(remotePath)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: dest.path, isDirectory: &isDir),
               !isDir.boolValue,
               let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
               let sz = attrs[.size] as? Int64, sz > 0
            {
                completedBytes += sz
                onProgress(completedBytes, max(estimatedTotal, completedBytes), remotePath)
                continue
            }

            let parentDir = dest.deletingLastPathComponent()
            var parentIsDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: parentDir.path, isDirectory: &parentIsDir), !parentIsDir.boolValue {
                try? FileManager.default.removeItem(at: parentDir)
            }
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            let encodedPath = remotePath
                .split(separator: "/")
                .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
                .joined(separator: "/")
            guard let url = URL(string: "https://huggingface.co/\(Self.repoID)/resolve/main/\(encodedPath)") else {
                continue
            }

            let partURL = dest.appendingPathExtension("part")
            var existingSize: Int64 = 0
            if FileManager.default.fileExists(atPath: partURL.path),
               let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
               let sz = attrs[.size] as? Int64, sz > 0
            {
                existingSize = sz
            }

            var req = URLRequest(url: url)
            if existingSize > 0 {
                req.setValue("bytes=\(existingSize)-", forHTTPHeaderField: "Range")
            }

            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw NSError(domain: "ClipstralEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response for \(remotePath)"])
            }
            // Handle 416 Range Not Satisfiable (stale partial file larger than remote) by cleaning and failing cleanly
            if http.statusCode == 416 {
                try? FileManager.default.removeItem(at: partURL)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw NSError(domain: "ClipstralEngine", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Download failed for \(remotePath) (HTTP \(http.statusCode))"])
            }

            let appendMode = http.statusCode == 206 && existingSize > 0
            if !appendMode {
                existingSize = 0
                FileManager.default.createFile(atPath: partURL.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: partURL)
            if appendMode {
                try handle.seekToEnd()
            }
            defer { try? handle.close() }

            var fileBytes = existingSize
            var buffer = Data()
            buffer.reserveCapacity(128 * 1024)
            var lastReported = Date.distantPast

            for try await byte in bytes {
                try Task.checkCancellation()
                buffer.append(byte)
                if buffer.count >= 64 * 1024 {
                    try handle.write(contentsOf: buffer)
                    fileBytes += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                    if Date.now.timeIntervalSince(lastReported) >= 0.15 {
                        lastReported = .now
                        onProgress(completedBytes + fileBytes, max(estimatedTotal, completedBytes + fileBytes), remotePath)
                    }
                }
            }
            if !buffer.isEmpty {
                try handle.write(contentsOf: buffer)
                fileBytes += Int64(buffer.count)
            }
            try handle.close()
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: partURL, to: dest)
            completedBytes += fileBytes
            onProgress(completedBytes, max(estimatedTotal, completedBytes), remotePath)
        }
    }

    public func deleteAllModels() {
        loadedModel = nil
        loadedANEHelper = nil
        loadedVariantID = nil
        try? FileManager.default.removeItem(at: bundleRoot)
        try? FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
    }

    public func unload() {
        loadedModel = nil
        loadedANEHelper = nil
        loadedVariantID = nil
    }

    public func unloadANEHelper() {
        loadedANEHelper = nil
    }

    /// Returns independent GPU and optional Apple Neural Engine `MistralMultimodalEmbed` actors
    /// so batch indexing can saturate both hardware engines concurrently with zero actor contention.
    public func acquireDualVisionActors(
        variantID: String = defaultVariantID,
        enableDualANE: Bool
    ) async throws -> (gpu: MistralMultimodalEmbed, ane: MistralMultimodalEmbed?) {
        let gpuModel = try await ensureLoaded(variantID: variantID, preferANE: false)
        guard enableDualANE && isANEVisionReady() else {
            return (gpuModel, nil)
        }
        if let existing = loadedANEHelper {
            return (gpuModel, existing)
        }
        let anePlacement = ClipstralPlacement(
            text: .gpu,
            vision: .neuralEngine,
            temporal: .gpu,
            textVariantID: variantID,
            visionVariantID: "ane-fp16",
            temporalVariantID: variantID
        )
        let helper = try? await MistralMultimodalEmbed(
            bundleURL: bundleRoot,
            variant: variantID,
            placement: anePlacement,
            loadVision: true,
            loadTemporal: false
        )
        loadedANEHelper = helper
        return (gpuModel, helper)
    }

    public func embedText(_ text: String, variantID: String = defaultVariantID, preferANE: Bool = false) async throws -> [Float] {
        let model = try await ensureLoaded(variantID: variantID, preferANE: preferANE)
        return try await model.embed(text: text)
    }

    public func embedTexts(_ texts: [String], variantID: String = defaultVariantID, preferANE: Bool = false) async throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        let model = try await ensureLoaded(variantID: variantID, preferANE: preferANE)
        return try await model.embed(texts: texts)
    }

    public func embedImage(_ image: CGImage, size: Int = 336, variantID: String = defaultVariantID, preferANE: Bool = false) async throws -> [Float] {
        let model = try await ensureLoaded(variantID: variantID, preferANE: preferANE)
        let transform: ClipstralTransform = loadedUseANE ? .centerCrop : .keepRatio
        let effectiveSize = loadedUseANE ? Self.nearestANEBucketSize(size) : size
        return try await model.embed(image: image, size: effectiveSize, transform: transform, resampler: .area)
    }

    public func embedImages(_ images: [CGImage], size: Int = 336, variantID: String = defaultVariantID, preferANE: Bool = false) async throws -> [[Float]] {
        guard !images.isEmpty else { return [] }
        let model = try await ensureLoaded(variantID: variantID, preferANE: preferANE)
        let transform: ClipstralTransform = loadedUseANE ? .centerCrop : .keepRatio
        let effectiveSize = loadedUseANE ? Self.nearestANEBucketSize(size) : size
        return try await model.embed(images: images, size: effectiveSize, transform: transform, resampler: .area)
    }

    public nonisolated static func nearestANEBucketSize(_ requested: Int) -> Int {
        if requested <= 280 { return 224 }
        if requested <= 392 { return 336 }
        return 448
    }

    public func embedVideoClip(url: URL, frameCount: Int = 16, size: Int = 224, variantID: String = defaultVariantID, preferANE: Bool = false) async throws -> [Float] {
        let model = try await ensureLoaded(variantID: variantID, preferANE: preferANE)
        return try await model.embed(videoURL: url, frameCount: frameCount, size: size, transform: .keepRatio, resampler: .area)
    }

    public func embedVideoFrames(_ frames: [CGImage], size: Int = 224, variantID: String = defaultVariantID, preferANE: Bool = false) async throws -> [Float] {
        guard !frames.isEmpty else { return [] }
        let model = try await ensureLoaded(variantID: variantID, preferANE: preferANE)
        return try await model.embed(videoFrames: frames, size: size, transform: .keepRatio, resampler: .area)
    }

    private func ensureLoaded(variantID: String, preferANE: Bool) async throws -> MistralMultimodalEmbed {
        let effectiveANE = preferANE && isANEVisionReady()
        if let loadedModel, loadedVariantID == variantID, loadedUseANE == effectiveANE {
            return loadedModel
        }
        let placement: ClipstralPlacement = if effectiveANE {
            ClipstralPlacement(
                text: .gpu,
                vision: .neuralEngine,
                temporal: .gpu,
                textVariantID: variantID,
                visionVariantID: "ane-fp16",
                temporalVariantID: variantID
            )
        } else {
            ClipstralPlacement(text: .gpu, vision: .gpu, temporal: .gpu)
        }
        let model = try await MistralMultimodalEmbed(
            bundleURL: bundleRoot,
            variant: variantID,
            placement: placement,
            loadVision: true,
            loadTemporal: true
        )
        loadedModel = model
        loadedVariantID = variantID
        loadedUseANE = effectiveANE
        return model
    }
}
