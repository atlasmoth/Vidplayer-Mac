import Foundation
import PhononTTS

/// Dynamic-framework boundary around Gradium PhononTTS (Core ML 8 · ANE)
/// so its Rust static runtime stays isolated from MPVKit's Libdovi Rust runtime.
public final class GradiumPhononRuntime: @unchecked Sendable {
    private var engine: Phonon?
    private var player: PhononPlayer?

    public static var defaultModelsDirectory: URL {
        PhononModels.defaultDirectory
    }

    public static func isInstalled() -> Bool {
        PhononModels.isInstalled()
    }

    public static func installBundled(from source: URL) throws {
        try PhononModels.install(bundled: source)
    }

    public static func deleteInstalled() {
        try? FileManager.default.removeItem(at: PhononModels.defaultDirectory)
    }

    public init() {}

    public var isLoaded: Bool { engine != nil }
    public var voices: [String] { engine?.voices ?? [] }
    public var currentVoice: String { engine?.voice ?? "" }

    public func load() async throws -> [String] {
        let dir = PhononModels.defaultDirectory
        let loaded = try await Phonon.load(models: dir, language: .english, computeUnit: .neuralEngine)
        if player == nil {
            player = try PhononPlayer(configureSession: false)
        }
        engine = loaded
        return loaded.voices
    }

    public func unload() {
        player?.stop()
        engine = nil
    }

    public func stop() {
        player?.stop()
    }

    public func speak(_ text: String, voice: String?) async throws {
        guard let engine, let player else { return }
        if let voice, engine.voices.contains(voice), engine.voice != voice {
            try await engine.setVoice(voice)
        }
        try await player.play(engine.stream(text))
    }
}
