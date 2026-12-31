import CLiteRTLM
import Foundation

public enum LiteRTLMBackend: Sendable, Hashable {
    case gpu
    case cpu(threadCount: Int? = nil)

    public var rawValue: String {
        switch self {
        case .gpu: "gpu"
        case .cpu: "cpu"
        }
    }
}

public enum LiteRTLMInputContent: Sendable {
    case text(String)
    case imageData(Data)
}

public struct LiteRTLMEmbeddingConfig: Sendable, Hashable {
    public let modelPath: String
    public let backend: LiteRTLMBackend
    public let visionBackend: LiteRTLMBackend?
    public let cacheDir: String?
    public let visionTokensPerImage: Int?
    public let minVisionTokensPerImage: Int?

    public init(
        modelPath: String,
        backend: LiteRTLMBackend = .gpu,
        visionBackend: LiteRTLMBackend? = .gpu,
        cacheDir: String? = nil,
        visionTokensPerImage: Int? = 70,
        minVisionTokensPerImage: Int? = nil
    ) {
        self.modelPath = modelPath
        self.backend = backend
        self.visionBackend = visionBackend
        self.cacheDir = cacheDir
        self.visionTokensPerImage = visionTokensPerImage
        self.minVisionTokensPerImage = minVisionTokensPerImage
    }
}

public struct LiteRTLMEmbeddingOptions: Sendable, Hashable {
    public let normalize: Bool
    public let insertSpecialTokens: Bool
    public let outputSize: Int?
    public let visionTokensPerImage: Int?

    public init(
        normalize: Bool = true,
        insertSpecialTokens: Bool = true,
        outputSize: Int? = 512,
        visionTokensPerImage: Int? = 70
    ) {
        self.normalize = normalize
        self.insertSpecialTokens = insertSpecialTokens
        self.outputSize = outputSize
        self.visionTokensPerImage = visionTokensPerImage
    }
}

public enum LiteRTLMEmbeddingError: Error, LocalizedError, Sendable {
    case notInitialized
    case nativeFailure(operation: String, code: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "LiteRT-LM EmbeddingEngine is not initialized"
        case .nativeFailure(let op, let code, let msg):
            return "\(op) failed (code \(code)): \(msg)"
        }
    }
}

private final class EngineHandleBox: @unchecked Sendable {
    var ptr: OpaquePointer?

    deinit {
        if let ptr {
            litert_lm_embedding_engine_delete(ptr)
        }
    }
}

/// Lightweight Swift 6 actor wrapping LiteRT-LM's native `CLiteRTLM` C embedding engine.
public actor LiteRTLEmbeddingEngine {
    public let config: LiteRTLMEmbeddingConfig
    private let box = EngineHandleBox()

    public init(config: LiteRTLMEmbeddingConfig) {
        self.config = config
    }

    public var isInitialized: Bool { box.ptr != nil }

    public func initialize() throws {
        guard box.ptr == nil else { return }

        var settings: OpaquePointer?
        let createStatus = litert_lm_embedding_engine_settings_create(
            config.modelPath,
            config.backend.rawValue,
            config.visionBackend?.rawValue,
            nil,
            &settings
        )
        try Self.check(createStatus, op: "litert_lm_embedding_engine_settings_create")
        guard let settings else {
            throw LiteRTLMEmbeddingError.nativeFailure(
                operation: "litert_lm_embedding_engine_settings_create",
                code: -1,
                message: "Returned null settings handle"
            )
        }
        defer { litert_lm_embedding_engine_settings_delete(settings) }

        if case .cpu(let threads) = config.backend, let threads, threads > 0 {
            try Self.check(
                litert_lm_embedding_engine_settings_set_num_threads(settings, Int32(threads)),
                op: "litert_lm_embedding_engine_settings_set_num_threads"
            )
        }
        if let cacheDir = config.cacheDir {
            try Self.check(
                litert_lm_embedding_engine_settings_set_cache_dir(settings, cacheDir),
                op: "litert_lm_embedding_engine_settings_set_cache_dir"
            )
        }
        if let tokens = config.visionTokensPerImage {
            try Self.check(
                litert_lm_embedding_engine_settings_set_vision_tokens_per_image(settings, Int32(tokens)),
                op: "litert_lm_embedding_engine_settings_set_vision_tokens_per_image"
            )
        }
        if let minTokens = config.minVisionTokensPerImage, minTokens >= 0 {
            try Self.check(
                litert_lm_embedding_engine_settings_set_min_vision_tokens_per_image(settings, Int32(minTokens)),
                op: "litert_lm_embedding_engine_settings_set_min_vision_tokens_per_image"
            )
        }

        var engineHandle: OpaquePointer?
        try Self.check(
            litert_lm_embedding_engine_create(settings, &engineHandle),
            op: "litert_lm_embedding_engine_create"
        )
        guard let engineHandle else {
            throw LiteRTLMEmbeddingError.nativeFailure(
                operation: "litert_lm_embedding_engine_create",
                code: -1,
                message: "Returned null engine handle"
            )
        }
        box.ptr = engineHandle
    }

    public func close() {
        if let ptr = box.ptr {
            box.ptr = nil
            litert_lm_embedding_engine_delete(ptr)
        }
    }

    public func computeEmbedding(
        contents: [LiteRTLMInputContent],
        options: LiteRTLMEmbeddingOptions = LiteRTLMEmbeddingOptions()
    ) throws -> [Float] {
        guard let handle = box.ptr else { throw LiteRTLMEmbeddingError.notInitialized }

        var inputs: [OpaquePointer?] = []
        inputs.reserveCapacity(contents.count)
        defer {
            for ptr in inputs {
                if let ptr { litert_lm_input_data_delete(ptr) }
            }
        }
        for item in contents {
            inputs.append(try Self.makeInputData(item))
        }

        let opts = try Self.makeOptions(options)
        defer { litert_lm_embedding_options_delete(opts) }

        var response: OpaquePointer?
        let status = inputs.withUnsafeBufferPointer { buf in
            litert_lm_embedding_engine_compute_embedding(
                handle,
                buf.baseAddress,
                buf.count,
                opts,
                &response
            )
        }
        try Self.check(status, op: "litert_lm_embedding_engine_compute_embedding")
        guard let response else {
            throw LiteRTLMEmbeddingError.nativeFailure(
                operation: "litert_lm_embedding_engine_compute_embedding",
                code: -1,
                message: "Returned null response"
            )
        }
        defer { litert_lm_embedding_response_delete(response) }
        return try Self.readResponse(response)
    }

    public func computeEmbeddingBatch(
        contentsBatch: [[LiteRTLMInputContent]],
        options: LiteRTLMEmbeddingOptions = LiteRTLMEmbeddingOptions()
    ) throws -> [[Float]] {
        guard let handle = box.ptr else { throw LiteRTLMEmbeddingError.notInitialized }
        guard !contentsBatch.isEmpty else { return [] }

        var flatInputs: [OpaquePointer?] = []
        var counts: [Int] = []
        counts.reserveCapacity(contentsBatch.count)
        defer {
            for ptr in flatInputs {
                if let ptr { litert_lm_input_data_delete(ptr) }
            }
        }

        for req in contentsBatch {
            let start = flatInputs.count
            for item in req {
                flatInputs.append(try Self.makeInputData(item))
            }
            counts.append(flatInputs.count - start)
        }

        let opts = try Self.makeOptions(options)
        defer { litert_lm_embedding_options_delete(opts) }

        var responsesHandle: OpaquePointer?
        let status: LiteRtLmStatusCode = flatInputs.withUnsafeBufferPointer { flatBuf in
            var reqPtrs: [UnsafePointer<OpaquePointer?>?] = []
            reqPtrs.reserveCapacity(counts.count)
            var offset = 0
            for c in counts {
                if c == 0 {
                    reqPtrs.append(nil)
                } else {
                    reqPtrs.append(flatBuf.baseAddress.map { $0 + offset })
                    offset += c
                }
            }
            return reqPtrs.withUnsafeBufferPointer { batchBuf in
                counts.withUnsafeBufferPointer { countBuf in
                    litert_lm_embedding_engine_compute_embedding_batch(
                        handle,
                        batchBuf.baseAddress,
                        countBuf.baseAddress,
                        contentsBatch.count,
                        opts,
                        &responsesHandle
                    )
                }
            }
        }
        try Self.check(status, op: "litert_lm_embedding_engine_compute_embedding_batch")
        guard let responsesHandle else {
            throw LiteRTLMEmbeddingError.nativeFailure(
                operation: "litert_lm_embedding_engine_compute_embedding_batch",
                code: -1,
                message: "Returned null responses handle"
            )
        }
        defer { litert_lm_embedding_responses_delete(responsesHandle) }

        var outCount: Int = 0
        try Self.check(
            litert_lm_embedding_responses_get_size(responsesHandle, &outCount),
            op: "litert_lm_embedding_responses_get_size"
        )
        var results: [[Float]] = []
        results.reserveCapacity(outCount)
        for i in 0 ..< outCount {
            var itemPtr: OpaquePointer?
            try Self.check(
                litert_lm_embedding_responses_get_at(responsesHandle, i, &itemPtr),
                op: "litert_lm_embedding_responses_get_at"
            )
            guard let itemPtr else {
                results.append([])
                continue
            }
            results.append(try Self.readResponse(itemPtr))
        }
        return results
    }

    private static func makeInputData(_ content: LiteRTLMInputContent) throws -> OpaquePointer {
        var ptr: OpaquePointer?
        let status: LiteRtLmStatusCode
        switch content {
        case .text(let text):
            status = text.withCString { cStr in
                litert_lm_input_data_create(kLiteRtLmInputDataTypeText, cStr, text.utf8.count, &ptr)
            }
        case .imageData(let data):
            status = data.withUnsafeBytes { raw in
                litert_lm_input_data_create(kLiteRtLmInputDataTypeImage, raw.baseAddress, data.count, &ptr)
            }
        }
        try check(status, op: "litert_lm_input_data_create")
        guard let ptr else {
            throw LiteRTLMEmbeddingError.nativeFailure(
                operation: "litert_lm_input_data_create",
                code: -1,
                message: "Returned null input handle"
            )
        }
        return ptr
    }

    private static func makeOptions(_ options: LiteRTLMEmbeddingOptions) throws -> OpaquePointer {
        var handle: OpaquePointer?
        try check(litert_lm_embedding_options_create(&handle), op: "litert_lm_embedding_options_create")
        guard let handle else {
            throw LiteRTLMEmbeddingError.nativeFailure(
                operation: "litert_lm_embedding_options_create",
                code: -1,
                message: "Returned null options handle"
            )
        }
        do {
            try check(
                litert_lm_embedding_options_set_normalize(handle, options.normalize),
                op: "litert_lm_embedding_options_set_normalize"
            )
            try check(
                litert_lm_embedding_options_set_insert_special_tokens(handle, options.insertSpecialTokens),
                op: "litert_lm_embedding_options_set_insert_special_tokens"
            )
            if let outputSize = options.outputSize {
                try check(
                    litert_lm_embedding_options_set_output_size(handle, Int32(outputSize)),
                    op: "litert_lm_embedding_options_set_output_size"
                )
            }
            if let visionTokens = options.visionTokensPerImage {
                try check(
                    litert_lm_embedding_options_set_vision_tokens_per_image(handle, Int32(visionTokens)),
                    op: "litert_lm_embedding_options_set_vision_tokens_per_image"
                )
            }
            return handle
        } catch {
            litert_lm_embedding_options_delete(handle)
            throw error
        }
    }

    private static func readResponse(_ response: OpaquePointer) throws -> [Float] {
        var size: Int = 0
        try check(
            litert_lm_embedding_response_get_size(response, &size),
            op: "litert_lm_embedding_response_get_size"
        )
        guard size > 0 else { return [] }
        var values: UnsafePointer<Float>?
        try check(
            litert_lm_embedding_response_get_values(response, &values),
            op: "litert_lm_embedding_response_get_values"
        )
        guard let values else { return [] }
        return Array(UnsafeBufferPointer(start: values, count: size))
    }

    private static func check(_ status: LiteRtLmStatusCode, op: String) throws {
        guard status == kLiteRtLmStatusOk else {
            let msg: String
            if let cMsg = litert_lm_get_last_error_message() {
                msg = String(cString: cMsg)
            } else {
                msg = "Unknown LiteRT-LM error"
            }
            throw LiteRTLMEmbeddingError.nativeFailure(operation: op, code: Int32(status.rawValue), message: msg)
        }
    }
}
