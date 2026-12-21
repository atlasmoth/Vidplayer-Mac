import SwiftUI
import VidplayerDesignSystem
import VidplayerModels

public struct VidplayerSettingsView: View {
    public let container: AppContainer

    @State private var prefs = AppPreferences()
    @State private var loaded = false

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        TabView {
            playbackTab
                .tabItem { Label("Playback", systemImage: "play.circle") }

            subtitlesTab
                .tabItem { Label("Subtitles & Speech", systemImage: "captions.bubble") }

            aiAndStorageTab
                .tabItem { Label("AI & Storage", systemImage: "sparkles") }

            shortcutsTab
                .tabItem { Label("Shortcuts", systemImage: "keyboard") }
        }
        .frame(width: 520, height: 380)
        .task {
            prefs = await container.preferences.loadPreferences()
            loaded = true
        }
    }

    private var playbackTab: some View {
        Form {
            Picker("Seek Step Interval", selection: Binding(
                get: { prefs.seekStepSeconds },
                set: { val in update { $0.seekStepSeconds = val } }
            )) {
                Text("5 seconds").tag(5)
                Text("10 seconds").tag(10)
                Text("15 seconds").tag(15)
                Text("30 seconds").tag(30)
            }

            Picker("Default Display Mode", selection: Binding(
                get: { prefs.displayMode },
                set: { val in update { $0.displayMode = val } }
            )) {
                Text("Theater").tag(PlayerDisplayMode.theater)
                Text("Edge-to-Edge").tag(PlayerDisplayMode.fullscreen)
            }

            Picker("Default Aspect Mode", selection: Binding(
                get: { prefs.resizeMode },
                set: { val in update { $0.resizeMode = val } }
            )) {
                ForEach(ResizeMode.allCases, id: \.self) { mode in
                    Text(mode.label).tag(mode)
                }
            }

            Toggle("Auto-play next video in queue", isOn: Binding(
                get: { prefs.autoPlayNext },
                set: { val in update { $0.autoPlayNext = val } }
            ))

            Toggle("Show 5-frame filmstrip when scrubbing", isOn: Binding(
                get: { prefs.filmstripScrubEnabled },
                set: { val in update { $0.filmstripScrubEnabled = val } }
            ))

            Toggle("Enable Ambient Cinema Glow in Theater Mode", isOn: Binding(
                get: { prefs.pictureConfig.ambientGlowEnabled },
                set: { val in update { $0.pictureConfig.ambientGlowEnabled = val } }
            ))
        }
        .formStyle(.grouped)
        .padding()
    }

    private var subtitlesTab: some View {
        Form {
            Slider(
                value: Binding(
                    get: { prefs.subtitleStyle.fontScale },
                    set: { val in update { $0.subtitleStyle.fontScale = val } }
                ),
                in: 0.7 ... 1.6
            ) {
                Text("Subtitle Scale (\(Int(prefs.subtitleStyle.fontScale * 100))%)")
            }

            Slider(
                value: Binding(
                    get: { prefs.subtitleStyle.backgroundOpacity },
                    set: { val in update { $0.subtitleStyle.backgroundOpacity = val } }
                ),
                in: 0.0 ... 1.0
            ) {
                Text("Background Opacity (\(Int(prefs.subtitleStyle.backgroundOpacity * 100))%)")
            }

            Toggle("Enable Live AI Subtitle Dubbing by default", isOn: Binding(
                get: { prefs.aiDubEnabled },
                set: { val in update { $0.aiDubEnabled = val } }
            ))

            Picker("Default Dubbing Voice", selection: Binding(
                get: { prefs.aiDubVoiceIdentifier },
                set: { val in update { $0.aiDubVoiceIdentifier = val } }
            )) {
                Text(container.speechService.isUsingGradiumPhonon ? "Gradium Default Voice" : "System Best Voice").tag("")
                ForEach(container.speechService.phononState.voices, id: \.self) { name in
                    Text("Gradium Phonon · \(name.capitalized)").tag("phonon:\(name)")
                }
                ForEach(container.speechService.availableVoices, id: \.identifier) { voice in
                    Text("System · \(voice.name) (\(voice.language))").tag(voice.identifier)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var aiAndStorageTab: some View {
        Form {
            Picker("Scene Indexing Density", selection: Binding(
                get: { prefs.indexDensity },
                set: { val in update { $0.indexDensity = val } }
            )) {
                ForEach(VisualIndexDensity.allCases) { d in
                    Text("\(d.label) — \(d.frameSummary)").tag(d)
                }
            }

            Toggle("Deep scene + 16-frame clip indexing only on AC power", isOn: Binding(
                get: { prefs.indexStage2PluggedInOnly },
                set: { val in update { $0.indexStage2PluggedInOnly = val } }
            ))

            Toggle("Prefer Apple Neural Engine vision offload (`ane-fp16`)", isOn: Binding(
                get: { prefs.preferNeuralEngineVision },
                set: { val in update { $0.preferNeuralEngineVision = val } }
            ))

            Section("Caches & History") {
                Button("Clear Search History") {
                    container.libraryVM.clearSearchHistory()
                }
                Button("Clear Thumbnail Cache") {
                    Task {
                        await container.repository.thumbnails.clearCache()
                        container.showToast("Thumbnail cache cleared")
                    }
                }
                Button("Open Mistral Clipstral AI Hub…") {
                    container.showingAIHubSheet = true
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var shortcutsTab: some View {
        List {
            shortcutRow("Add Video Folder", "⌘O")
            shortcutRow("Focus Search / In-Video Scene Search", "⌘F")
            shortcutRow("Search by Image File", "⌘⇧I")
            shortcutRow("Paste Clipboard Image to Search", "⌘⇧V")
            shortcutRow("Play / Pause", "Space")
            shortcutRow("Seek Back / Forward", "← / →")
            shortcutRow("Volume Up / Down / Mute", "↑ / ↓ / M")
            shortcutRow("Frame Step Backward / Forward", ", / .")
            shortcutRow("Native Fullscreen / Theater / Float on Top", "F / T / P")
            shortcutRow("Toggle Queue Sidebar", "Q")
            shortcutRow("Close Player / Dismiss", "Esc")
        }
    }

    private func shortcutRow(_ title: String, _ keys: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(keys)
                .font(.caption.weight(.semibold).monospaced())
                .foregroundStyle(VidplayerTheme.accentPeach)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(VidplayerTheme.surfaceHigh))
        }
    }

    private func update(_ mutate: @escaping @Sendable (inout AppPreferences) -> Void) {
        guard loaded else { return }
        mutate(&prefs)
        Task {
            _ = await container.preferences.updatePreferences(mutate)
        }
    }
}
