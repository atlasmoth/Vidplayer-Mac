import AVFoundation
import Foundation
import Speech
import VidplayerModels

@MainActor
@Observable
public final class OfflineSpeechService: NSObject, AVSpeechSynthesizerDelegate {
    public private(set) var generationProgress = SubtitleGenerationProgress()
    public private(set) var availableVoices: [AVSpeechSynthesisVoice] = []
    public var onDubbingAudioDuckChanged: ((Bool) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private let coordinator: VisualIndexCoordinator

    public init(coordinator: VisualIndexCoordinator) {
        self.coordinator = coordinator
        super.init()
        synthesizer.delegate = self
        reloadVoices()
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

    public func speakSubtitle(_ text: String, voiceIdentifier: String, rate: Double) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: clean)
        if let matched = AVSpeechSynthesisVoice(identifier: voiceIdentifier) {
            utterance.voice = matched
        } else if let best = availableVoices.first {
            utterance.voice = best
        }
        utterance.rate = Float(min(max(AVSpeechUtteranceDefaultSpeechRate * Float(rate), 0.35), 0.65))
        onDubbingAudioDuckChanged?(true)
        synthesizer.speak(utterance)
    }

    public func stopDubbing() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        onDubbingAudioDuckChanged?(false)
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if !self.synthesizer.isSpeaking {
                self.onDubbingAudioDuckChanged?(false)
            }
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if !self.synthesizer.isSpeaking {
                self.onDubbingAudioDuckChanged?(false)
            }
        }
    }

    public func generateOfflineSubtitles(for video: VideoItem) async -> URL? {
        guard let videoURL = video.url else { return nil }
        generationProgress = SubtitleGenerationProgress(
            isGenerating: true,
            fraction: 0.08,
            statusLabel: "Checking Apple on-device speech recognition…"
        )

        let authStatus = await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
        guard authStatus == .authorized else {
            generationProgress = SubtitleGenerationProgress(
                isGenerating: false,
                errorMessage: "Speech recognition permission denied in macOS Privacy settings."
            )
            return nil
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable
        else {
            generationProgress = SubtitleGenerationProgress(
                isGenerating: false,
                errorMessage: "On-device Speech recognizer unavailable on this Mac."
            )
            return nil
        }

        generationProgress = SubtitleGenerationProgress(
            isGenerating: true,
            fraction: 0.25,
            statusLabel: "Extracting audio track…"
        )

        let tempAudioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vidplayer_stt_\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tempAudioURL) }

        do {
            let asset = AVURLAsset(url: videoURL)
            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                throw NSError(domain: "OfflineSpeech", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot export audio from this video format"])
            }
            try await exporter.export(to: tempAudioURL, as: .m4a)

            generationProgress = SubtitleGenerationProgress(
                isGenerating: true,
                fraction: 0.50,
                statusLabel: "Transcribing offline on Apple Silicon…"
            )

            let request = SFSpeechURLRecognitionRequest(url: tempAudioURL)
            request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
            request.shouldReportPartialResults = false

            let segments: [(startMs: Int64, endMs: Int64, text: String)] = try await withCheckedThrowingContinuation { cont in
                recognizer.recognitionTask(with: request) { result, error in
                    if let error {
                        cont.resume(throwing: error)
                        return
                    }
                    guard let result, result.isFinal else { return }
                    let grouped = Self.groupSegments(result.bestTranscription.segments)
                    cont.resume(returning: grouped)
                }
            }

            let srtURL = Self.subtitleDestinationURL(for: video)
            let srtText = Self.formatSRT(segments)
            try srtText.write(to: srtURL, atomically: true, encoding: .utf8)

            // Index spoken quotes directly into Clipstral vector space for quote-to-timestamp search!
            if coordinator.modelState.status == .ready && !segments.isEmpty {
                generationProgress = SubtitleGenerationProgress(
                    isGenerating: true,
                    fraction: 0.85,
                    statusLabel: "Indexing spoken quotes into Clipstral…"
                )
                let texts = segments.map(\.text)
                if let vecs = try? await coordinator.engine.embedTexts(texts) {
                    let quoteEntries = zip(segments, vecs).map { ($0.startMs, $1) }
                    await coordinator.vectorStore.appendSpokenQuotes(
                        videoId: video.id,
                        sourceId: video.sourceId,
                        entries: quoteEntries
                    )
                    await coordinator.refreshState()
                }
            }

            generationProgress = SubtitleGenerationProgress(
                isGenerating: false,
                fraction: 1.0,
                statusLabel: "Offline subtitles ready & quote-searchable",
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

    private static func subtitleDestinationURL(for video: VideoItem) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Vidplayer/GeneratedSubtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(video.id).ai.srt")
    }

    private static func groupSegments(_ segments: [SFTranscriptionSegment]) -> [(Int64, Int64, String)] {
        guard !segments.isEmpty else { return [] }
        var out: [(Int64, Int64, String)] = []
        var bucket: [SFTranscriptionSegment] = []

        func flush() {
            guard let first = bucket.first, let last = bucket.last else { return }
            let startMs = Int64(first.timestamp * 1_000)
            let endMs = Int64((last.timestamp + max(last.duration, 0.35)) * 1_000)
            let text = bucket.map(\.substring).joined(separator: " ")
            out.append((startMs, max(endMs, startMs + 500), text))
            bucket.removeAll()
        }

        for seg in segments {
            if let first = bucket.first,
               (seg.timestamp - first.timestamp >= 4.2 || bucket.count >= 12)
            {
                flush()
            }
            bucket.append(seg)
        }
        flush()
        return out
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
}
