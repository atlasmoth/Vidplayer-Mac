import CoreGraphics
import Foundation
import SwiftUI
import VidplayerData
import VidplayerIntelligence
import VidplayerModels
import VidplayerPlatform
import VidplayerPlayback

public enum PlayerPopoverKind: Equatable, Sendable {
    case none
    case tracks
    case tools
    case inVideoSearch
}

@MainActor
@Observable
public final class PlayerViewModel {
    public let controller: AdaptivePlaybackController
    private let repository: LibraryRepository
    private let preferences: PreferencesStore
    public let indexCoordinator: VisualIndexCoordinator
    public let speechService: OfflineSpeechService
    public let lanService: LanContinuityService
    public let linkClient: VidplayerLinkClient

    private let filmstripService = FilmstripService()
    private let sleepAssertion = DisplaySleepAssertion()
    private let nowPlaying = NowPlayingBridge()
    private let scrollMonitor = PlayerScrollMonitor()
    public let networkMedia: NetworkMediaService

    public private(set) var currentVideo: VideoItem?
    public private(set) var queue: [VideoItem] = []
    public private(set) var currentIndex: Int = 0
    public private(set) var lockedSourceIds: Set<String> = []
    public var isAlwaysOnTop: Bool = false

    // OSD feedback overlay
    public private(set) var osdText: String?
    public private(set) var osdIcon: String?
    private var osdTask: Task<Void, Never>?

    // Media Stats HUD (I)
    public var showMediaInfoHUD: Bool = false
    public private(set) var mediaStats = MediaStatsSnapshot()

    // Clickable Subtitle Transcript / CueJump Sidebar
    public var showTranscriptSidebar: Bool = false
    public var transcriptFilterText: String = ""

    // Dual Subtitles, Online Subs, Shaders, Crop, Deinterlace, Audio Devices, Zoom/Pan
    public var secondarySubtitleId: String?
    public var onlineSubQuery: String = ""
    public private(set) var onlineSubResults: [OnlineSubtitleResult] = []
    public private(set) var isSearchingOnlineSubs = false
    public var audioOutputDevices: [AudioOutputDevice] = []
    public var selectedAudioDeviceUID: String?
    public var shaderPreset: GlslShaderPreset = .none
    public var customShaderURL: URL?
    public var aspectCropMode: AspectCropMode = .none
    public var deinterlaceEnabled: Bool = false
    public var canvasZoom: CGFloat = 1.0
    public var canvasPan: CGSize = .zero

    public var inVideoSearchText: String = ""
    public private(set) var inVideoSearchHits: [VisualSearchHit] = []
    public private(set) var isSearchingInVideo: Bool = false
    private var inVideoSearchTask: Task<Void, Never>?
    private var horizontalScrollAccumulator: CGFloat = 0

    public var displayMode: PlayerDisplayMode = .theater
    public var resizeMode: ResizeMode = .fit
    public var playbackSpeed: Double = 1.0
    public var volume: Float = 1.0
    public var muted: Bool = false
    public var audioBoostPercent: Int = 100
    public var eqPreset: EqualizerPreset = .off
    public var seekStepSeconds: Int = 5
    public var autoPlayNext: Bool = true
    public var filmstripScrubEnabled: Bool = true
    public var pictureConfig = PictureFilterConfig()
    public var subtitleStyle = SubtitleStyleConfig()
    public var transform = VideoTransformState()
    public var abLoop = AbLoopState()
    public var aiDubEnabled: Bool = false
    public var aiDubVoiceIdentifier: String = ""

    public var sleepTimerMode: SleepTimerMode = .off
    public private(set) var sleepRemainingSeconds: Int?

    public private(set) var chapters: [ChapterMarker] = []
    public private(set) var bookmarks: [VideoBookmark] = []

    public var showQueueSidebar: Bool = false
    public var queueSearchText: String = ""
    public private(set) var queueVisualHits: [String: VisualSearchHit] = [:]
    public private(set) var isQueueSearching = false

    public private(set) var seekPreviewImage: CGImage?
    public private(set) var scrubPreviewFraction: Double = 0
    public var isHoveringScrubber: Bool = false
    public var scrubPreviewMs: Int64 = 0

    public var showControls: Bool = true
    public var activePopover: PlayerPopoverKind = .none
    public private(set) var isExportingClip: Bool = false

    public var onRequestClose: (() -> Void)?
    public var onRequestFindSimilar: ((VideoItem, CGImage?) -> Void)?
    public var onToast: ((String) -> Void)?

    private var monitorTask: Task<Void, Never>?
    private var queueSearchTask: Task<Void, Never>?
    private var filmstripTask: Task<Void, Never>?
    private var autoHideTask: Task<Void, Never>?
    private var sleepEndDate: Date?
    private var lastSavedProgressMs: Int64 = -1

    public init(
        controller: AdaptivePlaybackController,
        repository: LibraryRepository,
        preferences: PreferencesStore,
        indexCoordinator: VisualIndexCoordinator,
        speechService: OfflineSpeechService,
        lanService: LanContinuityService,
        networkMedia: NetworkMediaService,
        linkClient: VidplayerLinkClient = VidplayerLinkClient()
    ) {
        self.controller = controller
        self.repository = repository
        self.preferences = preferences
        self.indexCoordinator = indexCoordinator
        self.speechService = speechService
        self.lanService = lanService
        self.networkMedia = networkMedia
        self.linkClient = linkClient

        controller.onEnded = { [weak self] in
            self?.handlePlaybackEnded()
        }
        controller.onSubtitleCueChanged = { [weak self] cue in
            guard let self, self.aiDubEnabled else { return }
            self.speechService.speakSubtitle(
                cue,
                voiceIdentifier: self.aiDubVoiceIdentifier,
                rate: self.playbackSpeed
            )
        }
        speechService.onDubbingAudioDuckChanged = { [weak self] ducked in
            self?.controller.setAudioDuckedForDub(ducked)
        }
        nowPlaying.onPlay = { [weak self] in self?.controller.play() }
        nowPlaying.onPause = { [weak self] in self?.controller.pause() }
        nowPlaying.onTogglePlayPause = { [weak self] in self?.togglePlayPause() }
        nowPlaying.onNextTrack = { [weak self] in self?.playNext() }
        nowPlaying.onPreviousTrack = { [weak self] in self?.playPrevious() }
        nowPlaying.onSeekToMs = { [weak self] ms in self?.seekTo(ms, exact: true) }
        nowPlaying.onSkipByMs = { [weak self] delta in self?.controller.seek(byMs: delta) }
        nowPlaying.activate()
    }

    public func open(
        video: VideoItem,
        queue: [VideoItem],
        explicitStartMs: Int64?,
        lockedSourceIds: Set<String>
    ) async {
        self.lockedSourceIds = lockedSourceIds
        self.queue = queue
        self.currentIndex = queue.firstIndex(where: { $0.id == video.id }) ?? 0

        let prefs = await preferences.loadPreferences()
        displayMode = prefs.displayMode
        resizeMode = prefs.resizeMode
        playbackSpeed = prefs.playbackSpeed
        volume = prefs.volume
        muted = prefs.muted
        audioBoostPercent = prefs.audioBoostPercent
        eqPreset = prefs.eqPreset
        seekStepSeconds = prefs.seekStepSeconds
        autoPlayNext = prefs.autoPlayNext
        filmstripScrubEnabled = prefs.filmstripScrubEnabled
        pictureConfig = prefs.pictureConfig
        subtitleStyle = prefs.subtitleStyle
        aiDubEnabled = prefs.aiDubEnabled
        aiDubVoiceIdentifier = prefs.aiDubVoiceIdentifier

        await loadVideo(video, explicitStartMs: explicitStartMs)
        audioOutputDevices = AudioDeviceBridge.outputDevices()
        scrollMonitor.start(
            onHorizontalDelta: { [weak self] dx in
                self?.handleHorizontalTrackpadScroll(dx)
            },
            onVerticalDelta: { [weak self] dy in
                self?.handleVerticalVolumeScroll(dy)
            }
        )
        startMonitorLoop()
        revealControlsTemporarily()
    }

    public func switchToQueueItem(_ video: VideoItem, startMs: Int64? = nil) {
        if let idx = queue.firstIndex(where: { $0.id == video.id }) {
            currentIndex = idx
        }
        Task {
            await persistCurrentProgress()
            await loadVideo(video, explicitStartMs: startMs)
        }
    }

    public func playNext() {
        guard currentIndex + 1 < queue.count else { return }
        switchToQueueItem(queue[currentIndex + 1])
    }

    public func playPrevious() {
        if controller.positionMs > 4_000 {
            controller.seek(toMs: 0, exact: true)
            return
        }
        guard currentIndex > 0 else {
            controller.seek(toMs: 0, exact: true)
            return
        }
        switchToQueueItem(queue[currentIndex - 1])
    }

    public func close() {
        monitorTask?.cancel()
        monitorTask = nil
        autoHideTask?.cancel()
        queueSearchTask?.cancel()
        inVideoSearchTask?.cancel()
        filmstripTask?.cancel()
        seekPreviewImage = nil
        Task { await filmstripService.clear() }
        osdTask?.cancel()
        scrollMonitor.stop()
        sleepAssertion.setPreventSleep(false)
        WindowBridge.shared.setCursorHidden(false)
        if isAlwaysOnTop {
            isAlwaysOnTop = false
            WindowBridge.shared.setAlwaysOnTop(false)
        }
        nowPlaying.clear()
        speechService.stopDubbing()
        Task { await persistCurrentProgress() }
        controller.stop()
        currentVideo = nil
        inVideoSearchText = ""
        inVideoSearchHits = []
        showMediaInfoHUD = false
        showTranscriptSidebar = false
        canvasZoom = 1.0
        canvasPan = .zero
        activePopover = .none
    }

    private func loadVideo(_ video: VideoItem, explicitStartMs: Int64?) async {
        currentVideo = video
        onlineSubQuery = video.title
        onlineSubResults = []
        secondarySubtitleId = nil
        canvasZoom = 1.0
        canvasPan = .zero
        abLoop = AbLoopState()
        transform = VideoTransformState()
        chapters = []
        bookmarks = []
        seekPreviewImage = nil
        lastSavedProgressMs = -1
        speechService.stopDubbing()

        let startMs: Int64
        if let explicitStartMs {
            startMs = max(0, explicitStartMs)
        } else {
            let map = await repository.db.fetchProgressMap()
            if let saved = map[video.id], saved.shouldResume {
                startMs = saved.positionMs
            } else {
                startMs = 0
            }
        }

        let restoredTracks = await preferences.trackSelection(for: video.id)
        await controller.open(
            video: video,
            startMs: startMs,
            rate: playbackSpeed,
            volume: volume,
            muted: muted,
            restoredTrackSelection: restoredTracks
        )
        controller.setSubtitleDelayMs(subtitleStyle.delayMs)
        controller.setAudioBoostPercent(audioBoostPercent)
        controller.setEqualizerPreset(eqPreset)
        await repository.db.markVideoViewed(videoId: video.id)

        if let url = video.url {
            await filmstripService.bind(url: url)
            async let embedded = ChapterAndExportService.extractEmbeddedChapters(url: url)
            async let savedBookmarks = repository.db.fetchBookmarks(videoId: video.id)
            let embeddedList = await embedded
            bookmarks = await savedBookmarks
            if !embeddedList.isEmpty {
                chapters = embeddedList
            } else {
                let dur = max(video.durationMs, controller.durationMs)
                chapters = await indexCoordinator.extractSceneChapters(videoId: video.id, durationMs: dur)
            }
        }
    }

    // MARK: - Playback Controls

    public func togglePlayPause() {
        controller.togglePlayPause()
        if !controller.isPlaying {
            speechService.stopDubbing()
            Task { await persistCurrentProgress() }
        }
        revealControlsTemporarily()
    }

    public func seekBackward() {
        controller.seek(byMs: -Int64(seekStepSeconds) * 1_000)
        showOSD("-\(seekStepSeconds)s", icon: "gobackward.5")
        revealControlsTemporarily()
    }

    public func seekForward() {
        controller.seek(byMs: Int64(seekStepSeconds) * 1_000)
        showOSD("+\(seekStepSeconds)s", icon: "goforward.5")
        revealControlsTemporarily()
    }

    public func seekTo(_ ms: Int64, exact: Bool = true) {
        controller.seek(toMs: ms, exact: exact)
    }

    public func setVolume(_ value: Float) {
        let clamped = min(max(value, 0), 1)
        volume = clamped
        if clamped > 0 && muted { muted = false }
        controller.setVolume(volume, muted: muted)
        showOSD("\(Int((volume * 100).rounded()))%", icon: muted || volume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
        let v = volume
        let m = muted
        Task {
            _ = await preferences.updatePreferences {
                $0.volume = v
                $0.muted = m
            }
        }
    }

    public func toggleMute() {
        muted.toggle()
        controller.setVolume(volume, muted: muted)
        showOSD(muted ? "Muted" : "\(Int((volume * 100).rounded()))%", icon: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        let m = muted
        Task {
            _ = await preferences.updatePreferences { $0.muted = m }
        }
    }

    public func adjustVolume(by delta: Float) {
        setVolume(volume + delta)
    }

    public func setPlaybackSpeed(_ rate: Double) {
        playbackSpeed = rate
        controller.setRate(rate)
        showOSD(String(format: "%.2gx", rate), icon: "speedometer")
        Task {
            _ = await preferences.updatePreferences { $0.playbackSpeed = rate }
        }
    }

    public func cyclePlaybackSpeed() {
        let steps: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
        if let idx = steps.firstIndex(where: { abs($0 - playbackSpeed) < 0.05 }) {
            setPlaybackSpeed(steps[(idx + 1) % steps.count])
        } else {
            setPlaybackSpeed(1.0)
        }
    }

    public func toggleDisplayMode() {
        displayMode = displayMode.toggled
        let mode = displayMode
        Task {
            _ = await preferences.updatePreferences { $0.displayMode = mode }
        }
    }

    public func toggleNativeFullScreen() {
        WindowBridge.shared.toggleNativeFullScreen()
    }

    public func toggleAlwaysOnTop() {
        isAlwaysOnTop.toggle()
        WindowBridge.shared.setAlwaysOnTop(isAlwaysOnTop)
        showOSD(isAlwaysOnTop ? "Float on Top" : "Normal Window", icon: "pip.enter")
    }

    public func toggleNativePiP() {
        if controller.isPiPSupported {
            controller.toggleNativePiP()
            showOSD("Picture in Picture", icon: "pip")
        } else {
            toggleAlwaysOnTop()
        }
    }

    public func toggleMediaInfoHUD() {
        showMediaInfoHUD.toggle()
        if showMediaInfoHUD {
            Task { mediaStats = await controller.inspectMediaStats() }
        }
    }

    public func toggleTranscriptSidebar() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            showTranscriptSidebar.toggle()
            if showTranscriptSidebar { showQueueSidebar = false }
        }
    }

    public func selectSecondarySubtitle(_ option: SubtitleTrackOption?) {
        secondarySubtitleId = option?.id
        controller.selectSecondarySubtitleTrack(option)
        showOSD(option == nil ? "Secondary Sub Off" : "Dual Sub: \(option!.label)", icon: "captions.bubble")
    }

    public func handleDroppedSubtitleURL(_ url: URL) {
        guard let video = currentVideo else { return }
        Task {
            await controller.addExternalSubtitle(url: url)
            await preferences.saveTrackSelection(for: video.id) { sel in
                sel.subtitleExplicit = true
                sel.subtitleDisabled = false
                sel.externalSubtitleURLString = url.absoluteString
                sel.subtitleLabel = url.lastPathComponent
            }
            showOSD("Loaded \(url.lastPathComponent)", icon: "captions.bubble.fill")
        }
    }

    public func searchOnlineSubtitles() {
        let q = onlineSubQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isSearchingOnlineSubs = true
        Task {
            onlineSubResults = await networkMedia.searchOnlineSubtitles(query: q)
            isSearchingOnlineSubs = false
        }
    }

    public func downloadAndAttachOnlineSubtitle(_ result: OnlineSubtitleResult) {
        Task {
            if let localURL = await networkMedia.downloadOnlineSubtitle(result) {
                handleDroppedSubtitleURL(localURL)
            } else {
                onToast?("Could not download subtitle from OpenSubtitles")
            }
        }
    }

    public func refreshAudioOutputDevices() {
        audioOutputDevices = AudioDeviceBridge.outputDevices()
    }

    public func selectAudioOutputDevice(uid: String?) {
        selectedAudioDeviceUID = uid
        controller.setAudioOutputDevice(uid: uid)
        let label = audioOutputDevices.first(where: { $0.uid == uid })?.name ?? "System Default"
        showOSD(label, icon: "hifispeaker.fill")
    }

    public func selectGlslShader(_ preset: GlslShaderPreset) {
        shaderPreset = preset
        if preset == .custom {
            customShaderURL = FolderPickerBridge.pickShaderURL()
            if customShaderURL == nil {
                shaderPreset = .none
                return
            }
        }
        controller.setGlslShader(preset: shaderPreset, customURL: customShaderURL)
        showOSD("Shader: \(shaderPreset.rawValue)", icon: "wand.and.stars")
    }

    public func setAspectCrop(_ mode: AspectCropMode) {
        aspectCropMode = mode
        controller.setAspectCrop(mode)
        showOSD("Crop: \(mode.rawValue)", icon: "crop")
    }

    public func setDeinterlace(_ enabled: Bool) {
        deinterlaceEnabled = enabled
        controller.setDeinterlace(enabled)
        showOSD(enabled ? "Deinterlace On" : "Deinterlace Off", icon: "line.3.horizontal")
    }

    public func setTempSpeedBoost(_ active: Bool) {
        controller.setTemporarySpeedBoost(active)
        if active {
            showOSD("2× Hold", icon: "forward.fill")
        }
    }

    public func resetZoomPan() {
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            canvasZoom = 1.0
            canvasPan = .zero
        }
        showOSD("100% Zoom", icon: "viewfinder")
    }

    public var filteredTranscriptCues: [SubtitleCue] {
        let q = transcriptFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return controller.activeSubtitleCues }
        return controller.activeSubtitleCues.filter { $0.text.lowercased().contains(q) }
    }

    public func showOSD(_ text: String, icon: String) {
        osdText = text
        osdIcon = icon
        osdTask?.cancel()
        osdTask = Task {
            try? await Task.sleep(for: .milliseconds(1_150))
            if !Task.isCancelled {
                osdText = nil
                osdIcon = nil
            }
        }
    }

    private func handleHorizontalTrackpadScroll(_ dx: CGFloat) {
        guard !showQueueSidebar && !showTranscriptSidebar && activePopover == .none else { return }
        horizontalScrollAccumulator += dx
        if abs(horizontalScrollAccumulator) >= 18 {
            let stepMs: Int64 = horizontalScrollAccumulator > 0 ? -2_000 : 2_000
            horizontalScrollAccumulator = 0
            controller.seek(byMs: stepMs)
            showOSD(VideoFormatting.duration(controller.positionMs), icon: stepMs > 0 ? "goforward" : "gobackward")
        }
    }

    private func handleVerticalVolumeScroll(_ dy: CGFloat) {
        guard activePopover == .none else { return }
        let delta = Float(dy) * 0.008
        if abs(delta) > 0.005 {
            setVolume(volume + delta)
        }
    }

    public func cycleResizeMode() {
        resizeMode = resizeMode.next
        let mode = resizeMode
        Task {
            _ = await preferences.updatePreferences { $0.resizeMode = mode }
        }
        onToast?("Aspect: \(resizeMode.label)")
    }

    public func toggleQueueSidebar() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
            showQueueSidebar.toggle()
        }
    }

    // MARK: - Tracks, Subtitles & Speech

    public func selectAudioTrack(_ option: AudioTrackOption) {
        guard let video = currentVideo else { return }
        let ordinal = controller.audioTracks.firstIndex(where: { $0.id == option.id })
        Task {
            await controller.selectAudioTrack(option)
            await preferences.saveTrackSelection(for: video.id) { sel in
                sel.audioTrackId = option.id
                sel.audioLanguage = option.language
                sel.audioLabel = option.label
                sel.audioOrdinal = ordinal
            }
        }
    }

    public func selectSubtitleTrack(_ option: SubtitleTrackOption?) {
        guard let video = currentVideo else { return }
        let ordinal = option.flatMap { opt in controller.subtitleTracks.firstIndex(where: { $0.id == opt.id }) }
        Task {
            await controller.selectSubtitleTrack(option)
            await preferences.saveTrackSelection(for: video.id) { sel in
                sel.subtitleExplicit = true
                sel.subtitleDisabled = (option == nil)
                sel.subtitleTrackId = option?.id
                sel.subtitleLanguage = option?.language
                sel.subtitleLabel = option?.label
                sel.subtitleOrdinal = ordinal
                if let ext = option?.externalURLString {
                    sel.externalSubtitleURLString = ext
                }
            }
        }
    }

    public func pickExternalSubtitle() {
        guard let url = FolderPickerBridge.pickSubtitleURL(), let video = currentVideo else { return }
        Task {
            await controller.addExternalSubtitle(url: url)
            await preferences.saveTrackSelection(for: video.id) { sel in
                sel.subtitleExplicit = true
                sel.subtitleDisabled = false
                sel.externalSubtitleURLString = url.absoluteString
                sel.subtitleLabel = url.lastPathComponent
            }
            onToast?("Loaded \(url.lastPathComponent)")
        }
    }

    public func generateOfflineSubtitles() {
        guard let video = currentVideo else { return }
        Task {
            if let srtURL = await speechService.generateOfflineSubtitles(for: video) {
                await controller.addExternalSubtitle(url: srtURL)
                await preferences.saveTrackSelection(for: video.id) { sel in
                    sel.subtitleExplicit = true
                    sel.subtitleDisabled = false
                    sel.externalSubtitleURLString = srtURL.absoluteString
                    sel.subtitleLabel = srtURL.lastPathComponent
                }
                onToast?("Offline subtitles attached & indexed for quote search")
            }
        }
    }

    public func setAIDubEnabled(_ enabled: Bool) {
        aiDubEnabled = enabled
        if !enabled { speechService.stopDubbing() }
        Task {
            _ = await preferences.updatePreferences { $0.aiDubEnabled = enabled }
        }
    }

    public func setAIDubVoice(_ identifier: String) {
        aiDubVoiceIdentifier = identifier
        Task {
            _ = await preferences.updatePreferences { $0.aiDubVoiceIdentifier = identifier }
        }
    }

    public func updateSubtitleStyle(_ mutate: (inout SubtitleStyleConfig) -> Void) {
        mutate(&subtitleStyle)
        controller.setSubtitleDelayMs(subtitleStyle.delayMs)
        let style = subtitleStyle
        Task {
            _ = await preferences.updatePreferences { $0.subtitleStyle = style }
        }
    }

    // MARK: - Pro Tools (A-B Loop, Export, Frame Capture, Bookmarks, Picture, Sleep Timer, LAN)

    public func setAbStart() {
        abLoop.startMs = controller.positionMs
        if let end = abLoop.endMs, end <= controller.positionMs {
            abLoop.endMs = nil
        }
        onToast?("Loop A set at \(VideoFormatting.duration(controller.positionMs))")
    }

    public func setAbEnd() {
        guard let start = abLoop.startMs, controller.positionMs > start else {
            onToast?("Set Loop A before Loop B")
            return
        }
        abLoop.endMs = controller.positionMs
        onToast?("A-B Loop active")
    }

    public func clearAbLoop() {
        abLoop = AbLoopState()
    }

    public func exportAbClip() {
        guard let video = currentVideo, let sourceURL = video.url else { return }
        let start = abLoop.startMs ?? max(0, controller.positionMs - 5_000)
        let end = abLoop.endMs ?? min(controller.durationMs, controller.positionMs + 10_000)
        guard end > start + 300 else {
            onToast?("Select a valid A-B range to export")
            return
        }
        let suggested = "\(video.title)_clip_\(start / 1000)s-\(end / 1000)s.mp4"
        guard let dest = FolderPickerBridge.pickVideoExportDestination(suggestedName: suggested) else { return }
        isExportingClip = true
        Task {
            do {
                try await ChapterAndExportService.exportClip(
                    sourceURL: sourceURL,
                    startMs: start,
                    endMs: end,
                    destinationURL: dest
                )
                isExportingClip = false
                onToast?("Exported clip to \(dest.lastPathComponent)")
            } catch {
                isExportingClip = false
                onToast?("Export failed: \(error.localizedDescription)")
            }
        }
    }

    public func captureFramePNG() {
        guard let video = currentVideo, let cg = controller.captureCurrentFrame() else {
            onToast?("Frame capture is available on AVFoundation playback")
            return
        }
        if let url = ChapterAndExportService.saveFramePNG(cg, videoTitle: video.title, positionMs: controller.positionMs) {
            onToast?("Saved frame to Pictures/Vidplayer Captures/\(url.lastPathComponent)")
        }
    }

    public func findSimilarToCurrentScene() {
        guard let video = currentVideo else { return }
        let frame = controller.captureCurrentFrame()
        onRequestFindSimilar?(video, frame)
    }

    public func addBookmark(label: String = "") {
        guard let video = currentVideo else { return }
        let pos = controller.positionMs
        let finalLabel = label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Moment at \(VideoFormatting.duration(pos))"
            : label
        let bm = VideoBookmark(videoId: video.id, positionMs: pos, label: finalLabel)
        Task {
            await repository.db.addBookmark(bm)
            bookmarks = await repository.db.fetchBookmarks(videoId: video.id)
            onToast?("Bookmarked \(VideoFormatting.duration(pos))")
        }
    }

    public func deleteBookmark(_ bookmark: VideoBookmark) {
        guard let video = currentVideo else { return }
        Task {
            await repository.db.deleteBookmark(id: bookmark.id)
            bookmarks = await repository.db.fetchBookmarks(videoId: video.id)
        }
    }

    public func updatePictureConfig(_ mutate: (inout PictureFilterConfig) -> Void) {
        mutate(&pictureConfig)
        let cfg = pictureConfig
        Task {
            _ = await preferences.updatePreferences { $0.pictureConfig = cfg }
        }
    }

    public func setAudioBoost(_ percent: Int) {
        audioBoostPercent = percent
        controller.setAudioBoostPercent(percent)
        Task {
            _ = await preferences.updatePreferences { $0.audioBoostPercent = percent }
        }
    }

    public func setEqPreset(_ preset: EqualizerPreset) {
        eqPreset = preset
        controller.setEqualizerPreset(preset)
        Task {
            _ = await preferences.updatePreferences { $0.eqPreset = preset }
        }
    }

    public func updateInVideoSearch(_ value: String) {
        inVideoSearchText = value
        inVideoSearchTask?.cancel()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, let video = currentVideo else {
            inVideoSearchHits = []
            isSearchingInVideo = false
            return
        }
        let remotePeer = linkClient.peer(forSourceId: video.sourceId)
        guard remotePeer != nil || indexCoordinator.modelState.status == .ready else { return }
        isSearchingInVideo = true
        inVideoSearchTask = Task {
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            let hits: [VisualSearchHit]
            if let remotePeer {
                hits = await linkClient.searchInVideo(peer: remotePeer, localVideoId: video.id, query: trimmed)
            } else {
                hits = await indexCoordinator.searchWithinVideo(videoId: video.id, query: trimmed)
            }
            guard !Task.isCancelled else { return }
            inVideoSearchHits = hits
            isSearchingInVideo = false
        }
    }

    public func setSleepTimer(_ mode: SleepTimerMode) {
        sleepTimerMode = mode
        if let secs = mode.durationSeconds {
            sleepEndDate = .now.addingTimeInterval(secs)
            sleepRemainingSeconds = Int(secs)
        } else {
            sleepEndDate = nil
            sleepRemainingSeconds = nil
        }
    }

    public func handoffToPeer(_ peer: DiscoveredLanPeer) {
        guard let video = currentVideo else { return }
        let pos = controller.positionMs
        Task {
            let ok = await lanService.handoff(videoTitle: video.title, positionMs: pos, to: peer)
            if ok {
                controller.pause()
                onToast?("Handed off to \(peer.name)")
            } else {
                onToast?(lanService.lastStatusMessage ?? "Could not reach \(peer.name)")
            }
        }
    }

    public func handoffToLinkPeer(_ peer: VidplayerLinkPeer, linkHost: VidplayerLinkHostServer) {
        guard let video = currentVideo else { return }
        let pos = controller.positionMs
        Task {
            let isPeerNative = video.sourceId == peer.id
            let targetVideoId: String? = isPeerNative
                ? linkClient.remoteVideoId(fromLocalId: video.id, sourceId: peer.id)
                : nil
            var streamUrl: String? = nil
            if !isPeerNative {
                if !linkHost.state.isRunning {
                    linkHost.start()
                    try? await Task.sleep(for: .milliseconds(250))
                }
                streamUrl = linkHost.streamURLForLocalVideo(video.id) ?? (video.urlString.hasPrefix("http") ? video.urlString : nil)
            }
            let req = LinkHandoffRequestDTO(
                videoId: targetVideoId,
                title: video.title,
                positionMs: pos,
                streamUrl: streamUrl
            )
            let ok = await linkClient.sendHandoff(peer: peer, request: req)
            if ok {
                controller.pause()
                onToast?("Sent “\(video.title)” to \(peer.name)")
            } else {
                onToast?("Could not reach \(peer.name)")
            }
        }
    }

    // MARK: - Queue Semantic Search & Filmstrip

    public var filteredQueue: [VideoItem] {
        let trimmed = queueSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return queue }
        let q = trimmed.lowercased()
        let hits = queueVisualHits
        let matched = queue.filter { v in
            v.title.lowercased().contains(q)
                || v.fileName.lowercased().contains(q)
                || hits[v.id] != nil
        }
        guard !hits.isEmpty else { return matched }
        return matched.sorted { a, b in
            let aScore = (hits[a.id]?.score ?? 0) + (a.title.lowercased().contains(q) ? 0.2 : 0)
            let bScore = (hits[b.id]?.score ?? 0) + (b.title.lowercased().contains(q) ? 0.2 : 0)
            return aScore > bScore
        }
    }

    public func updateQueueSearchText(_ value: String) {
        queueSearchText = value
        queueSearchTask?.cancel()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            queueVisualHits = [:]
            isQueueSearching = false
            return
        }
        guard indexCoordinator.modelState.status == .ready else { return }
        isQueueSearching = true
        let queueIds = Set(queue.map(\.id))
        let locked = lockedSourceIds
        queueSearchTask = Task {
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            let hits = await indexCoordinator.searchByText(
                query: trimmed,
                activeSourceId: nil,
                lockedSourceIds: locked
            )
            guard !Task.isCancelled else { return }
            let scoped = hits.filter { queueIds.contains($0.videoId) }
            queueVisualHits = Dictionary(uniqueKeysWithValues: scoped.map { ($0.videoId, $0) })
            isQueueSearching = false
        }
    }

    public func updateScrubPreview(fraction: Double) {
        let dur = max(controller.durationMs, currentVideo?.durationMs ?? 0)
        guard dur > 0 else { return }
        let clamped = min(max(fraction, 0), 1)
        let targetMs = Int64(Double(dur) * clamped)
        scrubPreviewFraction = clamped
        scrubPreviewMs = targetMs
        guard filmstripScrubEnabled else { return }
        filmstripTask?.cancel()
        filmstripTask = Task {
            try? await Task.sleep(for: .milliseconds(25))
            guard !Task.isCancelled else { return }
            let img = await filmstripService.previewFrame(atMs: targetMs)
            if !Task.isCancelled, let img {
                seekPreviewImage = img
            }
        }
    }

    public func revealControlsTemporarily() {
        showControls = true
        WindowBridge.shared.setCursorHidden(false)
        autoHideTask?.cancel()
        autoHideTask = Task {
            try? await Task.sleep(for: .seconds(3.4))
            if !Task.isCancelled && controller.isPlaying && activePopover == .none && !isHoveringScrubber {
                withAnimation(.easeOut(duration: 0.25)) {
                    showControls = false
                }
                if WindowBridge.shared.isNativeFullScreen {
                    WindowBridge.shared.setCursorHidden(true)
                }
            }
        }
    }

    // MARK: - Background Loop & Completion

    private func handlePlaybackEnded() {
        if let video = currentVideo {
            Task { await repository.db.clearProgress(videoId: video.id) }
        }
        if sleepTimerMode == .endOfVideo {
            sleepTimerMode = .off
            controller.pause()
            onToast?("Sleep timer paused playback")
            return
        }
        if autoPlayNext && currentIndex + 1 < queue.count {
            playNext()
        }
    }

    private func startMonitorLoop() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                if let self {
                    self.sleepAssertion.setPreventSleep(self.controller.isPlaying)
                    if let video = self.currentVideo {
                        self.nowPlaying.update(
                            video: video,
                            positionMs: self.controller.positionMs,
                            durationMs: self.controller.durationMs,
                            isPlaying: self.controller.isPlaying,
                            rate: self.playbackSpeed
                        )
                    }

                    // A-B Loop enforcement
                    if self.abLoop.isActive,
                       let a = self.abLoop.startMs,
                       let b = self.abLoop.endMs,
                       self.controller.positionMs >= b
                    {
                        self.controller.seek(toMs: a, exact: true)
                    }

                    // Sleep Timer countdown
                    if let endDate = self.sleepEndDate {
                        let remaining = Int(ceil(endDate.timeIntervalSinceNow))
                        if remaining <= 0 {
                            self.sleepEndDate = nil
                            self.sleepRemainingSeconds = nil
                            self.sleepTimerMode = .off
                            self.controller.pause()
                            self.onToast?("Sleep timer paused playback")
                        } else {
                            self.sleepRemainingSeconds = remaining
                        }
                    }

                    if self.showMediaInfoHUD && tick % 2 == 0 {
                        self.mediaStats = await self.controller.inspectMediaStats()
                    }
                    // Save playback progress every ~3 seconds
                    tick += 1
                    if tick % 6 == 0 {
                        await self.persistCurrentProgress()
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func persistCurrentProgress() async {
        guard let video = currentVideo, video.sourceId != "external" else { return }
        let pos = controller.positionMs
        let dur = max(controller.durationMs, video.durationMs)
        guard abs(pos - lastSavedProgressMs) >= 1_500 else { return }
        lastSavedProgressMs = pos
        if dur > 0 && pos >= dur - 6_000 {
            await repository.db.clearProgress(videoId: video.id)
        } else if pos >= 2_500 {
            await repository.db.saveProgress(videoId: video.id, positionMs: pos, durationMs: dur)
        }
    }
}
