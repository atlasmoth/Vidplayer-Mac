import AVFoundation
import Foundation
import Speech
import VidplayerModels
import VidplayerPhonon

@MainActor
@Observable
public final class OfflineSpeechService: NSObject, AVSpeechSynthesizerDelegate {
    private nonisolated static let phononBundleZipURL = URL(
        string: "https://github.com/gradium-ai/xn-ptts/releases/download/v0.10.0/phonon-31m-en-coreml.zip"
    )!
    private nonisolated static let phononExpectedBytes: Int64 = 95_743_095

    public private(set) var generationProgress = SubtitleGenerationProgress()
    public private(set) var phononState = PhononModelState()
    public private(set) var availableVoices: [AVSpeechSynthesisVoice] = []
    public var onDubbingAudioDuckChanged: ((Bool) -> Void)?

    private let fallbackSynthesizer = AVSpeechSynthesizer()
    private let coordinator: VisualIndexCoordinator

    private let phononRuntime = GradiumPhononRuntime()
    private var phononSpeakTask: Task<Void, Never>?
    private var phononDownloadTask: Task<Void, Never>?

    public init(coordinator: VisualIndexCoordinator) {
        self.coordinator = coordinator
        super.init()
        fallbackSynthesizer.delegate = self
        reloadVoices()
        Task { await refreshPhononState() }
    }

    public var isUsingGradiumPhonon: Bool {
        phononState.status == .ready && phononRuntime.isLoaded
    }

    public func reloadVoices() {
        let all = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .sorted {
                if $0.quality.rawValue != $1.quality.rawValue {
                    return $0.quality.rawValue > $1.quality.rawValue
                }
                return $0.name < $1.name
            }
        availableVoices = all
    }

    // MARK: - Gradium Phonon TTS (Core ML 8 · Apple Neural Engine)

    public func refreshPhononState() async {
        guard phononDownloadTask == nil else { return }
        if GradiumPhononRuntime.isInstalled() {
            if phononRuntime.isLoaded {
                phononState = PhononModelState(
                    status: .ready,
                    downloadedBytes: Self.phononExpectedBytes,
                    totalBytes: Self.phononExpectedBytes,
                    voices: phononRuntime.voices
                )
            } else {
                await loadInstalledPhonon()
            }
        } else {
            phononRuntime.unload()
            phononState = PhononModelState(status: .notDownloaded)
        }
    }

    public func downloadPhononModel() {
        phononDownloadTask?.cancel()
        phononDownloadTask = Task { [weak self] in
            guard let self else { return }
            phononState = PhononModelState(
                status: .downloading,
                downloadedBytes: 0,
                totalBytes: Self.phononExpectedBytes
            )
            do {
                let zipTemp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("phonon-31m-en-coreml-\(UUID().uuidString).zip")
                let extractTemp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("phonon-extract-\(UUID().uuidString)", isDirectory: true)
                defer {
                    try? FileManager.default.removeItem(at: zipTemp)
                    try? FileManager.default.removeItem(at: extractTemp)
                }

                try await Self.downloadArchive(from: Self.phononBundleZipURL, to: zipTemp) { [weak self] done, total in
                    Task { @MainActor in
                        self?.phononState.downloadedBytes = done
                        if total > 0 { self?.phononState.totalBytes = total }
                    }
                }

                try Task.checkCancellation()
                phononState.status = .compiling

                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.createDirectory(at: extractTemp, withIntermediateDirectories: true)
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
                    proc.arguments = ["-oq", zipTemp.path, "-d", extractTemp.path]
                    try proc.run()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else {
                        throw NSError(domain: "GradiumPhonon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to unpack Gradium Phonon Core ML bundle"])
                    }

                    guard let bundleDir = Self.locateBundleRoot(in: extractTemp) else {
                        throw NSError(domain: "GradiumPhonon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Gradium Phonon bundle.json not found in archive"])
                    }
                    try GradiumPhononRuntime.installBundled(from: bundleDir)
                }.value

                phononDownloadTask = nil
                await loadInstalledPhonon()
            } catch is CancellationError {
                phononDownloadTask = nil
                await refreshPhononState()
            } catch {
                phononDownloadTask = nil
                phononState = PhononModelState(
                    status: .failed,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    public func cancelPhononDownload() {
        phononDownloadTask?.cancel()
        phononDownloadTask = nil
        Task { await refreshPhononState() }
    }

    public func deletePhononModel() {
        phononDownloadTask?.cancel()
        phononDownloadTask = nil
        stopDubbing()
        phononRuntime.unload()
        GradiumPhononRuntime.deleteInstalled()
        phononState = PhononModelState(status: .notDownloaded)
    }

    private func loadInstalledPhonon() async {
        guard GradiumPhononRuntime.isInstalled() else {
            phononState = PhononModelState(status: .notDownloaded)
            return
        }
        phononState = PhononModelState(
            status: .compiling,
            downloadedBytes: Self.phononExpectedBytes,
            totalBytes: Self.phononExpectedBytes
        )
        do {
            let voices = try await phononRuntime.load()
            phononState = PhononModelState(
                status: .ready,
                downloadedBytes: Self.phononExpectedBytes,
                totalBytes: Self.phononExpectedBytes,
                voices: voices
            )
        } catch {
            phononState = PhononModelState(
                status: .failed,
                errorMessage: error.localizedDescription
            )
        }
    }

    // MARK: - Live AI Subtitle Dubbing

    public func speakSubtitle(_ text: String, voiceIdentifier: String, rate: Double) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        if phononRuntime.isLoaded {
            phononSpeakTask?.cancel()
            phononRuntime.stop()
            let chosenVoice = voiceIdentifier.hasPrefix("phonon:")
                ? String(voiceIdentifier.dropFirst("phonon:".count))
                : nil

            onDubbingAudioDuckChanged?(true)
            let runtime = phononRuntime
            phononSpeakTask = Task { [weak self] in
                do {
                    try await runtime.speak(clean, voice: chosenVoice)
                    // Brief tail to let final 80ms PCM frame finish playing smoothly before unducking
                    try? await Task.sleep(for: .milliseconds(220))
                } catch {
                    // Clean cancellation or synthesis interruption
                }
                if !Task.isCancelled {
                    self?.onDubbingAudioDuckChanged?(false)
                }
            }
            return
        }

        // Zero-download fallback via system AVSpeechSynthesizer
        if fallbackSynthesizer.isSpeaking {
            fallbackSynthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: clean)
        if let matched = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = matched
        } else if let best = availableVoices.first {
            utterance.voice = best
        }
        utterance.rate = Float(min(max(AVSpeechUtteranceDefaultSpeechRate * Float(rate), 0.35), 0.65))
        onDubbingAudioDuckChanged?(true)
        fallbackSynthesizer.speak(utterance)
    }

    public func stopDubbing() {
        phononSpeakTask?.cancel()
        phononSpeakTask = nil
        phononRuntime.stop()
        if fallbackSynthesizer.isSpeaking {
            fallbackSynthesizer.stopSpeaking(at: .immediate)
        }
        onDubbingAudioDuckChanged?(false)
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if !self.fallbackSynthesizer.isSpeaking {
                self.onDubbingAudioDuckChanged?(false)
            }
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if !self.fallbackSynthesizer.isSpeaking {
                self.onDubbingAudioDuckChanged?(false)
            }
        }
    }

    // MARK: - Modern macOS 26/27 SpeechAnalyzer + SpeechTranscriber (Offline STT)

    public func generateOfflineSubtitles(for video: VideoItem) async -> URL? {
        guard let videoURL = video.url else { return nil }
        generationProgress = SubtitleGenerationProgress(
            isGenerating: true,
            fraction: 0.08,
            statusLabel: "Preparing Apple SpeechAnalyzer offline model…"
        )

        let tempAudioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidplayer_stt_\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        do {
            guard SpeechTranscriber.isAvailable else {
                throw NSError(domain: "OfflineSpeech", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "On-device SpeechTranscriber is unavailable on this Mac.",
                ])
            }

            let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
                ?? Locale(identifier: "en-US")
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [],
                attributeOptions: [.audioTimeRange]
            )

            if let installRequest = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                generationProgress = SubtitleGenerationProgress(
                    isGenerating: true,
                    fraction: 0.16,
                    statusLabel: "Installing Apple on-device neural speech model…"
                )
                try await installRequest.downloadAndInstall()
            }

            generationProgress = SubtitleGenerationProgress(
                isGenerating: true,
                fraction: 0.30,
                statusLabel: "Extracting audio track…"
            )

            let asset = AVURLAsset(url: videoURL)
            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                throw NSError(domain: "OfflineSpeech", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Cannot export audio from this video format",
                ])
            }
            try await exporter.export(to: tempAudioURL, as: .m4a)

            generationProgress = SubtitleGenerationProgress(
                isGenerating: true,
                fraction: 0.50,
                statusLabel: "Transcribing offline with Apple SpeechAnalyzer…"
            )

            let audioFile = try AVAudioFile(forReading: tempAudioURL)
            let analyzer = SpeechAnalyzer(modules: [transcriber])

            let collectTask = Task { () throws -> [(startMs: Int64, endMs: Int64, text: String)] in
                var cues: [(Int64, Int64, String)] = []
                for try await result in transcriber.results {
                    guard result.isFinal else { continue }
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let startSec = max(0, result.range.start.seconds.isFinite ? result.range.start.seconds : 0)
                    let durSec = result.range.duration.seconds.isFinite ? max(result.range.duration.seconds, 0.5) : 2.5
                    let startMs = Int64(startSec * 1_000)
                    let endMs = max(startMs + 500, Int64((startSec + durSec) * 1_000))
                    cues.append((startMs, endMs, text))
                }
                return cues
            }

            if let lastSample = try await analyzer.analyzeSequence(from: audioFile) {
                try await analyzer.finalizeAndFinish(through: lastSample)
            } else {
                await analyzer.cancelAndFinishNow()
            }

            let segments = try await collectTask.value
            let srtURL = Self.subtitleDestinationURL(for: video)
            let srtText = Self.formatSRT(segments)
            try srtText.write(to: srtURL, atomically: true, encoding: .utf8)

            // Index spoken quotes directly into EmbeddingGemma 2 vector space for quote-to-timestamp search
            if coordinator.modelState.status == .ready && !segments.isEmpty {
                generationProgress = SubtitleGenerationProgress(
                    isGenerating: true,
                    fraction: 0.85,
                    statusLabel: "Indexing spoken quotes into EmbeddingGemma 2…"
                )
                let prompts = segments.map {
                    EmbeddingGemmaEngine.documentPrompt(title: video.title, text: $0.text) ?? $0.text
                }
                if let vecs = try? await coordinator.engine.embedDocuments(prompts) {
                    var quoteEntries: [(Int64, [Float])] = []
                    quoteEntries.reserveCapacity(segments.count)
                    for (seg, maybeVec) in zip(segments, vecs) {
                        if let vec = maybeVec {
                            quoteEntries.append((seg.startMs, vec))
                        }
                    }
                    if !quoteEntries.isEmpty {
                        await coordinator.vectorStore.appendSpokenQuotes(
                            videoId: video.id,
                            sourceId: video.sourceId,
                            entries: quoteEntries
                        )
                        await coordinator.refreshState()
                    }
                }
            }

            generationProgress = SubtitleGenerationProgress(
                isGenerating: false,
                fraction: 1.0,
                statusLabel: "Offline subtitles ready (\(segments.count) lines) & quote-searchable",
                generatedURLString: srtURL.absoluteString
            )
            return srtURL
        } catch {
            generationProgress = SubtitleGenerationProgress(
                isGenerating: false,
                errorMessage: error.localizedDescription
            )
            return nil
        }
    }

    // MARK: - Helpers

    private static func subtitleDestinationURL(for video: VideoItem) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Vidplayer/GeneratedSubtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(video.id).ai.srt")
    }

    private static func formatSRT(_ cues: [(startMs: Int64, endMs: Int64, text: String)]) -> String {
        cues.enumerated().map { idx, cue in
            "\(idx + 1)\n\(srtTimestamp(cue.startMs)) --> \(srtTimestamp(cue.endMs))\n\(cue.text)\n"
        }.joined(separator: "\n")
    }

    private static func srtTimestamp(_ ms: Int64) -> String {
        let clamped = max(0, ms)
        let h = clamped / 3_600_000
        let m = (clamped % 3_600_000) / 60_000
        let s = (clamped % 60_000) / 1_000
        let rem = clamped % 1_000
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, rem)
    }

    private nonisolated static func locateBundleRoot(in dir: URL) -> URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("bundle.json").path) {
            return dir
        }
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return nil
        }
        for item in items {
            if fm.fileExists(atPath: item.appendingPathComponent("bundle.json").path) {
                return item
            }
        }
        return nil
    }

    private nonisolated static func downloadArchive(
        from url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let (asyncBytes, response) = try await URLSession.shared.bytes(from: url)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw NSError(domain: "GradiumPhonon", code: 3, userInfo: [NSLocalizedDescriptionKey: "HTTP error downloading Gradium Phonon bundle"])
        }
        let expected = response.expectedContentLength > 0 ? response.expectedContentLength : Self.phononExpectedBytes
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        var buffer = Data()
        buffer.reserveCapacity(256 * 1024)
        var written: Int64 = 0
        var lastReport: Int64 = 0

        for try await byte in asyncBytes {
            buffer.append(byte)
            if buffer.count >= 256 * 1024 {
                try handle.write(contentsOf: buffer)
                written += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if written - lastReport >= 512 * 1024 {
                    lastReport = written
                    onProgress(written, expected)
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            written += Int64(buffer.count)
        }
        onProgress(written, expected)
    }
}
