import AppKit
import SwiftUI
import VidplayerData
import VidplayerDesignSystem
import VidplayerIntelligence
import VidplayerModels
import VidplayerPlatform

public struct SourcesSheetView: View {
    @Environment(\.dismiss) private var dismiss
    public let container: AppContainer

    @State private var selectedTab: SourcesTab = .folders

    private enum SourcesTab: String, CaseIterable, Identifiable {
        case folders = "Folders & Vault"
        case duplicates = "Duplicate Finder"
        case continuity = "LAN Continuity"
        var id: String { rawValue }
    }

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        let vm = container.libraryVM
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sources, Vault & Continuity")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.onSurface)
                    Text("Manage local folders, external drives, Touch ID Vault, and perceptual duplicates.")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Picker("", selection: $selectedTab) {
                ForEach(SourcesTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.bottom, 14)

            Divider().overlay(VidplayerTheme.hairline)

            Group {
                switch selectedTab {
                case .folders:
                    foldersTab(vm: vm)
                case .duplicates:
                    duplicatesTab(vm: vm)
                case .continuity:
                    continuityTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 640, height: 500)
        .background(VidplayerTheme.canvas)
    }

    private func foldersTab(vm: LibraryViewModel) -> some View {
        VStack(spacing: 12) {
            HStack {
                Button {
                    container.addFolder()
                } label: {
                    Label("Add Folder or Drive", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(VidplayerTheme.accentPeach)
                .foregroundStyle(.black)

                Button {
                    Task { await vm.syncAllSources() }
                } label: {
                    Label("Refresh All", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(vm.isSyncing)

                Spacer()
                Text("\(vm.sources.count) source\(vm.sources.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            if vm.sources.isEmpty {
                Spacer()
                ExpressiveEmptyCard(
                    systemImage: "folder.badge.plus",
                    title: "No folders added yet",
                    message: "Add Movies, Downloads, external SSDs, or mounted SMB shares to build your cinema library.",
                    primaryTitle: "Add Folder",
                    onPrimary: { container.addFolder() }
                )
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(vm.sources) { source in
                            HStack(spacing: 12) {
                                Image(systemName: iconForSource(source))
                                    .font(.title3)
                                    .foregroundStyle(source.isLocked ? VidplayerTheme.aiPeriwinkle : VidplayerTheme.accentPeach)
                                    .frame(width: 34, height: 34)
                                    .background(RoundedRectangle(cornerRadius: 10).fill(VidplayerTheme.surfaceHigh))

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(source.name)
                                            .font(.callout.weight(.semibold))
                                            .foregroundStyle(VidplayerTheme.onSurface)
                                        if source.isLocked {
                                            Label("Touch ID Vault", systemImage: "lock.fill")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(Capsule().fill(VidplayerTheme.aiPeriwinkleContainer))
                                        }
                                    }
                                    Text("\(source.videoCount) videos · \(source.url?.path ?? source.urlString)")
                                        .font(.caption)
                                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Button {
                                    Task { await vm.toggleSourceLock(source) }
                                } label: {
                                    Image(systemName: source.isLocked ? "lock.open" : "lock")
                                }
                                .buttonStyle(.borderless)
                                .help(source.isLocked ? "Remove Touch ID Vault lock" : "Lock folder with Touch ID")

                                Button {
                                    Task { await vm.syncSource(source) }
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                }
                                .buttonStyle(.borderless)
                                .help("Rescan folder")

                                Button(role: .destructive) {
                                    Task { await vm.deleteSource(source) }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help("Remove folder from library")
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 14).fill(VidplayerTheme.surfaceLow))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(VidplayerTheme.hairline))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                }
            }
        }
    }

    private func duplicatesTab(vm: LibraryViewModel) -> some View {
        VStack(spacing: 12) {
            HStack {
                Text("Uses on-device visual embeddings (≥ 96% similarity) to catch re-encodes and identical clips.")
                    .font(.caption)
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                Spacer()
                Button {
                    vm.scanDuplicates()
                } label: {
                    if vm.isScanningDuplicates {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Scan Library", systemImage: "sparkles")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(VidplayerTheme.aiPeriwinkle)
                .foregroundStyle(.black)
                .disabled(vm.isScanningDuplicates)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            if vm.duplicateGroups.isEmpty {
                Spacer()
                ExpressiveEmptyCard(
                    systemImage: "square.on.square.dashed",
                    title: "No perceptual duplicates found",
                    message: "Enable AI Search indexing, then click Scan Library to discover duplicate or re-encoded videos."
                )
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(vm.duplicateGroups) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(group.isExactByteMatch ? "Exact Size Match" : "Perceptual Match")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                                    Text("· \(Int((group.similarity * 100).rounded()))% similar")
                                        .font(.caption)
                                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                    Spacer()
                                }
                                ForEach(group.videos) { v in
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(v.title)
                                                .font(.callout.weight(.medium))
                                                .foregroundStyle(VidplayerTheme.onSurface)
                                                .lineLimit(1)
                                            Text("\(VideoFormatting.bytes(v.sizeBytes)) · \(v.relativePath)")
                                                .font(.caption2)
                                                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Button("Reveal") {
                                            if let url = v.url {
                                                NSWorkspace.shared.activateFileViewerSelecting([url])
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                            }
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 14).fill(VidplayerTheme.surfaceLow))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(VidplayerTheme.hairline))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                }
            }
        }
    }

    private var continuityTab: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Discovers Vidplayer / Vids peers advertising `_vids._tcp` on your local Wi-Fi for instant playback handoff.")
                    .font(.caption)
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                Spacer()
                Button("Rescan") {
                    container.lanService.startDiscovery()
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            if container.lanService.discoveredPeers.isEmpty {
                Spacer()
                ExpressiveEmptyCard(
                    systemImage: "wifi",
                    title: "Scanning local network…",
                    message: "Open Vidplayer or a Vids server on another device on the same Wi-Fi to hand off playback."
                )
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(container.lanService.discoveredPeers) { peer in
                            HStack {
                                Image(systemName: "laptopcomputer.and.iphone")
                                    .foregroundStyle(VidplayerTheme.accentPeach)
                                VStack(alignment: .leading) {
                                    Text(peer.name)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(VidplayerTheme.onSurface)
                                    Text("\(peer.host):\(peer.port)")
                                        .font(.caption)
                                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                }
                                Spacer()
                            }
                            .padding(12)
                            .background(RoundedRectangle(cornerRadius: 12).fill(VidplayerTheme.surfaceLow))
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
        }
    }

    private func iconForSource(_ source: MediaSource) -> String {
        switch source.type {
        case .localFolder: "folder.fill"
        case .externalVolume: "externaldrive.fill"
        case .smbMount: "server.rack"
        case .vidsServer: "network"
        }
    }
}

public struct SmartAIHubSheetView: View {
    @Environment(\.dismiss) private var dismiss
    public let container: AppContainer

    @State private var selectedVariant: String = "gpu-int8-block32"
    @State private var includeANEVision: Bool = false
    @State private var indexDensity: VisualIndexDensity = .balanced
    @State private var pluggedInOnly: Bool = true
    @State private var showDeleteConfirm: Bool = false

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        let coord = container.indexCoordinator
        let model = coord.modelState
        let progress = coord.indexProgress

        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(VidplayerTheme.aiPeriwinkleContainer)
                            .frame(width: 40, height: 40)
                        Image(systemName: "sparkles")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AI Hub · On-Device Models")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(VidplayerTheme.onSurface)
                        Text("100% offline visual search, 16-frame scene understanding, and neural voice dubbing")
                            .font(.caption)
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    }
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Divider().overlay(VidplayerTheme.hairline)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Model Card
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Visual Search Model (Mistral Clipstral · CoreAI)")
                                .font(.headline)
                                .foregroundStyle(VidplayerTheme.onSurface)
                            Spacer()
                            statusBadge(model.status)
                        }

                        Picker("Quantization Variant", selection: $selectedVariant) {
                            Text("GPU Int8 Block32 · 1.54 GB (Recommended)").tag("gpu-int8-block32")
                            Text("GPU FP16 · 2.48 GB (Full Precision)").tag("gpu-fp16")
                        }
                        .pickerStyle(.radioGroup)
                        .disabled(model.status == .downloading)

                        Toggle("Also install Apple Neural Engine vision offload (`ane-fp16`, +818 MB)", isOn: $includeANEVision)
                            .font(.callout)
                            .disabled(model.status == .downloading)

                        if model.status == .downloading {
                            VStack(alignment: .leading, spacing: 6) {
                                ProgressView(value: model.progress)
                                    .tint(VidplayerTheme.aiPeriwinkle)
                                HStack {
                                    Text(model.activeAssetName ?? "Downloading from Hugging Face…")
                                        .font(.caption)
                                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                    Spacer()
                                    Text("\(VideoFormatting.bytes(model.downloadedBytes)) / \(VideoFormatting.bytes(model.totalBytes))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                }
                            }
                        }

                        if let err = model.errorMessage {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }

                        HStack(spacing: 10) {
                            if model.status == .downloading {
                                Button("Cancel Download", role: .destructive) {
                                    coord.cancelDownload()
                                }
                                .buttonStyle(.bordered)
                            } else if model.status == .ready {
                                Button {
                                    coord.downloadModelAndIndex(variantID: selectedVariant, includeANEVision: includeANEVision)
                                } label: {
                                    Label("Verify / Update Variant", systemImage: "arrow.down.circle")
                                }
                                .buttonStyle(.bordered)

                                Spacer()

                                Button("Delete Model & Index", role: .destructive) {
                                    showDeleteConfirm = true
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Button {
                                    coord.downloadModelAndIndex(variantID: selectedVariant, includeANEVision: includeANEVision)
                                } label: {
                                    Label("Download Clipstral & Index Library", systemImage: "arrow.down.circle.fill")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(VidplayerTheme.aiPeriwinkle)
                                .foregroundStyle(.black)
                            }
                        }
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 16).fill(VidplayerTheme.surfaceLow))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(VidplayerTheme.hairline))

                    // Index Progress Card
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Visual & Temporal Library Index")
                                .font(.headline)
                                .foregroundStyle(VidplayerTheme.onSurface)
                            Spacer()
                            Text("\(progress.indexedVideos) / \(progress.totalVideos) videos · \(progress.totalEmbeddings) vectors")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                        }

                        ProgressView(value: progress.progressFraction)
                            .tint(VidplayerTheme.accentPeach)

                        if progress.isRunning {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(progress.pausedForPlayback
                                     ? "Paused during video playback"
                                     : progress.thermalThrottled
                                     ? "Cooling down (thermal protection active)"
                                     : "\(progress.stageLabel)\(progress.currentVideoTitle.map { " · \($0)" } ?? "")")
                                    .font(.caption)
                                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                    .lineLimit(1)
                            }
                        }

                        Picker("Scene Sampling Density", selection: $indexDensity) {
                            ForEach(VisualIndexDensity.allCases) { d in
                                Text("\(d.label) (\(d.frameSummary))").tag(d)
                            }
                        }
                        .onChange(of: indexDensity) { _, newValue in
                            Task {
                                _ = await container.preferences.updatePreferences { $0.indexDensity = newValue }
                            }
                        }

                        Toggle("Run deep scene + 16-frame clip pass only while plugged in", isOn: $pluggedInOnly)
                            .font(.callout)
                            .onChange(of: pluggedInOnly) { _, newValue in
                                Task {
                                    _ = await container.preferences.updatePreferences { $0.indexStage2PluggedInOnly = newValue }
                                }
                            }

                        HStack(spacing: 10) {
                            if progress.isRunning {
                                Button {
                                    coord.pauseIndexing()
                                } label: {
                                    Label("Pause Indexing", systemImage: "pause.fill")
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Button {
                                    coord.startIndexing(forceReindex: false, ignorePowerConstraint: true)
                                } label: {
                                    Label("Index New Videos", systemImage: "play.fill")
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(VidplayerTheme.accentPeach)
                                .foregroundStyle(.black)
                                .disabled(model.status != .ready)

                                Button {
                                    coord.startIndexing(forceReindex: true, ignorePowerConstraint: true)
                                } label: {
                                    Label("Rebuild Full Index", systemImage: "arrow.triangle.2.circlepath")
                                }
                                .buttonStyle(.bordered)
                                .disabled(model.status != .ready)
                            }
                        }
                    }
                    .padding(16)
                    .background(RoundedRectangle(cornerRadius: 16).fill(VidplayerTheme.surfaceLow))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(VidplayerTheme.hairline))

                    // Gradium Phonon 31M TTS Card (Core ML 8 · Apple Neural Engine)
                    phononTTSCard
                }
                .padding(20)
            }
        }
        .frame(width: 640, height: 600)
        .background(VidplayerTheme.canvas)
        .task {
            let prefs = await container.preferences.loadPreferences()
            selectedVariant = prefs.clipstralVariantID
            includeANEVision = prefs.preferNeuralEngineVision
            indexDensity = prefs.indexDensity
            pluggedInOnly = prefs.indexStage2PluggedInOnly
            await coord.refreshState()
        }
        .confirmationDialog(
            "Delete Mistral Clipstral weights and clear the vector index?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Model & Index", role: .destructive) {
                coord.deleteModelAndIndex()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var phononTTSCard: some View {
        let speech = container.speechService
        let ph = speech.phononState

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Gradium Phonon 31M TTS · Core ML (ANE)")
                        .font(.headline)
                        .foregroundStyle(VidplayerTheme.onSurface)
                    Text("Ultra-low-latency (<40 ms) offline neural voices for Live AI Subtitle Dubbing (~95 MB)")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
                Spacer()
                phononStatusBadge(ph.status)
            }

            if ph.status == .downloading {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: ph.progress).tint(VidplayerTheme.accentPeach)
                    HStack {
                        Text("Downloading Gradium Phonon 31M Core ML bundle…")
                            .font(.caption)
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                        Spacer()
                        Text("\(VideoFormatting.bytes(ph.downloadedBytes)) / \(VideoFormatting.bytes(ph.totalBytes))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    }
                }
            } else if ph.status == .compiling {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Compiling Core ML 8 model for Apple Neural Engine…")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
            } else if ph.status == .ready {
                Text("\(ph.voices.count) Gradium neural voice\(ph.voices.count == 1 ? "" : "s") active on Apple Neural Engine")
                    .font(.caption)
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            }

            if let err = ph.errorMessage {
                Text(err).font(.caption).foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                switch ph.status {
                case .downloading:
                    Button("Cancel Download", role: .destructive) {
                        speech.cancelPhononDownload()
                    }
                    .buttonStyle(.bordered)
                case .compiling:
                    EmptyView()
                case .ready:
                    Spacer()
                    Button("Remove Phonon TTS", role: .destructive) {
                        speech.deletePhononModel()
                    }
                    .buttonStyle(.bordered)
                case .notDownloaded, .failed:
                    Button {
                        speech.downloadPhononModel()
                    } label: {
                        Label("Download Gradium Phonon 31M (~95 MB)", systemImage: "waveform.badge.plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(VidplayerTheme.accentPeach)
                    .foregroundStyle(.black)
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(VidplayerTheme.surfaceLow))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(VidplayerTheme.hairline))
    }

    @ViewBuilder
    private func phononStatusBadge(_ status: PhononModelStatus) -> some View {
        let (label, color): (String, Color) = switch status {
        case .notDownloaded: ("Not Installed", VidplayerTheme.onSurfaceVariant)
        case .downloading: ("Downloading…", VidplayerTheme.accentPeach)
        case .compiling: ("Compiling ANE…", VidplayerTheme.aiPeriwinkle)
        case .ready: ("Ready · ANE", Color.green)
        case .failed: ("Failed", Color.red)
        }
        Text(label)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.16)))
    }

    @ViewBuilder
    private func statusBadge(_ status: ClipstralModelStatus) -> some View {
        let (label, color): (String, Color) = switch status {
        case .notDownloaded: ("Not Downloaded", VidplayerTheme.onSurfaceVariant)
        case .downloading: ("Downloading…", VidplayerTheme.aiPeriwinkle)
        case .ready: ("Ready · CoreAI", Color.green)
        case .failed: ("Failed", Color.red)
        }
        Text(label)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.16)))
    }
}
