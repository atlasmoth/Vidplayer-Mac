import AppKit
import SwiftUI
import VidplayerDesignSystem
import VidplayerIntelligence
import VidplayerModels
import VidplayerPlayback

public struct CinemaPlayerView: View {
    public let container: AppContainer
    @State private var isDraggingScrubber = false
    @State private var dragScrubMs: Int64 = 0
    @State private var newBookmarkLabel = ""

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        let vm = container.playerVM
        let ctrl = vm.controller

        HStack(spacing: 0) {
            ZStack {
                // Background: Ambient Cinema Glow or Pure Obsidian Black
                if vm.pictureConfig.ambientGlowEnabled && vm.displayMode == .theater {
                    AmbientCinemaGlowView(palette: ctrl.ambientGlow)
                } else {
                    Color.black.ignoresSafeArea()
                }

                // Video Surface with Picture Filters & Transform
                AdaptiveVideoSurface(controller: ctrl, resizeMode: vm.resizeMode)
                    .rotationEffect(.degrees(Double(vm.transform.rotationDegrees)))
                    .scaleEffect(
                        x: vm.transform.flipHorizontal ? -1 : 1,
                        y: vm.transform.flipVertical ? -1 : 1
                    )
                    .brightness(vm.pictureConfig.brightness)
                    .contrast(vm.pictureConfig.contrast)
                    .saturation(vm.pictureConfig.saturation)
                    .padding(vm.displayMode == .theater ? 22 : 0)
                    .clipShape(RoundedRectangle(cornerRadius: vm.displayMode == .theater ? 16 : 0, style: .continuous))
                    .shadow(color: .black.opacity(0.6), radius: vm.displayMode == .theater ? 32 : 0)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        vm.toggleDisplayMode()
                    }
                    .onTapGesture(count: 1) {
                        vm.togglePlayPause()
                    }

                // Subtitle Overlay
                if let text = ctrl.activeSubtitleText, !text.isEmpty {
                    VStack {
                        Spacer()
                        Text(text)
                            .font(.system(size: 19 * vm.subtitleStyle.fontScale, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.black.opacity(vm.subtitleStyle.backgroundOpacity))
                            )
                            .padding(.horizontal, 48)
                            .padding(.bottom, vm.showControls ? 128 : vm.subtitleStyle.bottomMarginPt)
                    }
                    .allowsHitTesting(false)
                }

                if ctrl.isBuffering {
                    ProgressView()
                        .controlSize(.large)
                        .tint(VidplayerTheme.accentPeach)
                }

                // Top & Bottom Cinema Chrome
                VStack(spacing: 0) {
                    if vm.showControls || vm.activePopover != .none {
                        topOverlay(vm: vm, ctrl: ctrl)
                            .transition(.opacity)
                    }
                    Spacer()
                    if vm.showControls || vm.activePopover != .none {
                        bottomControlDock(vm: vm, ctrl: ctrl)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: vm.showControls)
            }
            .onContinuousHover { phase in
                if case .active = phase {
                    vm.revealControlsTemporarily()
                }
            }

            if vm.showQueueSidebar {
                Divider().overlay(VidplayerTheme.hairline)
                queueSidebar(vm: vm)
                    .frame(width: 330)
                    .transition(.move(edge: .trailing))
            }
        }
        .background(Color.black)
        .focusable()
        .onKeyPress(.space) { vm.togglePlayPause(); return .handled }
        .onKeyPress(.leftArrow) { vm.seekBackward(); return .handled }
        .onKeyPress(.rightArrow) { vm.seekForward(); return .handled }
        .onKeyPress(.upArrow) { vm.adjustVolume(by: 0.08); return .handled }
        .onKeyPress(.downArrow) { vm.adjustVolume(by: -0.08); return .handled }
        .onKeyPress(.escape) {
            if vm.activePopover != .none {
                vm.activePopover = .none
            } else {
                container.closePlayer()
            }
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "qQfFtTmMpP,.")) { press in
            switch press.characters.lowercased() {
            case "q": vm.toggleQueueSidebar()
            case "f": vm.toggleNativeFullScreen()
            case "t": vm.toggleDisplayMode()
            case "p": vm.toggleAlwaysOnTop()
            case "m": vm.toggleMute()
            case ",": vm.controller.stepFrame(forward: false)
            case ".": vm.controller.stepFrame(forward: true)
            default: return .ignored
            }
            return .handled
        }
    }

    // MARK: - Top Overlay

    private func topOverlay(vm: PlayerViewModel, ctrl: AdaptivePlaybackController) -> some View {
        HStack(spacing: 12) {
            Button {
                container.closePlayer()
            } label: {
                Label("Library", systemImage: "chevron.left")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(VidplayerTheme.onSurface)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.black.opacity(0.62)))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                Text(vm.currentVideo?.title ?? "Playing")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(ctrl.activeBackend.rawValue)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.accentPeach)
                    if let remaining = vm.sleepRemainingSeconds {
                        Text("· Sleep \(remaining / 60)m \(remaining % 60)s")
                            .font(.caption2)
                            .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    }
                    if vm.abLoop.isActive {
                        Text("· A-B Loop")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    }
                }
            }

            Spacer()

            HStack(spacing: 8) {
                topPillButton(icon: "sparkle.magnifyingglass", label: "Scenes", highlighted: vm.activePopover == .inVideoSearch) {
                    vm.activePopover = vm.activePopover == .inVideoSearch ? .none : .inVideoSearch
                }
                .popover(isPresented: Binding(
                    get: { vm.activePopover == .inVideoSearch },
                    set: { if !$0 { vm.activePopover = .none } }
                )) {
                    inVideoSearchPopover(vm: vm)
                }

                topPillButton(
                    icon: vm.isAlwaysOnTop ? "pip.exit" : "pip.enter",
                    label: "Float",
                    highlighted: vm.isAlwaysOnTop
                ) {
                    vm.toggleAlwaysOnTop()
                }

                topPillButton(
                    icon: vm.displayMode == .theater ? "rectangle.expand.vertical" : "rectangle.inset.filled",
                    label: vm.displayMode.label
                ) {
                    vm.toggleDisplayMode()
                }

                topPillButton(icon: "arrow.up.left.and.arrow.down.right", label: "Full") {
                    vm.toggleNativeFullScreen()
                }

                topPillButton(icon: "captions.bubble", label: "Tracks & AI") {
                    vm.activePopover = vm.activePopover == .tracks ? .none : .tracks
                }
                .popover(isPresented: Binding(
                    get: { vm.activePopover == .tracks },
                    set: { if !$0 { vm.activePopover = .none } }
                )) {
                    tracksAndSpeechPopover(vm: vm, ctrl: ctrl)
                }

                topPillButton(icon: "slider.horizontal.3", label: "Tools") {
                    vm.activePopover = vm.activePopover == .tools ? .none : .tools
                }
                .popover(isPresented: Binding(
                    get: { vm.activePopover == .tools },
                    set: { if !$0 { vm.activePopover = .none } }
                )) {
                    proToolsPopover(vm: vm)
                }

                topPillButton(icon: "list.bullet.rectangle", label: "Queue", highlighted: vm.showQueueSidebar) {
                    vm.toggleQueueSidebar()
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 30)
        .padding(.bottom, 14)
        .background(
            LinearGradient(colors: [Color.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom)
        )
    }

    private func topPillButton(icon: String, label: String, highlighted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(highlighted ? .black : VidplayerTheme.onSurface)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(
                    Capsule().fill(highlighted ? VidplayerTheme.accentPeach : Color.black.opacity(0.62))
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Control Dock (Centered Play/Pause Bar + 5-Frame Filmstrip Scrubber)

    private func bottomControlDock(vm: PlayerViewModel, ctrl: AdaptivePlaybackController) -> some View {
        let duration = max(ctrl.durationMs, vm.currentVideo?.durationMs ?? 1)
        let activePos = isDraggingScrubber ? dragScrubMs : ctrl.positionMs

        return VStack(spacing: 10) {
            // 5-frame Hover Filmstrip Preview
            if (vm.isHoveringScrubber || isDraggingScrubber) && vm.filmstripScrubEnabled && !vm.filmstripFrames.isEmpty {
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        ForEach(vm.filmstripFrames) { frame in
                            Group {
                                if let cg = frame.image {
                                    Image(decorative: cg, scale: 1.0)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    Color.black.opacity(0.5)
                                }
                            }
                            .frame(width: frame.isCenter ? 128 : 88, height: frame.isCenter ? 72 : 50)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(frame.isCenter ? VidplayerTheme.accentPeach : Color.white.opacity(0.18), lineWidth: frame.isCenter ? 2 : 0.8)
                            )
                        }
                    }
                    Text(VideoFormatting.duration(vm.scrubPreviewMs))
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(VidplayerTheme.accentPeach)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.84)))
                .transition(.opacity)
            }

            // Scrubber Bar with Chapter Ticks, Bookmarks & A-B Loop Range
            VStack(spacing: 4) {
                GeometryReader { geo in
                    let width = max(geo.size.width, 1)
                    let progress = duration > 0 ? min(max(Double(activePos) / Double(duration), 0), 1) : 0

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.2))
                            .frame(height: 6)

                        if let a = vm.abLoop.startMs, duration > 0 {
                            let b = vm.abLoop.endMs ?? duration
                            let startX = width * Double(a) / Double(duration)
                            let spanW = max(4, width * Double(max(0, b - a)) / Double(duration))
                            Capsule()
                                .fill(VidplayerTheme.aiPeriwinkle.opacity(0.75))
                                .frame(width: spanW, height: 6)
                                .offset(x: startX)
                        }

                        Capsule()
                            .fill(VidplayerTheme.accentPeach)
                            .frame(width: width * progress, height: 6)

                        // Chapter markers
                        ForEach(vm.chapters) { ch in
                            if duration > 0 {
                                Rectangle()
                                    .fill(ch.isAIGenerated ? VidplayerTheme.aiPeriwinkle : Color.white.opacity(0.85))
                                    .frame(width: 2, height: 10)
                                    .offset(x: width * Double(ch.startMs) / Double(duration))
                            }
                        }

                        // Bookmark diamonds
                        ForEach(vm.bookmarks) { bm in
                            if duration > 0 {
                                Circle()
                                    .fill(Color.yellow)
                                    .frame(width: 6, height: 6)
                                    .offset(x: width * Double(bm.positionMs) / Double(duration) - 3)
                            }
                        }

                        Circle()
                            .fill(VidplayerTheme.accentPeach)
                            .frame(width: 14, height: 14)
                            .shadow(color: .black.opacity(0.5), radius: 3)
                            .offset(x: max(0, min(width - 14, width * progress - 7)))
                    }
                    .frame(height: 20)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case let .active(loc):
                            vm.isHoveringScrubber = true
                            vm.updateScrubPreview(fraction: Double(loc.x / width))
                        case .ended:
                            vm.isHoveringScrubber = false
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                isDraggingScrubber = true
                                let frac = min(max(Double(val.location.x / width), 0), 1)
                                dragScrubMs = Int64(Double(duration) * frac)
                                vm.updateScrubPreview(fraction: frac)
                            }
                            .onEnded { val in
                                let frac = min(max(Double(val.location.x / width), 0), 1)
                                let finalMs = Int64(Double(duration) * frac)
                                isDraggingScrubber = false
                                vm.seekTo(finalMs, exact: true)
                            }
                    )
                }
                .frame(height: 20)

                HStack {
                    Text(VideoFormatting.duration(activePos))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(VidplayerTheme.onSurface)
                    Spacer()
                    Text(VideoFormatting.duration(duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
            }

            // 3-Column Control Row: Play/Pause Strictly Centered!
            ZStack {
                // Center: -5s · ExpressivePlayButton · +5s
                HStack(spacing: 14) {
                    Button { vm.seekBackward() } label: {
                        Image(systemName: "gobackward.5")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .help("Rewind \(vm.seekStepSeconds)s (←)")

                    ExpressivePlayButton(isPlaying: ctrl.isPlaying) {
                        vm.togglePlayPause()
                    }

                    Button { vm.seekForward() } label: {
                        Image(systemName: "goforward.5")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .help("Forward \(vm.seekStepSeconds)s (→)")
                }

                // Left & Right Groups
                HStack {
                    // Left: Prev / Next + Persistent Global Volume
                    HStack(spacing: 10) {
                        Button { vm.playPrevious() } label: {
                            Image(systemName: "backward.end.fill")
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.currentIndex == 0 && ctrl.positionMs < 4_000)

                        Button { vm.playNext() } label: {
                            Image(systemName: "forward.end.fill")
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.currentIndex + 1 >= vm.queue.count)

                        Divider().frame(height: 16).overlay(VidplayerTheme.hairline)

                        Button { vm.toggleMute() } label: {
                            Image(systemName: vm.muted || vm.volume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .help("Mute / Unmute (M)")

                        Slider(
                            value: Binding(
                                get: { Double(vm.muted ? 0 : vm.volume) },
                                set: { vm.setVolume(Float($0)) }
                            ),
                            in: 0 ... 1
                        )
                        .tint(VidplayerTheme.accentPeach)
                        .frame(width: 96)
                    }

                    Spacer()

                    // Right: Speed, Resize, Similar Scene
                    HStack(spacing: 8) {
                        Button { vm.cyclePlaybackSpeed() } label: {
                            Text(String(format: "%.2gx", vm.playbackSpeed))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(VidplayerTheme.onSurface)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(VidplayerTheme.surfaceHigh))
                        }
                        .buttonStyle(.plain)
                        .help("Cycle playback speed")

                        Button { vm.cycleResizeMode() } label: {
                            Text(vm.resizeMode.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VidplayerTheme.onSurface)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(VidplayerTheme.surfaceHigh))
                        }
                        .buttonStyle(.plain)

                        Button { vm.findSimilarToCurrentScene() } label: {
                            Image(systemName: "sparkles.rectangle.stack")
                                .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                                .padding(7)
                                .background(Circle().fill(VidplayerTheme.aiPeriwinkleContainer))
                        }
                        .buttonStyle(.plain)
                        .help("Find similar scenes in library")
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(VidplayerTheme.surfaceLow.opacity(0.92))
                .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(VidplayerTheme.hairline))
        )
        .padding(.horizontal, 24)
        .padding(.bottom, 18)
    }

    // MARK: - Docked Queue Sidebar (with Clipstral Semantic Search)

    private func queueSidebar(vm: PlayerViewModel) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("Up Next")
                    .font(.headline)
                    .foregroundStyle(VidplayerTheme.onSurface)
                Spacer()
                Text("\(vm.currentIndex + 1) / \(vm.queue.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            }
            .padding(14)

            HStack(spacing: 6) {
                Image(systemName: vm.isQueueSearching ? "sparkles" : "magnifyingglass")
                    .foregroundStyle(vm.isQueueSearching ? VidplayerTheme.aiPeriwinkle : VidplayerTheme.onSurfaceVariant)
                TextField(
                    "Semantic queue search…",
                    text: Binding(
                        get: { vm.queueSearchText },
                        set: { vm.updateQueueSearchText($0) }
                    )
                )
                .textFieldStyle(.plain)
                if !vm.queueSearchText.isEmpty {
                    Button { vm.updateQueueSearchText("") } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10).fill(VidplayerTheme.surface))
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider().overlay(VidplayerTheme.hairline)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(vm.filteredQueue) { item in
                            let isCurrent = item.id == vm.currentVideo?.id
                            let hit = vm.queueVisualHits[item.id]
                            Button {
                                let targetMs = hit?.hasTimestamp == true ? hit?.matchedTimestampMs : nil
                                vm.switchToQueueItem(item, startMs: targetMs)
                            } label: {
                                HStack(spacing: 10) {
                                    VideoThumbnailImage(path: item.thumbnailPath, fallbackHue: VideoFormatting.hue(for: item.id))
                                        .frame(width: 82, height: 48)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.title)
                                            .font(.caption.weight(isCurrent ? .bold : .medium))
                                            .foregroundStyle(isCurrent ? VidplayerTheme.accentPeach : VidplayerTheme.onSurface)
                                            .lineLimit(2)
                                        if let hit {
                                            VisualMatchPill(hit: hit)
                                        } else if item.durationMs > 0 {
                                            Text(VideoFormatting.duration(item.durationMs))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                        }
                                    }
                                    Spacer()
                                }
                                .padding(8)
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(isCurrent ? VidplayerTheme.accentPeachDeep.opacity(0.45) : Color.clear)
                                )
                            }
                            .buttonStyle(.plain)
                            .id(item.id)
                        }
                    }
                    .padding(10)
                }
                .onAppear {
                    if let cur = vm.currentVideo?.id {
                        proxy.scrollTo(cur, anchor: .center)
                    }
                }
            }
        }
        .background(VidplayerTheme.surfaceLow)
    }

    // MARK: - Tracks, Offline STT & Live AI Dubbing Popover

    private func tracksAndSpeechPopover(vm: PlayerViewModel, ctrl: AdaptivePlaybackController) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Audio Tracks")
                    .font(.headline)
                    .foregroundStyle(VidplayerTheme.onSurface)
                if ctrl.audioTracks.isEmpty {
                    Text("Default audio track")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                } else {
                    ForEach(ctrl.audioTracks) { track in
                        Button {
                            vm.selectAudioTrack(track)
                        } label: {
                            HStack {
                                Image(systemName: track.isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(track.isSelected ? VidplayerTheme.accentPeach : VidplayerTheme.onSurfaceVariant)
                                VStack(alignment: .leading) {
                                    Text(track.label).font(.callout)
                                    if !track.details.isEmpty {
                                        Text(track.details).font(.caption2).foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                    }
                                }
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

                Divider().overlay(VidplayerTheme.hairline)

                HStack {
                    Text("Subtitles")
                        .font(.headline)
                        .foregroundStyle(VidplayerTheme.onSurface)
                    Spacer()
                    Button("Load .srt/.vtt") { vm.pickExternalSubtitle() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Button { vm.selectSubtitleTrack(nil) } label: {
                    HStack {
                        Image(systemName: ctrl.subtitlesDisabled ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(ctrl.subtitlesDisabled ? VidplayerTheme.accentPeach : VidplayerTheme.onSurfaceVariant)
                        Text("Off").font(.callout)
                        Spacer()
                    }
                }
                .buttonStyle(.plain)

                ForEach(ctrl.subtitleTracks) { track in
                    Button { vm.selectSubtitleTrack(track) } label: {
                        HStack {
                            Image(systemName: track.isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(track.isSelected ? VidplayerTheme.accentPeach : VidplayerTheme.onSurfaceVariant)
                            Text(track.label).font(.callout).lineLimit(1)
                            Spacer()
                            if track.isExternal {
                                Text("EXT").font(.caption2).foregroundStyle(VidplayerTheme.aiPeriwinkle)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }

                // Offline Apple Silicon Speech-to-Text
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        vm.generateOfflineSubtitles()
                    } label: {
                        Label("Generate Offline Subtitles (Apple Speech)", systemImage: "waveform.badge.mic")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(VidplayerTheme.aiPeriwinkleContainer)
                    .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    .disabled(vm.speechService.generationProgress.isGenerating)

                    let stt = vm.speechService.generationProgress
                    if stt.isGenerating {
                        ProgressView(value: stt.fraction).tint(VidplayerTheme.aiPeriwinkle)
                    }
                    if let status = stt.statusLabel {
                        Text(status).font(.caption2).foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    }
                    if let err = stt.errorMessage {
                        Text(err).font(.caption2).foregroundStyle(.red)
                    }
                }

                Divider().overlay(VidplayerTheme.hairline)

                // Live AI Subtitle Dubbing
                Toggle(
                    "Live AI Subtitle Dubbing (with Audio Ducking)",
                    isOn: Binding(get: { vm.aiDubEnabled }, set: { vm.setAIDubEnabled($0) })
                )
                .font(.callout)

                if vm.aiDubEnabled && !vm.speechService.availableVoices.isEmpty {
                    Picker(
                        "Voice",
                        selection: Binding(get: { vm.aiDubVoiceIdentifier }, set: { vm.setAIDubVoice($0) })
                    ) {
                        Text("System Best Voice").tag("")
                        ForEach(vm.speechService.availableVoices, id: \.identifier) { voice in
                            Text("\(voice.name) (\(voice.language))").tag(voice.identifier)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Subtitle Sync Delay: \(vm.subtitleStyle.delayMs) ms")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    Slider(
                        value: Binding(
                            get: { Double(vm.subtitleStyle.delayMs) },
                            set: { val in vm.updateSubtitleStyle { $0.delayMs = Int64(val) } }
                        ),
                        in: -3000 ... 3000,
                        step: 100
                    )
                    Text("Subtitle Size: \(Int(vm.subtitleStyle.fontScale * 100))%")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    Slider(
                        value: Binding(
                            get: { vm.subtitleStyle.fontScale },
                            set: { val in vm.updateSubtitleStyle { $0.fontScale = val } }
                        ),
                        in: 0.7 ... 1.6
                    )
                }
            }
            .padding(16)
        }
        .frame(width: 340, height: 460)
        .background(VidplayerTheme.surfaceLow)
    }

    // MARK: - Pro Tools Popover

    private func proToolsPopover(vm: PlayerViewModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // A-B Loop & Clip Export
                Text("A-B Loop & Clip Export").font(.headline)
                HStack(spacing: 8) {
                    Button("Set A") { vm.setAbStart() }.buttonStyle(.bordered)
                    Button("Set B") { vm.setAbEnd() }.buttonStyle(.bordered)
                    Button("Clear") { vm.clearAbLoop() }.buttonStyle(.bordered)
                    Spacer()
                    Button {
                        vm.exportAbClip()
                    } label: {
                        if vm.isExportingClip {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Export MP4", systemImage: "square.and.arrow.up")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(VidplayerTheme.accentPeach)
                    .foregroundStyle(.black)
                    .disabled(vm.isExportingClip)
                }

                Divider().overlay(VidplayerTheme.hairline)

                // Frame Step & PNG Capture
                Text("Frame Tools").font(.headline)
                HStack(spacing: 8) {
                    Button("-1 Frame (,)") { vm.controller.stepFrame(forward: false) }.buttonStyle(.bordered)
                    Button("+1 Frame (.)") { vm.controller.stepFrame(forward: true) }.buttonStyle(.bordered)
                    Spacer()
                    Button { vm.captureFramePNG() } label: {
                        Label("Save PNG", systemImage: "camera")
                    }
                    .buttonStyle(.bordered)
                }

                Divider().overlay(VidplayerTheme.hairline)

                // Chapters (Embedded + Clipstral AI Scene Chapters)
                if !vm.chapters.isEmpty {
                    Text("Chapters (\(vm.chapters.count))").font(.headline)
                    ForEach(vm.chapters) { ch in
                        Button { vm.seekTo(ch.startMs) } label: {
                            HStack {
                                if ch.isAIGenerated {
                                    Image(systemName: "sparkles").foregroundStyle(VidplayerTheme.aiPeriwinkle)
                                }
                                Text(ch.title).font(.caption).lineLimit(1)
                                Spacer()
                                Text(VideoFormatting.duration(ch.startMs))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Divider().overlay(VidplayerTheme.hairline)
                }

                // Bookmarks
                Text("Bookmarks").font(.headline)
                HStack {
                    TextField("Bookmark label (optional)", text: $newBookmarkLabel)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        vm.addBookmark(label: newBookmarkLabel)
                        newBookmarkLabel = ""
                    }
                    .buttonStyle(.bordered)
                }
                ForEach(vm.bookmarks) { bm in
                    HStack {
                        Button { vm.seekTo(bm.positionMs) } label: {
                            HStack {
                                Image(systemName: "bookmark.fill").foregroundStyle(.yellow)
                                Text(bm.label).font(.caption).lineLimit(1)
                                Spacer()
                                Text(VideoFormatting.duration(bm.positionMs)).font(.caption2.monospacedDigit())
                            }
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) { vm.deleteBookmark(bm) } label: {
                            Image(systemName: "trash").font(.caption)
                        }
                        .buttonStyle(.plain)
                    }
                }

                Divider().overlay(VidplayerTheme.hairline)

                // Picture, Ambient Glow & Transform
                Text("Picture & Transform").font(.headline)
                Toggle(
                    "Ambient Cinema Glow",
                    isOn: Binding(
                        get: { vm.pictureConfig.ambientGlowEnabled },
                        set: { v in vm.updatePictureConfig { $0.ambientGlowEnabled = v } }
                    )
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text("Brightness: \(Int((vm.pictureConfig.brightness * 100).rounded()))%")
                        .font(.caption2).foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    Slider(
                        value: Binding(
                            get: { vm.pictureConfig.brightness },
                            set: { v in vm.updatePictureConfig { $0.brightness = v } }
                        ),
                        in: -0.4 ... 0.4
                    )
                    Text("Contrast: \(Int((vm.pictureConfig.contrast * 100).rounded()))%")
                        .font(.caption2).foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    Slider(
                        value: Binding(
                            get: { vm.pictureConfig.contrast },
                            set: { v in vm.updatePictureConfig { $0.contrast = v } }
                        ),
                        in: 0.5 ... 1.6
                    )
                    Text("Saturation: \(Int((vm.pictureConfig.saturation * 100).rounded()))%")
                        .font(.caption2).foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    Slider(
                        value: Binding(
                            get: { vm.pictureConfig.saturation },
                            set: { v in vm.updatePictureConfig { $0.saturation = v } }
                        ),
                        in: 0.0 ... 1.8
                    )
                }
                HStack(spacing: 8) {
                    Button("Rotate 90°") { vm.transform = vm.transform.rotatedClockwise }.buttonStyle(.bordered)
                    Button("Flip H") { vm.transform.flipHorizontal.toggle() }.buttonStyle(.bordered)
                    Button("Flip V") { vm.transform.flipVertical.toggle() }.buttonStyle(.bordered)
                    Button("Reset") {
                        vm.transform = VideoTransformState()
                        vm.updatePictureConfig {
                            $0.brightness = 0
                            $0.contrast = 1
                            $0.saturation = 1
                        }
                    }
                    .buttonStyle(.bordered)
                }

                Divider().overlay(VidplayerTheme.hairline)

                // Audio Equalizer & Volume Boost
                Text("Audio EQ & Boost").font(.headline)
                Picker(
                    "Equalizer",
                    selection: Binding(get: { vm.eqPreset }, set: { vm.setEqPreset($0) })
                ) {
                    ForEach(EqualizerPreset.allCases) { preset in
                        Text(preset.rawValue).tag(preset)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Volume Boost (libmpv): \(vm.audioBoostPercent)%")
                        .font(.caption2).foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    Slider(
                        value: Binding(
                            get: { Double(vm.audioBoostPercent) },
                            set: { vm.setAudioBoost(Int($0)) }
                        ),
                        in: 100 ... 200,
                        step: 10
                    )
                }

                Divider().overlay(VidplayerTheme.hairline)

                // Sleep Timer & LAN Handoff
                Picker(
                    "Sleep Timer",
                    selection: Binding(get: { vm.sleepTimerMode }, set: { vm.setSleepTimer($0) })
                ) {
                    ForEach(SleepTimerMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }

                if !vm.lanService.discoveredPeers.isEmpty {
                    Text("LAN Handoff").font(.headline)
                    ForEach(vm.lanService.discoveredPeers) { peer in
                        Button {
                            vm.handoffToPeer(peer)
                        } label: {
                            Label("Send to \(peer.name)", systemImage: "airplayvideo")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 360, height: 540)
        .background(VidplayerTheme.surfaceLow)
    }

    // MARK: - In-Video Scene & Quote Jump Search Popover

    private func inVideoSearchPopover(vm: PlayerViewModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "sparkles").foregroundStyle(VidplayerTheme.aiPeriwinkle)
                Text("Jump to Scene or Quote")
                    .font(.headline)
                    .foregroundStyle(VidplayerTheme.onSurface)
            }

            HStack(spacing: 6) {
                TextField(
                    "Describe a moment or spoken quote…",
                    text: Binding(
                        get: { vm.inVideoSearchText },
                        set: { vm.updateInVideoSearch($0) }
                    )
                )
                .textFieldStyle(.roundedBorder)
                if vm.isSearchingInVideo {
                    ProgressView().controlSize(.small)
                }
            }

            if vm.indexCoordinator.modelState.status != .ready {
                Text("Download Mistral Clipstral in AI Hub to search inside videos.")
                    .font(.caption)
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            } else if vm.inVideoSearchHits.isEmpty && !vm.inVideoSearchText.isEmpty && !vm.isSearchingInVideo {
                Text("No indexed scene timestamps matched yet.")
                    .font(.caption)
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(vm.inVideoSearchHits) { hit in
                            Button {
                                vm.seekTo(hit.matchedTimestampMs, exact: true)
                            } label: {
                                HStack {
                                    VisualMatchPill(hit: hit)
                                    Text(hit.kind == .spokenQuote ? "Spoken Quote" : "Visual Scene")
                                        .font(.caption)
                                        .foregroundStyle(VidplayerTheme.onSurface)
                                    Spacer()
                                    Image(systemName: "arrow.right.circle.fill")
                                        .foregroundStyle(VidplayerTheme.accentPeach)
                                }
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 9).fill(VidplayerTheme.surface))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 340, height: 340)
        .background(VidplayerTheme.surfaceLow)
    }
}
