import AppKit
import SwiftUI
import VidplayerDesignSystem
import VidplayerIntelligence
import VidplayerModels
import VidplayerPlayback

public struct CinemaPlayerView: View {
    @Environment(\.openWindow) private var openWindow
    public let container: AppContainer
    public let customPlayerVM: PlayerViewModel?
    public let isStandaloneWindow: Bool
    public let onClose: (() -> Void)?
    @FocusState private var isPlayerFocused: Bool
    @FocusState private var isInVideoSearchFocused: Bool
    @State private var keyMonitor: Any?
    @State private var hostingWindow: NSWindow?
    @State private var isDraggingScrubber = false
    @State private var dragScrubMs: Int64 = 0
    @State private var newBookmarkLabel = ""
    @State private var liveMagnification: CGFloat = 1.0
    @State private var livePanOffset: CGSize = .zero
    @State private var stageWidth: CGFloat = 1080
    @State private var isFullscreenWindow = false

    public init(
        container: AppContainer,
        playerVM: PlayerViewModel? = nil,
        isStandaloneWindow: Bool = false,
        onClose: (() -> Void)? = nil
    ) {
        self.container = container
        self.customPlayerVM = playerVM
        self.isStandaloneWindow = isStandaloneWindow
        self.onClose = onClose
    }

    private var activeVM: PlayerViewModel {
        customPlayerVM ?? container.playerVM
    }

    private func closeCurrentPlayer() {
        if let onClose {
            onClose()
        } else {
            container.closePlayer()
        }
    }

    public var body: some View {
        let vm = activeVM
        let ctrl = vm.controller

        HStack(spacing: 0) {
            ZStack {
                // Background: Ambient Cinema Glow or Pure Obsidian Black
                if vm.pictureConfig.ambientGlowEnabled && vm.displayMode == .theater {
                    AmbientCinemaGlowView(palette: ctrl.ambientGlow)
                } else {
                    Color.black.ignoresSafeArea()
                }

                // Video Surface with Picture Filters, Pinch-to-Zoom/Pan, Transform & Hold-for-2x
                AdaptiveVideoSurface(controller: ctrl, resizeMode: vm.resizeMode)
                    .rotationEffect(.degrees(Double(vm.transform.rotationDegrees)))
                    .scaleEffect(
                        x: (vm.transform.flipHorizontal ? -1 : 1) * vm.canvasZoom * liveMagnification,
                        y: (vm.transform.flipVertical ? -1 : 1) * vm.canvasZoom * liveMagnification
                    )
                    .offset(
                        x: vm.canvasPan.width + livePanOffset.width,
                        y: vm.canvasPan.height + livePanOffset.height
                    )
                    .brightness(vm.pictureConfig.brightness)
                    .contrast(vm.pictureConfig.contrast)
                    .saturation(vm.pictureConfig.saturation)
                    .padding(vm.displayMode == .theater ? 22 : 0)
                    .clipShape(RoundedRectangle(cornerRadius: vm.displayMode == .theater ? 16 : 0, style: .continuous))
                    .shadow(color: .black.opacity(0.6), radius: vm.displayMode == .theater ? 32 : 0)
                    .contentShape(Rectangle())
                    .gesture(
                        MagnifyGesture()
                            .onChanged { val in
                                liveMagnification = val.magnification
                            }
                            .onEnded { val in
                                vm.canvasZoom = min(max(vm.canvasZoom * val.magnification, 1.0), 3.0)
                                liveMagnification = 1.0
                                if vm.canvasZoom <= 1.02 { vm.canvasPan = .zero }
                                vm.showOSD("\(Int((vm.canvasZoom * 100).rounded()))%", icon: "magnifyingglass")
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { val in
                                if vm.canvasZoom > 1.02 {
                                    livePanOffset = val.translation
                                }
                            }
                            .onEnded { val in
                                if vm.canvasZoom > 1.02 {
                                    vm.canvasPan = CGSize(
                                        width: vm.canvasPan.width + val.translation.width,
                                        height: vm.canvasPan.height + val.translation.height
                                    )
                                }
                                livePanOffset = .zero
                            }
                    )
                    .onTapGesture(count: 2) {
                        if vm.canvasZoom > 1.02 {
                            vm.resetZoomPan()
                        } else {
                            vm.toggleDisplayMode()
                        }
                    }
                    .onTapGesture(count: 1) {
                        vm.togglePlayPause()
                    }
                    .onLongPressGesture(minimumDuration: 0.35, pressing: { pressing in
                        vm.setTempSpeedBoost(pressing)
                    }, perform: {})

                // Dual + Primary Subtitle Overlay
                if (ctrl.activeSubtitleText?.isEmpty == false) || (ctrl.secondarySubtitleText?.isEmpty == false) {
                    VStack(spacing: 6) {
                        Spacer()
                        if let sec = ctrl.secondarySubtitleText, !sec.isEmpty {
                            Text(sec)
                                .font(.system(size: 16 * vm.subtitleStyle.fontScale, weight: .medium, design: .rounded))
                                .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.black.opacity(vm.subtitleStyle.backgroundOpacity * 0.85))
                                )
                        }
                        if let text = ctrl.activeSubtitleText, !text.isEmpty {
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
                        }
                    }
                    .padding(.horizontal, 48)
                    .padding(.bottom, vm.showControls ? 128 : vm.subtitleStyle.bottomMarginPt)
                    .allowsHitTesting(false)
                }

                // Translucent OSD Feedback Pill (Volume, Seek, Speed, Zoom, Shader, 2x Hold)
                if let osd = vm.osdText {
                    VStack {
                        HStack(spacing: 8) {
                            if let icon = vm.osdIcon {
                                Image(systemName: icon)
                                    .foregroundStyle(VidplayerTheme.accentPeach)
                            }
                            Text(osd)
                                .font(.callout.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.black.opacity(0.78))
                                .overlay(Capsule().strokeBorder(VidplayerTheme.hairline))
                        )
                        .padding(.top, 82)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }

                // Real-Time Media Info HUD (I)
                if vm.showMediaInfoHUD {
                    VStack {
                        HStack {
                            mediaInfoHUDCard(stats: vm.mediaStats)
                            Spacer()
                        }
                        .padding(.top, 84)
                        .padding(.leading, 22)
                        Spacer()
                    }
                    .transition(.opacity)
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
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if abs(stageWidth - newWidth) > 1 {
                    stageWidth = newWidth
                }
                if let win = hostingWindow {
                    let fs = win.styleMask.contains(.fullScreen)
                    if fs != isFullscreenWindow {
                        isFullscreenWindow = fs
                    }
                }
            }
            .dropDestination(for: URL.self) { items, _ in
                guard let first = items.first else { return false }
                let ext = first.pathExtension.lowercased()
                if ["srt", "vtt", "ass", "ssa", "sub"].contains(ext) {
                    vm.handleDroppedSubtitleURL(first)
                    return true
                }
                if ["glsl", "hook"].contains(ext) {
                    vm.customShaderURL = first
                    vm.shaderPreset = .custom
                    vm.controller.setGlslShader(preset: .custom, customURL: first)
                    vm.showOSD("Loaded \(first.lastPathComponent)", icon: "wand.and.stars")
                    return true
                }
                return false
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
            } else if vm.showTranscriptSidebar {
                Divider().overlay(VidplayerTheme.hairline)
                transcriptSidebar(vm: vm)
                    .frame(width: 330)
                    .transition(.move(edge: .trailing))
            }
        }
        .background(
            ZStack {
                Color.black
                PlayerWindowAccessor { win in
                    guard let win else { return }
                    if hostingWindow !== win {
                        hostingWindow = win
                        win.titlebarAppearsTransparent = true
                        win.isMovableByWindowBackground = false
                        if isStandaloneWindow {
                            win.backgroundColor = .black
                        }
                    }
                    let fs = win.styleMask.contains(.fullScreen)
                    if fs != isFullscreenWindow {
                        isFullscreenWindow = fs
                    }
                }
            }
        )
        .focusable()
        .focused($isPlayerFocused)
        .focusEffectDisabled()
        .onAppear {
            DispatchQueue.main.async {
                isPlayerFocused = true
            }
            installKeyMonitor(vm: vm)
        }
        .onDisappear {
            removeKeyMonitor()
            if isStandaloneWindow {
                vm.close()
            } else if hostingWindow == nil || hostingWindow?.isVisible == false {
                container.closePlayer()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard let closingWindow = note.object as? NSWindow else { return }
            if let hostWin = hostingWindow, closingWindow === hostWin {
                closeCurrentPlayer()
            } else if !isStandaloneWindow && hostingWindow == nil && closingWindow.identifier?.rawValue.contains("standalone-player") != true {
                closeCurrentPlayer()
            }
        }
        .onChange(of: vm.currentVideo?.id) { _, _ in
            DispatchQueue.main.async {
                isPlayerFocused = true
            }
        }
        .onChange(of: vm.activePopover) { _, newValue in
            if newValue == .none {
                DispatchQueue.main.async {
                    isPlayerFocused = true
                }
            } else if newValue == .inVideoSearch {
                DispatchQueue.main.async {
                    isInVideoSearchFocused = true
                }
            }
        }
        .onKeyPress(.space) {
            guard vm.activePopover == .none && !vm.showQueueSidebar && !vm.showTranscriptSidebar else { return .ignored }
            vm.togglePlayPause()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard vm.activePopover == .none else { return .ignored }
            vm.seekBackward()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard vm.activePopover == .none else { return .ignored }
            vm.seekForward()
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard vm.activePopover == .none else { return .ignored }
            vm.adjustVolume(by: 0.08)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard vm.activePopover == .none else { return .ignored }
            vm.adjustVolume(by: -0.08)
            return .handled
        }
        .onKeyPress(.escape) {
            if vm.activePopover != .none {
                vm.activePopover = .none
            } else {
                closeCurrentPlayer()
            }
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "qQfFtTmMpPiIcC,.")) { press in
            guard vm.activePopover == .none && !vm.showQueueSidebar && !vm.showTranscriptSidebar else { return .ignored }
            switch press.characters.lowercased() {
            case "q": vm.toggleQueueSidebar()
            case "f": vm.toggleNativeFullScreen()
            case "t": vm.toggleDisplayMode()
            case "p": vm.toggleNativePiP()
            case "i": vm.toggleMediaInfoHUD()
            case "c": vm.toggleTranscriptSidebar()
            case "m": vm.toggleMute()
            case ",": vm.controller.stepFrame(forward: false)
            case ".": vm.controller.stepFrame(forward: true)
            default: return .ignored
            }
            return .handled
        }
    }

    private func installKeyMonitor(vm: PlayerViewModel) {
        removeKeyMonitor()
        let appContainer = container
        let standalone = isStandaloneWindow
        let closeAction = onClose
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            let chars = event.charactersIgnoringModifiers?.lowercased()
            let handled = MainActor.assumeIsolated { () -> Bool in
                if !standalone && !appContainer.isPlayerPresented { return false }
                // Only intercept keys for the window actually hosting this player instance
                guard let keyWin = NSApp.keyWindow else { return false }
                if let hostWin = hostingWindow, keyWin !== hostWin {
                    return false
                }
                if keyWin.firstResponder is NSTextView {
                    return false
                }
                if keyWin.attachedSheet != nil || keyWin is NSPanel {
                    return false
                }
                if !standalone && hostingWindow == nil && keyWin.identifier?.rawValue.contains("standalone-player") == true {
                    return false
                }
                guard mods.isEmpty else { return false }

                switch keyCode {
                case 123: // Left Arrow
                    guard vm.activePopover == .none else { return false }
                    vm.seekBackward()
                    return true
                case 124: // Right Arrow
                    guard vm.activePopover == .none else { return false }
                    vm.seekForward()
                    return true
                case 126: // Up Arrow
                    guard vm.activePopover == .none else { return false }
                    vm.adjustVolume(by: 0.08)
                    return true
                case 125: // Down Arrow
                    guard vm.activePopover == .none else { return false }
                    vm.adjustVolume(by: -0.08)
                    return true
                case 49: // Space
                    guard vm.activePopover == .none && !vm.showQueueSidebar && !vm.showTranscriptSidebar else { return false }
                    vm.togglePlayPause()
                    return true
                case 53: // Escape
                    if vm.activePopover != .none {
                        vm.activePopover = .none
                    } else if let closeAction {
                        closeAction()
                    } else {
                        appContainer.closePlayer()
                    }
                    return true
                default:
                    guard vm.activePopover == .none && !vm.showQueueSidebar && !vm.showTranscriptSidebar else { return false }
                    guard let chars, chars.count == 1 else { return false }
                    switch chars {
                    case "q": vm.toggleQueueSidebar(); return true
                    case "f": vm.toggleNativeFullScreen(); return true
                    case "t": vm.toggleDisplayMode(); return true
                    case "p": vm.toggleNativePiP(); return true
                    case "i": vm.toggleMediaInfoHUD(); return true
                    case "c": vm.toggleTranscriptSidebar(); return true
                    case "m": vm.toggleMute(); return true
                    case ",": vm.controller.stepFrame(forward: false); return true
                    case ".": vm.controller.stepFrame(forward: true); return true
                    default: return false
                    }
                }
            }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    // MARK: - Top Overlay (Responsive Frosted-Glass Cinema Chrome)

    private func topOverlay(vm: PlayerViewModel, ctrl: AdaptivePlaybackController) -> some View {
        let showExtended = stageWidth >= 1060
        let showMedium = stageWidth >= 820
        let showScenesLabel = stageWidth >= 980
        let showOverflow = !showExtended

        return HStack(spacing: 12) {
            // Left: Circular arrow button to return to Library (hidden in standalone windows)
            if !isStandaloneWindow {
                Button {
                    closeCurrentPlayer()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VidplayerTheme.onSurface)
                        .frame(width: 32, height: 32)
                        .background(
                            Circle()
                                .fill(Color.black.opacity(0.58))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .layoutPriority(2)
                .help("Back to Library (Esc)")
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(vm.currentVideo?.title ?? "Playing")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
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
                .lineLimit(1)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Right: Unified 32pt frosted-glass control clusters that adapt cleanly to any width
            HStack(spacing: 8) {
                // Extended secondary cluster (wide windows only)
                if showExtended {
                    glassCluster {
                        topIconButton(
                            icon: "text.quote",
                            help: "Subtitle CueJump Sidebar (C)",
                            highlighted: vm.showTranscriptSidebar
                        ) {
                            vm.toggleTranscriptSidebar()
                        }

                        topIconButton(
                            icon: "info.circle",
                            help: "Media Info HUD (I)",
                            highlighted: vm.showMediaInfoHUD
                        ) {
                            vm.toggleMediaInfoHUD()
                        }

                        topIconButton(
                            icon: vm.displayMode == .theater ? "rectangle.expand.vertical" : "rectangle.inset.filled",
                            help: "Toggle Theater / Edge-to-Edge (T)"
                        ) {
                            vm.toggleDisplayMode()
                        }

                        if !isStandaloneWindow, let activeVideo = vm.currentVideo {
                            topIconButton(
                                icon: "macwindow.badge.plus",
                                help: "Open in New Window"
                            ) {
                                let urlStr = activeVideo.urlString
                                container.closePlayer()
                                openWindow(id: "standalone-player", value: urlStr)
                            }
                        }

                        if ctrl.activeBackend == .avFoundation {
                            AirPlayRoutePickerView(player: ctrl.avBackend.player)
                                .frame(width: 28, height: 28)
                                .help("AirPlay 2")
                        }
                    }
                }

                // Medium window controls (PiP + Fullscreen)
                if showMedium {
                    glassCluster {
                        topIconButton(
                            icon: ctrl.isPiPActive ? "pip.exit" : "pip.enter",
                            help: "Picture in Picture / Float on Top (P)",
                            highlighted: ctrl.isPiPActive || vm.isAlwaysOnTop
                        ) {
                            vm.toggleNativePiP()
                        }

                        topIconButton(
                            icon: isFullscreenWindow ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                            help: "Toggle Fullscreen (F)",
                            highlighted: isFullscreenWindow
                        ) {
                            vm.toggleNativeFullScreen()
                        }
                    }
                }

                // Primary core controls (always visible, never clipped)
                glassCluster {
                    Button {
                        vm.activePopover = vm.activePopover == .inVideoSearch ? .none : .inVideoSearch
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "sparkle.magnifyingglass")
                                .font(.system(size: 13, weight: .semibold))
                            if showScenesLabel {
                                Text("Scenes")
                                    .font(.caption.weight(.semibold))
                                    .fixedSize()
                            }
                        }
                        .foregroundStyle(vm.activePopover == .inVideoSearch ? .black : VidplayerTheme.aiPeriwinkle)
                        .padding(.horizontal, showScenesLabel ? 9 : 0)
                        .frame(minWidth: 28, minHeight: 26)
                        .background(
                            Capsule(style: .continuous)
                                .fill(vm.activePopover == .inVideoSearch ? VidplayerTheme.accentPeach : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Search Scenes & Dialogue Inside Video (⌘F)")
                    .popover(isPresented: Binding(
                        get: { vm.activePopover == .inVideoSearch },
                        set: { if !$0 { vm.activePopover = .none } }
                    )) {
                        inVideoSearchPopover(vm: vm)
                    }

                    topIconButton(
                        icon: "captions.bubble",
                        help: "Tracks, Subtitles & AI Voice",
                        highlighted: vm.activePopover == .tracks
                    ) {
                        vm.activePopover = vm.activePopover == .tracks ? .none : .tracks
                    }
                    .popover(isPresented: Binding(
                        get: { vm.activePopover == .tracks },
                        set: { if !$0 { vm.activePopover = .none } }
                    )) {
                        tracksAndSpeechPopover(vm: vm, ctrl: ctrl)
                    }

                    topIconButton(
                        icon: "slider.horizontal.3",
                        help: "Playback Tools, Audio & Handoff",
                        highlighted: vm.activePopover == .tools
                    ) {
                        vm.activePopover = vm.activePopover == .tools ? .none : .tools
                    }
                    .popover(isPresented: Binding(
                        get: { vm.activePopover == .tools },
                        set: { if !$0 { vm.activePopover = .none } }
                    )) {
                        proToolsPopover(vm: vm)
                    }

                    topIconButton(
                        icon: "list.bullet.rectangle",
                        help: "Up Next Queue (Q)",
                        highlighted: vm.showQueueSidebar
                    ) {
                        vm.toggleQueueSidebar()
                    }

                    if showOverflow {
                        Menu {
                            if !showMedium {
                                Button {
                                    vm.toggleNativePiP()
                                } label: {
                                    Label(
                                        ctrl.isPiPActive || vm.isAlwaysOnTop ? "Exit PiP / Float on Top" : "Picture in Picture (P)",
                                        systemImage: ctrl.isPiPActive ? "pip.exit" : "pip.enter"
                                    )
                                }

                                Button {
                                    vm.toggleNativeFullScreen()
                                } label: {
                                    Label(
                                        isFullscreenWindow ? "Exit Fullscreen (F)" : "Enter Fullscreen (F)",
                                        systemImage: isFullscreenWindow ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                                    )
                                }

                                Divider()
                            }

                            Button {
                                vm.toggleTranscriptSidebar()
                            } label: {
                                Label(
                                    vm.showTranscriptSidebar ? "Hide CueJump Sidebar" : "Subtitle CueJump (C)",
                                    systemImage: "text.quote"
                                )
                            }

                            Button {
                                vm.toggleMediaInfoHUD()
                            } label: {
                                Label(
                                    vm.showMediaInfoHUD ? "Hide Media Info HUD" : "Media Info HUD (I)",
                                    systemImage: "info.circle"
                                )
                            }

                            Button {
                                vm.toggleDisplayMode()
                            } label: {
                                Label(
                                    vm.displayMode == .theater ? "Edge-to-Edge Mode (T)" : "Theater Mode (T)",
                                    systemImage: vm.displayMode == .theater ? "rectangle.expand.vertical" : "rectangle.inset.filled"
                                )
                            }

                            if !isStandaloneWindow, let activeVideo = vm.currentVideo {
                                Divider()
                                Button {
                                    let urlStr = activeVideo.urlString
                                    container.closePlayer()
                                    openWindow(id: "standalone-player", value: urlStr)
                                } label: {
                                    Label("Open in New Window", systemImage: "macwindow.badge.plus")
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(VidplayerTheme.onSurface)
                                .frame(width: 28, height: 26)
                                .contentShape(Circle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("More Player Controls")
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, isFullscreenWindow ? 16 : 36)
        .padding(.bottom, 16)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.82), Color.black.opacity(0.36), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private func glassCluster<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 3) {
            content()
        }
        .padding(.horizontal, 4)
        .frame(height: 32)
        .background(
            Capsule(style: .continuous)
                .fill(Color.black.opacity(0.58))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
        )
    }

    private func topIconButton(
        icon: String,
        help: String,
        highlighted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(highlighted ? .black : VidplayerTheme.onSurface)
                .frame(width: 28, height: 26)
                .background(
                    Capsule(style: .continuous)
                        .fill(highlighted ? VidplayerTheme.accentPeach : Color.clear)
                )
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Bottom Control Dock (Centered Play/Pause Bar + Thumb-Tracking Preview Scrubber)

    private func bottomControlDock(vm: PlayerViewModel, ctrl: AdaptivePlaybackController) -> some View {
        let duration = max(ctrl.durationMs, vm.currentVideo?.durationMs ?? 1)
        let activePos = isDraggingScrubber ? dragScrubMs : ctrl.positionMs
        let showPreview = (vm.isHoveringScrubber || isDraggingScrubber) && vm.filmstripScrubEnabled
        let chapterTitle = vm.chapters.last(where: { $0.startMs <= vm.scrubPreviewMs })?.title

        return VStack(spacing: 10) {
            // Single crisp thumb-tracking YouTube/Netflix-style seek preview thumbnail
            if showPreview {
                GeometryReader { geo in
                    let trackWidth = max(geo.size.width, 1)
                    let cardWidth: CGFloat = min(224, trackWidth)
                    let cardHeight: CGFloat = cardWidth * 9 / 16
                    let idealX = trackWidth * vm.scrubPreviewFraction - cardWidth / 2
                    let clampedX = min(max(0, idealX), max(0, trackWidth - cardWidth))

                    VStack(spacing: 5) {
                        ZStack(alignment: .bottom) {
                            Group {
                                if let cg = vm.seekPreviewImage {
                                    Image(decorative: cg, scale: 1.0)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    Color(red: 0.08, green: 0.11, blue: 0.16)
                                }
                            }
                            .frame(width: cardWidth, height: cardHeight)
                            .clipped()

                            Text(VideoFormatting.duration(vm.scrubPreviewMs))
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.black.opacity(0.80)))
                                .padding(.bottom, 6)
                        }
                        .frame(width: cardWidth, height: cardHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.85), lineWidth: 1.5)
                        )
                        .shadow(color: .black.opacity(0.55), radius: 12, y: 4)

                        if let chapterTitle, !chapterTitle.isEmpty {
                            Text(chapterTitle)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.black.opacity(0.78)))
                                .frame(maxWidth: cardWidth)
                        }
                    }
                    .offset(x: clampedX)
                }
                .frame(height: (chapterTitle?.isEmpty == false) ? 156 : 132)
                .allowsHitTesting(false)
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

                // Secondary Subtitle (Dual Subtitle Mode)
                if !ctrl.subtitleTracks.isEmpty {
                    Divider().overlay(VidplayerTheme.hairline)
                    Text("Secondary Subtitle (Dual Mode)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    Picker(
                        "Second Track",
                        selection: Binding(
                            get: { vm.secondarySubtitleId ?? "" },
                            set: { id in
                                let match = ctrl.subtitleTracks.first { $0.id == id }
                                vm.selectSecondarySubtitle(match)
                            }
                        )
                    ) {
                        Text("Off").tag("")
                        ForEach(ctrl.subtitleTracks) { track in
                            Text(track.label).tag(track.id)
                        }
                    }
                }

                // Online Subtitle Search (OpenSubtitles)
                Divider().overlay(VidplayerTheme.hairline)
                Text("Search Online Subtitles")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(VidplayerTheme.onSurface)
                HStack(spacing: 6) {
                    TextField(
                        "Movie or episode title…",
                        text: Binding(get: { vm.onlineSubQuery }, set: { vm.onlineSubQuery = $0 })
                    )
                    .textFieldStyle(.roundedBorder)
                    Button {
                        vm.searchOnlineSubtitles()
                    } label: {
                        if vm.isSearchingOnlineSubs {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Search")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.isSearchingOnlineSubs)
                }
                ForEach(vm.onlineSubResults.prefix(6)) { res in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(res.fileName).font(.caption).lineLimit(1)
                            Text(res.language).font(.caption2).foregroundStyle(VidplayerTheme.onSurfaceVariant)
                        }
                        Spacer()
                        Button("Attach") { vm.downloadAndAttachOnlineSubtitle(res) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }

                // Offline Apple Silicon SpeechAnalyzer (macOS 26/27 Neural STT)
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        vm.generateOfflineSubtitles()
                    } label: {
                        Label("Generate Offline Subtitles (SpeechAnalyzer)", systemImage: "waveform.badge.mic")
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

                // Live AI Subtitle Dubbing (Gradium Phonon 31M ANE + System Fallback)
                Toggle(
                    vm.speechService.isUsingGradiumPhonon
                        ? "Live AI Dubbing (Gradium Phonon · ANE)"
                        : "Live AI Subtitle Dubbing (Audio Ducking)",
                    isOn: Binding(get: { vm.aiDubEnabled }, set: { vm.setAIDubEnabled($0) })
                )
                .font(.callout)

                if vm.aiDubEnabled {
                    if vm.speechService.phononState.status == .notDownloaded {
                        Button {
                            vm.speechService.downloadPhononModel()
                        } label: {
                            Label("Upgrade to Gradium Phonon 31M Neural Voices", systemImage: "sparkles")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                    } else if vm.speechService.phononState.status == .downloading {
                        ProgressView(value: vm.speechService.phononState.progress)
                            .tint(VidplayerTheme.accentPeach)
                    } else if vm.speechService.phononState.status == .compiling {
                        Text("Compiling Gradium Phonon for Apple Neural Engine…")
                            .font(.caption2)
                            .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    }

                    Picker(
                        "Voice",
                        selection: Binding(get: { vm.aiDubVoiceIdentifier }, set: { vm.setAIDubVoice($0) })
                    ) {
                        Text(vm.speechService.isUsingGradiumPhonon ? "Gradium Default Voice" : "System Best Voice").tag("")
                        if !vm.speechService.phononState.voices.isEmpty {
                            ForEach(vm.speechService.phononState.voices, id: \.self) { name in
                                Text("Gradium · \(name.capitalized)").tag("phonon:\(name)")
                            }
                        } else {
                            ForEach(vm.speechService.availableVoices, id: \.identifier) { voice in
                                Text("\(voice.name) (\(voice.language))").tag(voice.identifier)
                            }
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

                // Audio Equalizer, Boost & CoreAudio Output Device
                Text("Audio EQ, Boost & Output").font(.headline)
                Picker(
                    "Output Device",
                    selection: Binding(
                        get: { vm.selectedAudioDeviceUID ?? "" },
                        set: { uid in vm.selectAudioOutputDevice(uid: uid.isEmpty ? nil : uid) }
                    )
                ) {
                    Text("System Default").tag("")
                    ForEach(vm.audioOutputDevices) { dev in
                        Text(dev.isDefault ? "\(dev.name) (Default)" : dev.name).tag(dev.uid)
                    }
                }
                .onAppear { vm.refreshAudioOutputDevices() }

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

                // Cinephile Pipeline: GLSL Shaders, Auto-Crop Black Bars, Deinterlace
                Text("Shaders, Crop & Deinterlace (mpv)").font(.headline)
                Picker(
                    "GLSL Video Shader",
                    selection: Binding(get: { vm.shaderPreset }, set: { vm.selectGlslShader($0) })
                ) {
                    ForEach(GlslShaderPreset.allCases) { preset in
                        Text(preset.rawValue).tag(preset)
                    }
                }
                Picker(
                    "Aspect / Black-Bar Crop",
                    selection: Binding(get: { vm.aspectCropMode }, set: { vm.setAspectCrop($0) })
                ) {
                    ForEach(AspectCropMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                Toggle(
                    "Deinterlace",
                    isOn: Binding(get: { vm.deinterlaceEnabled }, set: { vm.setDeinterlace($0) })
                )
                Toggle(
                    "Float Window Always-on-Top",
                    isOn: Binding(get: { vm.isAlwaysOnTop }, set: { _ in vm.toggleAlwaysOnTop() })
                )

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

                if !vm.linkClient.pairedPeers.isEmpty {
                    Text("Send to Paired Device").font(.headline)
                    ForEach(vm.linkClient.pairedPeers) { peer in
                        Button {
                            vm.handoffToLinkPeer(peer, linkHost: container.linkHost)
                        } label: {
                            Label("Play on \(peer.name)", systemImage: peer.platform == "android" ? "ipad.landscape" : "desktopcomputer")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(VidplayerTheme.accentPeach)
                        .foregroundStyle(.black)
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
                .focused($isInVideoSearchFocused)
                if vm.isSearchingInVideo {
                    ProgressView().controlSize(.small)
                }
            }

            if vm.indexCoordinator.modelState.status != .ready {
                Text("Enable AI Search in AI Hub to jump to scenes inside videos.")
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

    // MARK: - Real-Time Media Info HUD (I)

    private func mediaInfoHUDCard(stats: MediaStatsSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg")
                    .foregroundStyle(VidplayerTheme.accentPeach)
                Text("Media Inspector · \(stats.backend.rawValue)")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                statRow("Video", "\(stats.videoCodec) · \(stats.resolution)")
                statRow("Frame Rate", stats.fps > 0 ? String(format: "%.2f fps", stats.fps) : "—")
                statRow("Bitrate", stats.bitrateKbps > 0 ? "\(stats.bitrateKbps) kbps" : "—")
                statRow("Color / HDR", stats.colorSpace)
                statRow("HW Decoder", stats.hwDecoder)
                statRow("Dropped", "\(stats.droppedFrames) frames")
                statRow("Audio", "\(stats.audioCodec) · \(stats.audioChannels)ch")
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.black.opacity(0.80))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(VidplayerTheme.hairline))
        )
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            Text(value)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white)
        }
    }

    // MARK: - Clickable Subtitle Transcript / CueJump Sidebar

    private func transcriptSidebar(vm: PlayerViewModel) -> some View {
        VStack(spacing: 0) {
            HStack {
                Label("Subtitle CueJump", systemImage: "text.quote")
                    .font(.headline)
                    .foregroundStyle(VidplayerTheme.onSurface)
                Spacer()
                Text("\(vm.filteredTranscriptCues.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            }
            .padding(14)

            TextField(
                "Filter dialogue lines…",
                text: Binding(get: { vm.transcriptFilterText }, set: { vm.transcriptFilterText = $0 })
            )
            .textFieldStyle(.roundedBorder)
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider().overlay(VidplayerTheme.hairline)

            if vm.filteredTranscriptCues.isEmpty {
                Spacer()
                Text("Load an .srt/.vtt subtitle (or generate Offline Subtitles) to browse & click any line.")
                    .font(.caption)
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .padding(20)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        let curMs = vm.controller.positionMs
                        ForEach(vm.filteredTranscriptCues) { cue in
                            let isActive = curMs >= cue.startMs && curMs <= cue.endMs
                            Button {
                                vm.seekTo(cue.startMs, exact: true)
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Text(VideoFormatting.duration(cue.startMs))
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(isActive ? VidplayerTheme.accentPeach : VidplayerTheme.aiPeriwinkle)
                                        .frame(width: 44, alignment: .leading)
                                    Text(cue.text)
                                        .font(.caption)
                                        .foregroundStyle(isActive ? .white : VidplayerTheme.onSurface)
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                }
                                .padding(8)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(isActive ? VidplayerTheme.accentPeachDeep.opacity(0.55) : Color.clear)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                }
            }
        }
                .background(VidplayerTheme.surfaceLow)
    }
}

private struct PlayerWindowAccessor: NSViewRepresentable {
    let onResolve: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            onResolve(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            onResolve(nsView.window)
        }
    }
}
