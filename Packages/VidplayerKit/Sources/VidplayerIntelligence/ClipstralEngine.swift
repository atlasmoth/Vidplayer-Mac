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

    public func isVariantReady(_ variantID: String = defaultVariantID) -> Bool {
        let fm = FileManager.default
        let required = [
            "manifest.json",
            "tokenizer.json",
            "\(variantID)/text.aimodel",
            "\(variantID)/vision.aimodel",
            "\(variantID)/temporal.aimodel",
        ]
        return required.allSatisfy { fm.fileExists(atPath: bundleRoot.appendingPathComponent($0).path) }
    }

    public func isANEVisionReady() -> Bool {
        FileManager.default.fileExists(atPath: bundleRoot.appendingPathComponent("ane-fp16/vision.aimodel").path)
    }

    public func downloadVariant(
        variantID: String = defaultVariantID,
        includeANEVision: Bool = false,
        onProgress: @Sendable (Int64, Int64, String) -> Void
    ) async throws {
        var files: [String] = [
            "manifest.json",
            "tokenizer.json",
            "\(variantID)/text.aimodel",
            "\(variantID)/vision.aimodel",
            "\(variantID)/temporal.aimodel",
        ]
        if includeANEVision {
            files.append("ane-fp16/vision.aimodel")
        }

        let estimatedTotal: Int64 = (variantID == "gpu-fp16" ? 2_606_000_000 : 1_638_000_000) + (includeANEVision ? 858_000_000 : 0)
        var completedBytes: Int64 = 0

        for remotePath in files {
            try Task.checkCancellation()
            let dest = bundleRoot.appendingPathComponent(remotePath)
            if FileManager.default.fileExists(atPath: dest.path),
               let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
               let sz = attrs[.size] as? Int64, sz > 0
            {
                completedBytes += sz
                onProgress(completedBytes, max(estimatedTotal, completedBytes), remotePath)
                continue
            }

            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let url = URL(string: "https://huggingface.co/\(Self.repoID)/resolve/main/\(remotePath)") else {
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
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw NSError(domain: "ClipstralEngine", code: code, userInfo: [NSLocalizedDescriptionKey: "Download failed for \(remotePath) (HTTP \(code))"])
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
        loadedVariantID = nil
        try? FileManager.default.removeItem(at: bundleRoot)
        try? FileManager.default.createDirectory(at: bundleRoot, withIntermediateDirectories: true)
    }

    public func unload() {
        loadedModel = nil
        loadedVariantID = nil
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
        return try await model.embed(image: image, size: size, transform: .keepRatio, resampler: .area)
    }

    public func embedImages(_ images: [CGImage], size: Int = 336, variantID: String = defaultVariantID, preferANE: Bool = false) async throws -> [[Float]] {
        guard !images.isEmpty else { return [] }
        let model = try await ensureLoaded(variantID: variantID, preferANE: preferANE)
        return try await model.embed(images: images, size: size, transform: .keepRatio, resampler: .area)
    }

    public func embedVideoClip(url: URL, frameCount: Int = 16, size: Int = 224, variantID: String = defaultVariantID, preferANE: Bool = false) async throws -> [Float] {
        let model = try await ensureLoaded(variantID: variantID, preferANE: preferANE)
        return try await model.embed(videoURL: url, frameCount: frameCount, size: size, transform: .keepRatio, resampler: .area)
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
