import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VidplayerDesignSystem
import VidplayerModels

@MainActor
@Observable
public final class AdaptivePlaybackController {
    public let avBackend = AVFoundationBackend()
    public let mpvBackend = LibmpvBackend()

    public private(set) var activeBackend: PlaybackBackendKind = .avFoundation
    public private(set) var isPlaying = false
    public private(set) var isBuffering = false
    public private(set) var positionMs: Int64 = 0
    public private(set) var durationMs: Int64 = 0
    public private(set) var audioTracks: [AudioTrackOption] = []
    public private(set) var subtitleTracks: [SubtitleTrackOption] = []
    public private(set) var subtitlesDisabled = true
    public private(set) var activeSubtitleText: String?
    public private(set) var secondarySubtitleText: String?
    public private(set) var activeSubtitleCues: [SubtitleCue] = []
    public private(set) var ambientGlow: AmbientGlowPalette = .defaultWarm
    public private(set) var isPiPActive = false
    public private(set) var isTempSpeedBoostActive = false

    public var onEnded: (() -> Void)?
    public var onSubtitleCueChanged: ((String) -> Void)?

    private var tickerTask: Task<Void, Never>?
    private var pendingSeekTargetMs: Int64 = -1
    private var pendingSeekExpiresAt: Date = .distantPast
    private var currentRate: Double = 1.0
    private var rateBeforeBoost: Double = 1.0
    private var currentVolume: Float = 1.0
    private var currentMuted: Bool = false
    private var audioDuckedForDub: Bool = false
    private var subtitleDelayMs: Int64 = 0
    private var lastSpokenCue: String = ""
    private var glowSampleTick: Int = 0
    private var loadedExternalCues: [SubtitleCue] = []
    private var currentVideoURL: URL?

    public init() {
        avBackend.onPlaybackEnded = { [weak self] in self?.onEnded?() }
        mpvBackend.onPlaybackEnded = { [weak self] in self?.onEnded?() }
        avBackend.onPiPStateChanged = { [weak self] active in self?.isPiPActive = active }
        startTicker()
    }

    public func open(
        video: VideoItem,
        startMs: Int64,
        rate: Double,
        volume: Float,
        muted: Bool,
        restoredTrackSelection: VideoTrackSelection?
    ) async {
        guard let url = video.url else { return }
        currentVideoURL = url
        pendingSeekTargetMs = -1
        currentRate = rate
        currentVolume = volume
        currentMuted = muted
        activeSubtitleText = nil
        secondarySubtitleText = nil
        activeSubtitleCues = []
        loadedExternalCues = []
        lastSpokenCue = ""

        let isNetworkNonHLS = !url.isFileURL && !url.pathExtension.lowercased().contains("m3u8") && !url.pathExtension.lowercased().contains("mp4")
        let chosen: PlaybackBackendKind = (video.prefersMpvBackend || isNetworkNonHLS) ? .libmpv : .avFoundation
        if chosen != activeBackend {
            avBackend.stop()
            mpvBackend.stop()
            activeBackend = chosen
        }

        let effVol = effectiveVolume()
        switch activeBackend {
        case .avFoundation:
            await avBackend.load(url: url, startMs: startMs, rate: rate, volume: effVol, muted: muted)
        case .libmpv:
            mpvBackend.load(url: url, startMs: startMs, rate: rate, volume: effVol, muted: muted)
        }

        if let extURLStr = restoredTrackSelection?.externalSubtitleURLString,
           let extURL = URL(string: extURLStr),
           FileManager.default.fileExists(atPath: extURL.path)
        {
            await addExternalSubtitle(url: extURL)
        }

        try? await Task.sleep(for: .milliseconds(250))
        await refreshTracks()
        if let restoredTrackSelection {
            await applyRestoredTracks(restoredTrackSelection)
        }
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func play() {
        switch activeBackend {
        case .avFoundation: avBackend.play(rate: currentRate)
        case .libmpv: mpvBackend.play(rate: currentRate)
        }
        isPlaying = true
    }

    public func pause() {
        switch activeBackend {
        case .avFoundation: avBackend.pause()
        case .libmpv: mpvBackend.pause()
        }
        isPlaying = false
    }

    public func stop() {
        avBackend.stop()
        mpvBackend.stop()
        isPlaying = false
        positionMs = 0
        activeSubtitleText = nil
    }

    public func seek(toMs targetMs: Int64, exact: Bool = true) {
        let dur = durationMs
        let clamped = dur > 0 ? min(max(0, targetMs), dur) : max(0, targetMs)
        switch activeBackend {
        case .avFoundation: avBackend.seek(toMs: clamped, exact: exact)
        case .libmpv: mpvBackend.seek(toMs: clamped, exact: exact)
        }
        positionMs = clamped
        if exact {
            pendingSeekTargetMs = clamped
            pendingSeekExpiresAt = .now.addingTimeInterval(0.65)
        } else {
            pendingSeekTargetMs = -1
        }
    }

    public func seek(byMs deltaMs: Int64) {
        let base = (pendingSeekTargetMs >= 0 && Date.now < pendingSeekExpiresAt)
            ? pendingSeekTargetMs
            : positionMs
        seek(toMs: base + deltaMs, exact: true)
    }

    public func stepFrame(forward: Bool) {
        pause()
        let delta: Int64 = forward ? 33 : -33
        seek(toMs: positionMs + delta, exact: true)
    }

    public func setRate(_ rate: Double) {
        currentRate = min(max(rate, 0.25), 4.0)
        switch activeBackend {
        case .avFoundation: avBackend.setRate(currentRate)
        case .libmpv: mpvBackend.setRate(currentRate)
        }
    }

    public func setTemporarySpeedBoost(_ active: Bool) {
        if active && !isTempSpeedBoostActive {
            rateBeforeBoost = currentRate
            isTempSpeedBoostActive = true
            setRate(max(2.0, currentRate * 2.0))
        } else if !active && isTempSpeedBoostActive {
            isTempSpeedBoostActive = false
            setRate(rateBeforeBoost)
        }
    }

    public var isPiPSupported: Bool {
        activeBackend == .avFoundation && avBackend.isPiPSupported
    }

    public func toggleNativePiP() {
        if activeBackend == .avFoundation {
            avBackend.togglePiP()
        }
    }

    public func setAudioOutputDevice(uid: String?) {
        avBackend.setAudioOutputDevice(uid: uid)
        mpvBackend.setAudioOutputDevice(uid: uid)
    }

    public func ensureMpvBackendForFilterIfNeeded() {
        guard activeBackend != .libmpv, let url = currentVideoURL else { return }
        let resumeMs = positionMs
        let wasPlaying = isPlaying
        avBackend.stop()
        activeBackend = .libmpv
        mpvBackend.load(url: url, startMs: resumeMs, rate: currentRate, volume: effectiveVolume(), muted: currentMuted)
        if !wasPlaying {
            mpvBackend.pause()
        }
    }

    public func setGlslShader(preset: GlslShaderPreset, customURL: URL?) {
        if preset != .none { ensureMpvBackendForFilterIfNeeded() }
        if activeBackend == .libmpv {
            mpvBackend.applyGlslShader(preset: preset, customURL: customURL)
        }
    }

    public func setAspectCrop(_ mode: AspectCropMode) {
        if mode != .none { ensureMpvBackendForFilterIfNeeded() }
        if activeBackend == .libmpv {
            mpvBackend.setAspectCrop(mode)
        }
    }

    public func setDeinterlace(_ enabled: Bool) {
        if enabled { ensureMpvBackendForFilterIfNeeded() }
        if activeBackend == .libmpv {
            mpvBackend.setDeinterlace(enabled)
        }
    }

    public func inspectMediaStats() async -> MediaStatsSnapshot {
        switch activeBackend {
        case .avFoundation: await avBackend.inspectMediaStats()
        case .libmpv: mpvBackend.inspectMediaStats()
        }
    }

    public func setVolume(_ volume: Float, muted: Bool) {
        currentVolume = min(max(volume, 0), 1)
        currentMuted = muted
        applyEffectiveVolume()
    }

    public func setAudioDuckedForDub(_ ducked: Bool) {
        audioDuckedForDub = ducked
        applyEffectiveVolume()
    }

    public func setSubtitleDelayMs(_ delayMs: Int64) {
        subtitleDelayMs = delayMs
        if activeBackend == .libmpv {
            mpvBackend.setSubtitleDelayMs(delayMs)
        }
    }

    public func setAudioBoostPercent(_ percent: Int) {
        if activeBackend == .libmpv {
            mpvBackend.setAudioBoostPercent(percent)
        }
    }

    public func setEqualizerPreset(_ preset: EqualizerPreset) {
        if preset != .off { ensureMpvBackendForFilterIfNeeded() }
        if activeBackend == .libmpv {
            mpvBackend.setEqualizerPreset(preset)
        }
    }

    public func setAudioDelayMs(_ delayMs: Int64) {
        if activeBackend == .libmpv {
            mpvBackend.setAudioDelayMs(delayMs)
        }
    }

    public func refreshTracks() async {
        switch activeBackend {
        case .avFoundation:
            let res = await avBackend.fetchTracks()
            audioTracks = res.audio
            subtitleTracks = res.subtitles
            subtitlesDisabled = res.subtitlesDisabled
        case .libmpv:
            let res = mpvBackend.fetchTracks()
            audioTracks = res.audio
            subtitleTracks = res.subtitles
            subtitlesDisabled = res.subtitlesDisabled
        }
    }

    public func selectAudioTrack(_ option: AudioTrackOption) async {
        switch activeBackend {
        case .avFoundation: await avBackend.selectAudioTrack(index: option.trackNumber)
        case .libmpv: mpvBackend.selectAudioTrack(number: option.trackNumber)
        }
        await refreshTracks()
    }

    public func selectSubtitleTrack(_ option: SubtitleTrackOption?) async {
        switch activeBackend {
        case .avFoundation:
            await avBackend.selectSubtitleTrack(option)
            activeSubtitleCues = avBackend.activeExternalSubCues
        case .libmpv:
            mpvBackend.selectSubtitleTrack(option)
            if let ext = option?.externalURLString, let url = URL(string: ext), url.isFileURL {
                loadedExternalCues = SubtitleParser.parse(url: url)
                activeSubtitleCues = loadedExternalCues
            } else {
                activeSubtitleCues = []
            }
        }
        activeSubtitleText = nil
        await refreshTracks()
    }

    public func selectSecondarySubtitleTrack(_ option: SubtitleTrackOption?) {
        switch activeBackend {
        case .avFoundation: avBackend.selectSecondarySubtitleTrack(option)
        case .libmpv: mpvBackend.selectSecondarySubtitleTrack(option)
        }
        secondarySubtitleText = nil
    }

    public func addExternalSubtitle(url: URL) async {
        switch activeBackend {
        case .avFoundation:
            await avBackend.addExternalSubtitle(url: url)
            activeSubtitleCues = avBackend.activeExternalSubCues
        case .libmpv:
            mpvBackend.addExternalSubtitle(url: url)
            loadedExternalCues = SubtitleParser.parse(url: url)
            activeSubtitleCues = loadedExternalCues
        }
        await refreshTracks()
    }

    public func captureCurrentFrame() -> CGImage? {
        activeBackend == .avFoundation ? avBackend.captureCurrentFrame() : nil
    }

    public func shutdown() {
        tickerTask?.cancel()
        tickerTask = nil
        avBackend.stop()
        mpvBackend.shutdown()
    }

    private func applyRestoredTracks(_ sel: VideoTrackSelection) async {
        if sel.audioTrackId != nil || sel.audioLabel != nil || sel.audioLanguage != nil || sel.audioOrdinal != nil {
            let match = audioTracks.first { $0.id == sel.audioTrackId }
                ?? audioTracks.first { $0.label == sel.audioLabel && $0.language == sel.audioLanguage }
                ?? audioTracks.first { $0.label == sel.audioLabel }
                ?? sel.audioOrdinal.flatMap { audioTracks.indices.contains($0) ? audioTracks[$0] : nil }
            if let match {
                await selectAudioTrack(match)
            }
        }
        if sel.subtitleExplicit {
            if sel.subtitleDisabled {
                await selectSubtitleTrack(nil)
            } else {
                let match = subtitleTracks.first { $0.externalURLString != nil && $0.externalURLString == sel.externalSubtitleURLString }
                    ?? subtitleTracks.first { $0.id == sel.subtitleTrackId }
                    ?? subtitleTracks.first { $0.label == sel.subtitleLabel }
                    ?? sel.subtitleOrdinal.flatMap { subtitleTracks.indices.contains($0) ? subtitleTracks[$0] : nil }
                if let match {
                    await selectSubtitleTrack(match)
                }
            }
        }
    }

    private func effectiveVolume() -> Float {
        if currentMuted { return 0 }
        return audioDuckedForDub ? currentVolume * 0.22 : currentVolume
    }

    private func applyEffectiveVolume() {
        let v = effectiveVolume()
        avBackend.setVolume(v, muted: currentMuted)
        mpvBackend.setVolume(v, muted: currentMuted)
    }

    private func startTicker() {
        tickerTask?.cancel()
        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    switch self.activeBackend {
                    case .avFoundation:
                        self.isPlaying = self.avBackend.isPlaying
                        self.isBuffering = self.avBackend.isBuffering
                        self.positionMs = self.avBackend.positionMs
                        let dur = self.avBackend.durationMs
                        if dur > 0 { self.durationMs = dur }
                        self.activeSubtitleText = self.avBackend.currentSubtitleText(delayMs: self.subtitleDelayMs)
                        self.secondarySubtitleText = self.avBackend.currentSecondarySubtitleText(delayMs: self.subtitleDelayMs)
                        self.glowSampleTick += 1
                        if self.isPlaying && self.glowSampleTick % 4 == 0,
                           let sampled = self.avBackend.sampleAmbientGlow()
                        {
                            self.ambientGlow = sampled
                        }
                    case .libmpv:
                        self.isPlaying = self.mpvBackend.isPlaying
                        self.isBuffering = self.mpvBackend.isBuffering
                        self.positionMs = self.mpvBackend.positionMs
                        let dur = self.mpvBackend.durationMs
                        if dur > 0 { self.durationMs = dur }
                        self.activeSubtitleText = self.mpvBackend.currentSubtitleText
                        self.secondarySubtitleText = self.mpvBackend.currentSecondarySubtitleText
                    }
                    if let cue = self.activeSubtitleText, !cue.isEmpty, cue != self.lastSpokenCue {
                        self.lastSpokenCue = cue
                        self.onSubtitleCueChanged?(cue)
                    }
                }
                try? await Task.sleep(for: .milliseconds(160))
            }
        }
    }
}

public struct AdaptiveVideoSurface: View {
    public let controller: AdaptivePlaybackController
    public let resizeMode: ResizeMode

    public init(controller: AdaptivePlaybackController, resizeMode: ResizeMode) {
        self.controller = controller
        self.resizeMode = resizeMode
    }

    public var body: some View {
        switch controller.activeBackend {
        case .avFoundation:
            AVPlayerSurfaceView(
                player: controller.avBackend.player,
                resizeMode: resizeMode,
                onLayerReady: { layer in
                    controller.avBackend.attachPlayerLayer(layer)
                }
            )
        case .libmpv:
            MpvMetalSurfaceView(backend: controller.mpvBackend, resizeMode: resizeMode)
        }
    }
}
