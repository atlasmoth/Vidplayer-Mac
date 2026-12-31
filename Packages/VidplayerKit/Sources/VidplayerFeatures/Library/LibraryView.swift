import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VidplayerData
import VidplayerDesignSystem
import VidplayerIntelligence
import VidplayerModels
import VidplayerPlatform
import VidplayerPlayback

public struct VidplayerRootView: View {
    public let container: AppContainer

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            VidplayerTheme.canvas.ignoresSafeArea()

            if container.isPlayerPresented {
                CinemaPlayerView(container: container)
                    .transition(.opacity)
            } else {
                LibraryShellView(container: container)
                    .transition(.opacity)
            }

            if let toast = container.statusToast {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(VidplayerTheme.onSurface)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        Capsule(style: .continuous)
                            .fill(VidplayerTheme.surfaceHigh.opacity(0.95))
                            .overlay(Capsule().strokeBorder(VidplayerTheme.hairline))
                    )
                    .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
                    .padding(.bottom, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: container.isPlayerPresented)
        .animation(.easeInOut(duration: 0.2), value: container.statusToast)
        .preferredColorScheme(.dark)
        .sheet(isPresented: Binding(
            get: { container.showingSourcesSheet },
            set: { container.showingSourcesSheet = $0 }
        )) {
            SourcesSheetView(container: container)
        }
        .sheet(isPresented: Binding(
            get: { container.showingAIHubSheet },
            set: { container.showingAIHubSheet = $0 }
        )) {
            SmartAIHubSheetView(container: container)
        }
        .sheet(isPresented: Binding(
            get: { container.showingNetworkSheet },
            set: { container.showingNetworkSheet = $0 }
        )) {
            NetworkStreamSheetView(container: container)
        }
        .sheet(isPresented: Binding(
            get: { container.showingLinkSheet },
            set: { container.showingLinkSheet = $0 }
        )) {
            VidplayerLinkSheetView(container: container)
        }
        .sheet(item: Binding(
            get: { container.libraryVM.inspectorVideo },
            set: { container.libraryVM.inspectorVideo = $0 }
        )) { video in
            VideoInspectorSheet(video: video, container: container)
        }
        .sheet(item: Binding(
            get: { container.libraryVM.quickLookVideo },
            set: { container.libraryVM.quickLookVideo = $0 }
        )) { video in
            QuickLookPreviewSheet(video: video, container: container)
        }
        .confirmationDialog(
            "Move \(container.libraryVM.pendingTrashVideos.count) video\(container.libraryVM.pendingTrashVideos.count == 1 ? "" : "s") to Trash?",
            isPresented: Binding(
                get: { !container.libraryVM.pendingTrashVideos.isEmpty },
                set: { if !$0 { container.libraryVM.pendingTrashVideos = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button("Move to Trash", role: .destructive) {
                container.libraryVM.confirmTrashPendingVideos()
            }
            Button("Cancel", role: .cancel) {
                container.libraryVM.pendingTrashVideos = []
            }
        }
        .task {
            WindowBridge.shared.configureMainWindowAppearance()
            await container.bootstrap()
        }
        .background {
            Button("") {
                if container.isPlayerPresented {
                    container.playerVM.activePopover = .inVideoSearch
                } else {
                    container.libraryVM.searchFocusRequestID = UUID()
                }
            }
            .keyboardShortcut("f", modifiers: [.control])
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
    }
}

public struct LibraryShellView: View {
    @Environment(\.openWindow) private var openWindow
    public let container: AppContainer

    @FocusState private var isSearchFocused: Bool
    @State private var showSaveCollectionSheet = false
    @State private var newCollectionName = ""
    @State private var showNewPlaylistAlert = false
    @State private var newPlaylistName = ""
    @State private var pendingPlaylistVideoId: String?
    @State private var pendingClearHistoryAction: ClearHistoryAction?
    @State private var isDropTargeted = false
    @State private var detailWidth: CGFloat = 1000

    private enum ClearHistoryAction: Identifiable {
        case watchOnly
        case searchOnly
        case all

        var id: String {
            switch self {
            case .watchOnly: "watch"
            case .searchOnly: "search"
            case .all: "all"
            }
        }

        var title: String {
            switch self {
            case .watchOnly: "Clear Watch History?"
            case .searchOnly: "Clear Search History?"
            case .all: "Clear All History?"
            }
        }

        var message: String {
            switch self {
            case .watchOnly: "Removes all watch history and saved resume positions. Your video files will not be touched."
            case .searchOnly: "Removes all saved text, image, and video search queries."
            case .all: "Removes all watch history, saved resume positions, and search history. Your video files will not be touched."
            }
        }

        var confirmTitle: String {
            switch self {
            case .watchOnly: "Clear Watch History"
            case .searchOnly: "Clear Search History"
            case .all: "Clear All History"
            }
        }
    }

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        let vm = container.libraryVM
        NavigationSplitView {
            sidebar(vm: vm)
                .navigationSplitViewColumnWidth(min: 220, ideal: 248, max: 300)
        } detail: {
            detailContent(vm: vm)
        }
        .background(VidplayerTheme.canvas)
        .onChange(of: vm.searchFocusRequestID) { _, _ in
            DispatchQueue.main.async {
                isSearchFocused = true
            }
        }
        .dropDestination(for: URL.self) { items, _ in
            guard let url = items.first else { return false }
            var isDir: ObjCBool = false
            if url.isFileURL && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue {
                Task { await vm.addDroppedFolder(url) }
                return true
            }
            let ext = url.pathExtension.lowercased()
            if ["png", "jpg", "jpeg", "heic", "webp", "tiff"].contains(ext) {
                Task { await vm.searchByImageURL(url) }
                return true
            }
            if VideoItem.supportedVideoExtensions.contains(ext) {
                container.handleExternalURLs([url])
                return true
            }
            return false
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(VidplayerTheme.aiPeriwinkle, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(VidplayerTheme.aiPeriwinkleContainer.opacity(0.25))
                    .overlay {
                        VStack(spacing: 10) {
                            Image(systemName: "square.and.arrow.down.on.square")
                                .font(.system(size: 38, weight: .semibold))
                                .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                            Text("Drop a folder to add to library, an image to search scenes, or a video to play")
                                .font(.headline)
                                .foregroundStyle(VidplayerTheme.onSurface)
                        }
                    }
                    .padding(16)
                    .allowsHitTesting(false)
            }
        }
        .alert("Save Smart Collection", isPresented: $showSaveCollectionSheet) {
            TextField("Collection name", text: $newCollectionName)
            Button("Save") {
                vm.saveCurrentSearchAsSmartCollection(name: newCollectionName)
                newCollectionName = ""
            }
            Button("Cancel", role: .cancel) { newCollectionName = "" }
        } message: {
            Text("Saves “\(vm.searchText)” as a dynamic Smart Collection.")
        }
        .alert("New Playlist", isPresented: $showNewPlaylistAlert) {
            TextField("Playlist name", text: $newPlaylistName)
            Button("Create") {
                vm.createPlaylist(name: newPlaylistName, initialVideoId: pendingPlaylistVideoId)
                newPlaylistName = ""
                pendingPlaylistVideoId = nil
            }
            Button("Cancel", role: .cancel) {
                newPlaylistName = ""
                pendingPlaylistVideoId = nil
            }
        }
        .confirmationDialog(
            pendingClearHistoryAction?.title ?? "Clear History?",
            isPresented: Binding(
                get: { pendingClearHistoryAction != nil },
                set: { if !$0 { pendingClearHistoryAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let action = pendingClearHistoryAction {
                Button(action.confirmTitle, role: .destructive) {
                    switch action {
                    case .watchOnly: vm.clearWatchHistory()
                    case .searchOnly: vm.clearSearchHistory()
                    case .all: vm.clearAllHistory()
                    }
                    pendingClearHistoryAction = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingClearHistoryAction = nil
            }
        } message: {
            if let action = pendingClearHistoryAction {
                Text(action.message)
            }
        }
    }

    // MARK: - Sidebar

    private func sidebar(vm: LibraryViewModel) -> some View {
        let visibleModes = LibraryViewMode.allCases.filter { $0 != .folders || vm.hasSubfolders }
        return VStack(spacing: 0) {
            List {
                Section("Library") {
                    ForEach(visibleModes) { mode in
                        Button {
                            vm.setViewMode(mode)
                        } label: {
                            HStack {
                                Label(mode.label, systemImage: mode.systemImage)
                                    .foregroundStyle(
                                        vm.viewMode == mode && vm.activeSmartCollection == nil
                                            ? VidplayerTheme.accentPeach
                                            : VidplayerTheme.onSurface
                                    )
                                Spacer()
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                if !vm.smartCollections.isEmpty {
                    Section("Smart Collections") {
                        ForEach(vm.smartCollections) { col in
                            HStack {
                                Button {
                                    vm.activateSmartCollection(col)
                                } label: {
                                    Label(col.name, systemImage: "sparkles")
                                        .foregroundStyle(
                                            vm.activeSmartCollection?.id == col.id
                                                ? VidplayerTheme.aiPeriwinkle
                                                : VidplayerTheme.onSurface
                                        )
                                }
                                .buttonStyle(.plain)
                                Spacer()
                            }
                            .contextMenu {
                                Button("Delete Collection", role: .destructive) {
                                    vm.deleteSmartCollection(col)
                                }
                            }
                        }
                    }
                }

                Section("Folders & Drives") {
                    Button {
                        vm.selectSource(nil)
                    } label: {
                        HStack {
                            Label("All Sources", systemImage: "internaldrive")
                                .foregroundStyle(vm.activeSourceId == nil ? VidplayerTheme.accentPeach : VidplayerTheme.onSurface)
                            Spacer()
                            Text("\(vm.videos.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    ForEach(vm.sources) { source in
                        Button {
                            vm.selectSource(source.id)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: source.type == .vidsServer
                                      ? "macbook.and.ipad"
                                      : (source.isLocked ? "lock.fill" : "folder.fill"))
                                    .foregroundStyle(
                                        source.isLocked
                                            ? VidplayerTheme.aiPeriwinkle
                                            : (vm.activeSourceId == source.id ? VidplayerTheme.accentPeach : VidplayerTheme.onSurfaceVariant)
                                    )
                                Text(source.name)
                                    .lineLimit(1)
                                    .foregroundStyle(vm.activeSourceId == source.id ? VidplayerTheme.accentPeach : VidplayerTheme.onSurface)
                                Spacer()
                                Text("\(source.videoCount)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Rescan Folder") { Task { await vm.syncSource(source) } }
                            Button(source.isLocked ? "Remove Touch ID Lock" : "Lock with Touch ID") {
                                Task { await vm.toggleSourceLock(source) }
                            }
                            Divider()
                            Button("Remove Source", role: .destructive) { Task { await vm.deleteSource(source) } }
                        }
                    }

                    Button {
                        container.addFolder()
                    } label: {
                        Label("Add Folder…", systemImage: "plus.circle")
                            .foregroundStyle(VidplayerTheme.accentPeach)
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .padding(.top, 28)

            Divider().overlay(VidplayerTheme.hairline)
            aiStatusCard
                .padding(12)
        }
        .background(VidplayerTheme.surfaceLow)
    }

    private var aiStatusCard: some View {
        let model = container.indexCoordinator.modelState
        let progress = container.indexCoordinator.indexProgress

        return Button {
            container.showingAIHubSheet = true
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    Text("AI Search")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.onSurface)
                    Spacer()
                    if model.status == .ready {
                        Circle().fill(Color.green).frame(width: 7, height: 7)
                    }
                }
                switch model.status {
                case .notDownloaded:
                    Text("Tap to enable offline scene & image search")
                        .font(.caption2)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                        .multilineTextAlignment(.leading)
                case .downloading:
                    ProgressView(value: model.progress)
                        .tint(VidplayerTheme.aiPeriwinkle)
                    Text("Downloading \(Int(model.progress * 100))%…")
                        .font(.caption2)
                        .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                case .ready:
                    if progress.isRunning {
                        ProgressView(value: progress.progressFraction)
                            .tint(VidplayerTheme.accentPeach)
                        Text("Indexing \(progress.indexedVideos)/\(progress.totalVideos)…")
                            .font(.caption2)
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    } else {
                        Text("\(progress.indexedVideos)/\(progress.totalVideos) indexed · \(progress.totalEmbeddings) vectors")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    }
                case .failed:
                    Text("Download failed — tap to retry")
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(VidplayerTheme.surface)
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(VidplayerTheme.aiPeriwinkle.opacity(0.24)))
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Detail Content

    private func detailContent(vm: LibraryViewModel) -> some View {
        VStack(spacing: 0) {
            topBar(vm: vm)
            Divider().overlay(VidplayerTheme.hairline)

            if !vm.videos.isEmpty {
                quickFilterBar(vm: vm)
            }

            if vm.hasActiveVisualFilter {
                activeVisualFilterBanner(vm: vm)
            }

            if !vm.searchHistory.isEmpty && (isSearchFocused || !vm.hasActiveSearch) {
                recentSearchesStrip(vm: vm)
            }

            if vm.videos.isEmpty && vm.sources.isEmpty {
                Spacer()
                ExpressiveEmptyCard(
                    systemImage: "film.stack",
                    title: "Welcome to Vidplayer",
                    message: "Add any folder, external drive, or SMB share. Play every format natively and search scenes, photos, and dialogue completely offline.",
                    primaryTitle: "Add Video Folder",
                    onPrimary: { container.addFolder() },
                    secondaryTitle: "Open AI Hub",
                    onSecondary: { container.showingAIHubSheet = true }
                )
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            Color.clear.frame(height: 1).id("library_top")

                            if !vm.hasActiveSearch && vm.viewMode == .history {
                                historyHeaderBar(vm: vm)
                            }

                            if vm.viewMode == .duplicates {
                                DuplicatesView(container: container)
                            } else if vm.viewMode == .folders && vm.selectedFolderPath == nil && !vm.hasActiveSearch {
                                foldersGrid(vm: vm)
                            } else if vm.viewMode == .playlists && vm.selectedPlaylistId == nil && !vm.hasActiveSearch {
                                playlistsGrid(vm: vm)
                            } else {
                                if let folder = vm.selectedFolderPath {
                                    breadcrumbHeader(title: folder) { vm.selectedFolderPath = nil }
                                } else if let pid = vm.selectedPlaylistId,
                                          let pl = vm.playlists.first(where: { $0.id == pid })
                                {
                                    breadcrumbHeader(title: pl.name) { vm.selectedPlaylistId = nil }
                                }

                                let items = vm.displayedVideos
                                if items.isEmpty {
                                    HStack {
                                        Spacer()
                                        if vm.viewMode == .history && !vm.hasActiveSearch && vm.historyFilter == .inProgress {
                                            ExpressiveEmptyCard(
                                                systemImage: "clock.arrow.circlepath",
                                                title: "No videos in progress",
                                                message: "All videos in your watch history are finished.",
                                                primaryTitle: "Show All History",
                                                onPrimary: { vm.historyFilter = .all }
                                            )
                                        } else {
                                            ExpressiveEmptyCard(
                                                systemImage: vm.hasActiveSearch
                                                    ? "sparkle.magnifyingglass"
                                                    : (vm.viewMode == .history ? "clock.arrow.circlepath" : "film"),
                                                title: vm.hasActiveSearch
                                                    ? "No matching scenes or titles"
                                                    : (vm.viewMode == .history ? "No watch history yet" : "No videos here yet"),
                                                message: vm.hasActiveSearch
                                                    ? "Try another phrase, drop a reference photo, or check AI Search indexing in AI Hub."
                                                    : (vm.viewMode == .history
                                                        ? "Videos you start or finish watching will appear here so you can jump right back in."
                                                        : "Add a folder or refresh your sources."),
                                                primaryTitle: vm.hasActiveSearch
                                                    ? "Clear Search"
                                                    : (vm.viewMode == .history ? "Browse All Videos" : "Add Folder"),
                                                onPrimary: {
                                                    if vm.hasActiveSearch {
                                                        vm.clearSearch(refocus: true)
                                                    } else if vm.viewMode == .history {
                                                        vm.setViewMode(.all)
                                                    } else {
                                                        container.addFolder()
                                                    }
                                                },
                                                secondaryTitle: (vm.viewMode == .history && !vm.hasActiveSearch && !vm.searchHistory.isEmpty)
                                                    ? "Clear Search History"
                                                    : nil,
                                                onSecondary: (vm.viewMode == .history && !vm.hasActiveSearch && !vm.searchHistory.isEmpty)
                                                    ? { pendingClearHistoryAction = .searchOnly }
                                                    : nil
                                            )
                                        }
                                        Spacer()
                                    }
                                    .padding(.top, 40)
                                } else {
                                    videosSection(items: items, vm: vm)
                                }
                            }
                        }
                        .padding(20)
                    }
                    .overlay(alignment: .bottom) {
                        if vm.isSelectionMode {
                            batchSelectionBar(vm: vm)
                                .padding(.bottom, 18)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if vm.displayedVideos.count > 12 {
                            Button {
                                withAnimation(.easeOut(duration: 0.25)) {
                                    proxy.scrollTo("library_top", anchor: .top)
                                }
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.callout.weight(.bold))
                                    .foregroundStyle(.black)
                                    .frame(width: 38, height: 38)
                                    .background(Circle().fill(VidplayerTheme.accentPeach))
                                    .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
                            }
                            .buttonStyle(.plain)
                            .padding(20)
                            .help("Scroll to top")
                        }
                    }
                }
            }
        }
        .background(VidplayerTheme.canvas)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(detailWidth - newWidth) > 1 {
                detailWidth = newWidth
            }
        }
    }

    private func topBar(vm: LibraryViewModel) -> some View {
        let showInlineLayout = detailWidth >= 860
        let showSortLabel = detailWidth >= 980
        let showSecondaryActions = detailWidth >= 740
        let showAIHubLabel = detailWidth >= 900

        return HStack(spacing: 10) {
            // Search Pill (flexible, never crushed)
            HStack(spacing: 8) {
                Image(systemName: vm.isVisualSearching ? "sparkles" : "magnifyingglass")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(vm.isVisualSearching ? VidplayerTheme.aiPeriwinkle : VidplayerTheme.onSurfaceVariant)

                TextField(
                    "Search titles, scenes, or quotes…",
                    text: Binding(
                        get: { vm.searchText },
                        set: { vm.updateSearchText($0) }
                    )
                )
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
                .foregroundStyle(VidplayerTheme.onSurface)

                if vm.isVisualSearching {
                    ProgressView().controlSize(.small)
                }

                if !vm.searchText.isEmpty {
                    Button {
                        newCollectionName = vm.searchText
                        showSaveCollectionSheet = true
                    } label: {
                        Image(systemName: "sparkle.magnifyingglass")
                            .font(.system(size: 13))
                            .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    }
                    .buttonStyle(.plain)
                    .help("Save as Smart Collection")

                    Button {
                        vm.clearSearch(refocus: true)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }

                Divider().frame(height: 14).overlay(VidplayerTheme.hairline)

                Button {
                    vm.pickAndSearchByImage()
                } label: {
                    Image(systemName: "photo.badge.magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                }
                .buttonStyle(.plain)
                .help("Search videos by image file (⌘⇧I)")

                Button {
                    container.pasteImageToSearch()
                } label: {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 13))
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
                .buttonStyle(.plain)
                .help("Paste image from clipboard to search (⌘⇧V)")
            }
            .padding(.horizontal, 11)
            .frame(height: 32)
            .frame(minWidth: 160, idealWidth: 340, maxWidth: 420)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(VidplayerTheme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isSearchFocused ? VidplayerTheme.accentPeach.opacity(0.65) : VidplayerTheme.hairline, lineWidth: 1)
                    )
            )

            Spacer(minLength: 10)

            // Right Controls — unified 32pt height, cohesive surface grammar, zero overflow
            HStack(spacing: 8) {
                // Layout Switcher (segmented pill when wide, compact dropdown when narrow)
                if showInlineLayout {
                    HStack(spacing: 2) {
                        ForEach(LibraryLayoutMode.allCases) { mode in
                            Button {
                                vm.setLayoutMode(mode)
                            } label: {
                                Image(systemName: mode.systemImage)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(vm.layoutMode == mode ? .black : VidplayerTheme.onSurfaceVariant)
                                    .frame(width: 26, height: 26)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(vm.layoutMode == mode ? VidplayerTheme.accentPeach : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(mode.label)
                        }
                    }
                    .padding(3)
                    .frame(height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(VidplayerTheme.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(VidplayerTheme.hairline, lineWidth: 1)
                            )
                    )
                } else {
                    Menu {
                        ForEach(LibraryLayoutMode.allCases) { mode in
                            Button {
                                vm.setLayoutMode(mode)
                            } label: {
                                Label(mode.label, systemImage: vm.layoutMode == mode ? "checkmark" : mode.systemImage)
                            }
                        }
                    } label: {
                        Image(systemName: vm.layoutMode.systemImage)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(VidplayerTheme.onSurface)
                            .frame(width: 32, height: 32)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(VidplayerTheme.surface)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(VidplayerTheme.hairline, lineWidth: 1)
                                    )
                            )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("View layout")
                }

                // Sort Menu
                Menu {
                    ForEach(SortField.allCases) { field in
                        Button {
                            vm.setSortField(field)
                        } label: {
                            HStack {
                                Text(field.label)
                                if vm.sortField == field {
                                    Image(systemName: vm.sortDirection == .ascending ? "chevron.up" : "chevron.down")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                        if showSortLabel {
                            Text(vm.sortField.label)
                                .font(.caption.weight(.medium))
                                .fixedSize()
                        }
                    }
                    .foregroundStyle(VidplayerTheme.onSurface)
                    .padding(.horizontal, showSortLabel ? 10 : 0)
                    .frame(minWidth: 32, minHeight: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(VidplayerTheme.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(VidplayerTheme.hairline, lineWidth: 1)
                            )
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Sort by \(vm.sortField.label)")

                // Unified Action Icon Pill (Link always visible; secondary actions fold into ⋯ on narrow widths)
                HStack(spacing: 2) {
                    if showSecondaryActions {
                        toolbarIconButton(
                            systemImage: vm.isSelectionMode ? "checkmark.circle.fill" : "checklist",
                            tint: vm.isSelectionMode ? VidplayerTheme.accentPeach : VidplayerTheme.onSurface,
                            isHighlighted: vm.isSelectionMode,
                            help: "Multi-select videos (⌘⇧A)"
                        ) {
                            vm.toggleSelectionMode()
                        }

                        toolbarIconButton(
                            systemImage: "arrow.clockwise",
                            tint: VidplayerTheme.onSurface,
                            rotationDegrees: vm.isSyncing ? 360 : 0,
                            help: "Refresh library (⌘R)"
                        ) {
                            Task { await vm.syncAllSources() }
                        }

                        toolbarIconButton(
                            systemImage: "globe",
                            tint: VidplayerTheme.onSurface,
                            help: "Open Network Stream or Media Server (⌘U)"
                        ) {
                            container.showingNetworkSheet = true
                        }

                        toolbarIconButton(
                            systemImage: "folder.badge.gearshape",
                            tint: VidplayerTheme.onSurface,
                            help: "Sources, Touch ID Vault & Duplicates (⌘⇧S)"
                        ) {
                            container.showingSourcesSheet = true
                        }

                        Divider()
                            .frame(height: 16)
                            .overlay(VidplayerTheme.hairline)
                            .padding(.horizontal, 2)
                    }

                    // Vidplayer Link (always directly reachable + live green status dot)
                    Button {
                        container.showingLinkSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "macbook.and.ipad")
                                .font(.system(size: 13, weight: .semibold))
                            if container.linkHost.state.isRunning {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 6, height: 6)
                            }
                        }
                        .foregroundStyle(container.linkHost.state.isRunning ? Color.green : VidplayerTheme.onSurface)
                        .padding(.horizontal, container.linkHost.state.isRunning ? 7 : 0)
                        .frame(minWidth: 28, minHeight: 26)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Vidplayer Link · Remote Host & Paired Devices (⌘L)")

                    if !showSecondaryActions {
                        Menu {
                            Button {
                                vm.toggleSelectionMode()
                            } label: {
                                Label(vm.isSelectionMode ? "Done Selecting" : "Multi-Select Videos", systemImage: vm.isSelectionMode ? "checkmark.circle.fill" : "checklist")
                            }
                            Button {
                                Task { await vm.syncAllSources() }
                            } label: {
                                Label("Refresh Library", systemImage: "arrow.clockwise")
                            }
                            Divider()
                            Button {
                                container.showingNetworkSheet = true
                            } label: {
                                Label("Network Stream / Server…", systemImage: "globe")
                            }
                            Button {
                                container.showingSourcesSheet = true
                            } label: {
                                Label("Sources, Vault & Duplicates…", systemImage: "folder.badge.gearshape")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(VidplayerTheme.onSurface)
                                .frame(width: 28, height: 26)
                                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("More Library Actions")
                    }
                }
                .padding(.horizontal, 3)
                .frame(height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(VidplayerTheme.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(VidplayerTheme.hairline, lineWidth: 1)
                        )
                )

                // AI Hub Pill (matches exact 32pt height)
                Button {
                    container.showingAIHubSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12, weight: .semibold))
                        if showAIHubLabel {
                            Text("AI Hub")
                                .font(.caption.weight(.semibold))
                                .fixedSize()
                        }
                    }
                    .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    .padding(.horizontal, showAIHubLabel ? 11 : 0)
                    .frame(minWidth: 32, minHeight: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(VidplayerTheme.aiPeriwinkleContainer)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(VidplayerTheme.aiPeriwinkle.opacity(0.32), lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .help("AI Hub · Visual Search & Voice Packs (⌘⇧K)")
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 22)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(VidplayerTheme.surfaceLow)
    }

    private func toolbarIconButton(
        systemImage: String,
        tint: Color,
        isHighlighted: Bool = false,
        rotationDegrees: Double = 0,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(tint)
                .rotationEffect(.degrees(rotationDegrees))
                .frame(width: 28, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHighlighted ? VidplayerTheme.accentPeach.opacity(0.16) : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func quickFilterBar(vm: LibraryViewModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(LibraryQuickFilter.allCases) { filter in
                    let active = vm.quickFilter == filter
                    Button {
                        vm.quickFilter = filter
                    } label: {
                        Text(filter.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(active ? .black : VidplayerTheme.onSurfaceVariant)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(active ? VidplayerTheme.accentPeach : VidplayerTheme.surface))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
        }
        .background(VidplayerTheme.surfaceLow.opacity(0.6))
    }

    private func activeVisualFilterBanner(vm: LibraryViewModel) -> some View {
        HStack(spacing: 12) {
            if let path = vm.activeImageSearchPath {
                VideoThumbnailImage(path: path)
                    .frame(width: 48, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Visual Image Search")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    Text(vm.activeImageSearchLabel ?? "Photo query")
                        .font(.caption2)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
            } else if let similar = vm.activeSimilarVideo {
                VideoThumbnailImage(path: similar.thumbnailPath)
                    .frame(width: 48, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Similar Scenes to")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    Text(similar.title)
                        .font(.caption2)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                        .lineLimit(1)
                }
            } else if let col = vm.activeSmartCollection {
                Image(systemName: "sparkles")
                    .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Smart Collection: \(col.name)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                    Text("Query: “\(col.queryText)”")
                        .font(.caption2)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
            }
            Spacer()
            Button("Clear") {
                vm.clearSearch(refocus: false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(VidplayerTheme.aiPeriwinkleContainer.opacity(0.35))
    }

    private func recentSearchesStrip(vm: LibraryViewModel) -> some View {
        HStack(spacing: 8) {
            Text("Recent")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(vm.searchHistory.prefix(10)) { entry in
                        HStack(spacing: 6) {
                            Button {
                                vm.replaySearchHistory(entry)
                            } label: {
                                HStack(spacing: 5) {
                                    if entry.kind != .text, let path = entry.imagePath {
                                        VideoThumbnailImage(path: path)
                                            .frame(width: 22, height: 16)
                                            .clipShape(RoundedRectangle(cornerRadius: 4))
                                    } else {
                                        Image(systemName: entry.kind == .text ? "clock.arrow.circlepath" : "photo")
                                            .font(.caption2)
                                            .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                                    }
                                    Text(entry.label)
                                        .font(.caption)
                                        .foregroundStyle(VidplayerTheme.onSurface)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                vm.removeSearchHistory(entry)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(VidplayerTheme.surface))
                        .overlay(Capsule().strokeBorder(VidplayerTheme.hairline))
                    }
                }
            }
            Button("Clear") {
                vm.clearSearchHistory()
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(VidplayerTheme.accentPeach)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(VidplayerTheme.surfaceLow.opacity(0.7))
    }

    // MARK: - History Header

    private func historyHeaderBar(vm: LibraryViewModel) -> some View {
        let hasWatch = vm.hasAnyWatchHistory
        let hasSearch = !vm.searchHistory.isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Watch History")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(VidplayerTheme.onSurface)

                Text("\(vm.displayedVideos.count)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(VidplayerTheme.surfaceHigh))

                Spacer()

                if hasWatch || hasSearch {
                    Menu {
                        Button("Clear Watch History", systemImage: "clock.arrow.circlepath") {
                            pendingClearHistoryAction = .watchOnly
                        }
                        .disabled(!hasWatch)

                        Button("Clear Search History", systemImage: "magnifyingglass") {
                            pendingClearHistoryAction = .searchOnly
                        }
                        .disabled(!hasSearch)

                        if hasWatch && hasSearch {
                            Divider()
                            Button("Clear All History", systemImage: "trash", role: .destructive) {
                                pendingClearHistoryAction = .all
                            }
                        }
                    } label: {
                        Label("Clear History", systemImage: "trash")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(VidplayerTheme.onSurface)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(VidplayerTheme.surfaceHigh))
                            .overlay(Capsule().strokeBorder(VidplayerTheme.hairline))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            HStack(spacing: 8) {
                ForEach(HistoryFilter.allCases) { filter in
                    let isSelected = vm.historyFilter == filter
                    let label: String = switch filter {
                    case .all:
                        "All"
                    case .inProgress:
                        vm.inProgressHistoryCount > 0 ? "In Progress (\(vm.inProgressHistoryCount))" : "In Progress"
                    }
                    Button {
                        vm.historyFilter = filter
                    } label: {
                        Text(label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isSelected ? .black : VidplayerTheme.onSurfaceVariant)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(
                                Capsule().fill(isSelected ? VidplayerTheme.accentPeach : VidplayerTheme.surfaceHigh)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Folders & Playlists

    private func foldersGrid(vm: LibraryViewModel) -> some View {
        let columns = [GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 16)]
        return LazyVGrid(columns: columns, spacing: 16) {
            ForEach(vm.folders) { folder in
                Button {
                    vm.selectedFolderPath = folder.path
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        ZStack(alignment: .bottomTrailing) {
                            VideoThumbnailImage(path: folder.previewThumbnailPath, fallbackHue: VideoFormatting.hue(for: folder.path))
                                .frame(height: 132)
                                .frame(maxWidth: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            Label("\(folder.videoCount)", systemImage: "folder.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VidplayerTheme.onSurface)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(.black.opacity(0.72)))
                                .padding(8)
                        }
                        Text(folder.name)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(VidplayerTheme.onSurface)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func playlistsGrid(vm: LibraryViewModel) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Playlists")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(VidplayerTheme.onSurface)
                Spacer()
                Button {
                    pendingPlaylistVideoId = nil
                    showNewPlaylistAlert = true
                } label: {
                    Label("New Playlist", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(VidplayerTheme.accentPeach)
                .foregroundStyle(.black)
            }

            if vm.playlists.isEmpty {
                ExpressiveEmptyCard(
                    systemImage: "text.badge.star",
                    title: "No playlists yet",
                    message: "Create a custom playlist or right-click any video to add it.",
                    primaryTitle: "New Playlist",
                    onPrimary: { showNewPlaylistAlert = true }
                )
            } else {
                let columns = [GridItem(.adaptive(minimum: 220, maximum: 280), spacing: 16)]
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(vm.playlists) { pl in
                        Button {
                            vm.selectedPlaylistId = pl.id
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "text.badge.star")
                                    .font(.title2)
                                    .foregroundStyle(VidplayerTheme.accentPeach)
                                    .frame(width: 44, height: 44)
                                    .background(RoundedRectangle(cornerRadius: 12).fill(VidplayerTheme.surfaceHigh))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pl.name)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(VidplayerTheme.onSurface)
                                        .lineLimit(1)
                                    Text("\(pl.videoIds.count) video\(pl.videoIds.count == 1 ? "" : "s")")
                                        .font(.caption)
                                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                }
                                Spacer()
                            }
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 16).fill(VidplayerTheme.surfaceLow))
                            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(VidplayerTheme.hairline))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Delete Playlist", role: .destructive) { vm.deletePlaylist(pl) }
                        }
                    }
                }
            }
        }
    }

    private func breadcrumbHeader(title: String, onBack: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                Label("Back", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(VidplayerTheme.onSurface)
            Spacer()
        }
    }

    private func batchSelectionBar(vm: LibraryViewModel) -> some View {
        HStack(spacing: 12) {
            Text("\(vm.selectedVideoIds.count) selected")
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(VidplayerTheme.onSurface)

            Button("Select All") { vm.selectAllDisplayed() }
                .buttonStyle(.bordered)
                .controlSize(.small)

            Button { vm.batchToggleFavorite() } label: {
                Label("Favorite", systemImage: "heart")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.selectedVideoIds.isEmpty)

            Menu {
                ForEach(vm.playlists) { pl in
                    Button(pl.name) { vm.batchAddToPlaylist(pl) }
                }
            } label: {
                Label("Playlist", systemImage: "text.badge.plus")
            }
            .menuStyle(.borderlessButton)
            .disabled(vm.selectedVideoIds.isEmpty || vm.playlists.isEmpty)

            Button("Reveal") {
                let urls = vm.videos.filter { vm.selectedVideoIds.contains($0.id) }.compactMap(\.url)
                if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.selectedVideoIds.isEmpty)

            Button("Trash", role: .destructive) {
                vm.pendingTrashVideos = vm.videos.filter { vm.selectedVideoIds.contains($0.id) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(vm.selectedVideoIds.isEmpty)

            Button("Done") { vm.toggleSelectionMode() }
                .buttonStyle(.borderedProminent)
                .tint(VidplayerTheme.accentPeach)
                .foregroundStyle(.black)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            Capsule(style: .continuous)
                .fill(VidplayerTheme.surfaceHigh.opacity(0.96))
                .overlay(Capsule().strokeBorder(VidplayerTheme.hairline))
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 4)
    }

    // MARK: - Videos Grid / List / Detailed

    @ViewBuilder
    private func videosSection(items: [VideoItem], vm: LibraryViewModel) -> some View {
        switch vm.layoutMode {
        case .grid:
            let columns = [GridItem(.adaptive(minimum: 250, maximum: 320), spacing: 18)]
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(items) { video in
                    VideoGridCard(
                        video: video,
                        progress: vm.progressMap[video.id],
                        hit: vm.visualHitsByVideoId[video.id],
                        isSelectionMode: vm.isSelectionMode,
                        isSelected: vm.selectedVideoIds.contains(video.id),
                        hoverPreview: container.hoverPreview,
                        onOpen: { startMs in
                            if vm.isSelectionMode {
                                vm.toggleSelect(videoId: video.id)
                            } else {
                                container.openVideo(video, queue: items, startPositionMs: startMs)
                            }
                        },
                        menuContent: {
                            videoContextMenu(video: video, queue: items, vm: vm)
                        }
                    )
                    .onAppear { vm.ensureThumbnailIfNeeded(for: video) }
                    .contextMenu { videoContextMenu(video: video, queue: items, vm: vm) }
                }
            }
        case .list, .detailedList:
            LazyVStack(spacing: 8) {
                ForEach(items) { video in
                    VideoListRow(
                        video: video,
                        progress: vm.progressMap[video.id],
                        hit: vm.visualHitsByVideoId[video.id],
                        isSelectionMode: vm.isSelectionMode,
                        isSelected: vm.selectedVideoIds.contains(video.id),
                        detailed: vm.layoutMode == .detailedList,
                        onOpen: { startMs in
                            if vm.isSelectionMode {
                                vm.toggleSelect(videoId: video.id)
                            } else {
                                container.openVideo(video, queue: items, startPositionMs: startMs)
                            }
                        },
                        menuContent: {
                            videoContextMenu(video: video, queue: items, vm: vm)
                        }
                    )
                    .onAppear { vm.ensureThumbnailIfNeeded(for: video) }
                    .contextMenu { videoContextMenu(video: video, queue: items, vm: vm) }
                }
            }
        }
    }

    @ViewBuilder
    private func videoContextMenu(video: VideoItem, queue: [VideoItem], vm: LibraryViewModel) -> some View {
        let hit = vm.visualHitsByVideoId[video.id]
        Button("Play") {
            container.openVideo(video, queue: queue, startPositionMs: hit?.hasTimestamp == true ? hit?.matchedTimestampMs : nil)
        }
        Button("Play from Beginning") {
            container.openVideo(video, queue: queue, startPositionMs: 0)
        }
        Button("Open in New Window") {
            openWindow(id: "standalone-player", value: video.urlString)
        }
        Button("Quick Look Preview") {
            vm.quickLookVideo = video
        }
        Divider()
        Button("Find Similar Videos") {
            Task { await vm.searchSimilarToVideo(video) }
        }
        Button(video.isFavorite ? "Remove from Favorites" : "Add to Favorites") {
            vm.toggleFavorite(video)
        }
        Menu("Add to Playlist") {
            ForEach(vm.playlists) { pl in
                Button(pl.name) { vm.addVideo(video, toPlaylist: pl) }
            }
            Divider()
            Button("New Playlist…") {
                pendingPlaylistVideoId = video.id
                showNewPlaylistAlert = true
            }
        }
        Divider()
        Button("Inspect Video Info") { vm.inspectorVideo = video }
        Button("Reveal in Finder") {
            if let url = video.url {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
        Divider()
        Button("Move to Trash", role: .destructive) {
            vm.pendingTrashVideos = [video]
        }
    }
}

// MARK: - Grid Card with Live Hover Preview

private struct CardHoverPreviewOverlay: View {
    let videoId: String
    let hoverPreview: HoverPreviewController

    @State private var initialHoverX: CGFloat?
    @State private var scrubUnlocked = false

    var body: some View {
        if hoverPreview.activeVideoId == videoId {
            GeometryReader { geo in
                AVPlayerSurfaceView(player: hoverPreview.player, resizeMode: .fill)
                    .allowsHitTesting(false)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case let .active(loc):
                            guard geo.size.width > 10 else { return }
                            if !scrubUnlocked {
                                if let anchor = initialHoverX {
                                    if abs(loc.x - anchor) >= 14 {
                                        scrubUnlocked = true
                                        hoverPreview.scrubPreview(fraction: Double(loc.x / geo.size.width))
                                    }
                                } else {
                                    initialHoverX = loc.x
                                }
                            } else {
                                hoverPreview.scrubPreview(fraction: Double(loc.x / geo.size.width))
                            }
                        case .ended:
                            initialHoverX = nil
                            scrubUnlocked = false
                        }
                    }
                    .onDisappear {
                        initialHoverX = nil
                        scrubUnlocked = false
                    }
            }
        }
    }
}

private struct VideoGridCard<MenuContent: View>: View {
    let video: VideoItem
    let progress: PlaybackProgress?
    let hit: VisualSearchHit?
    let isSelectionMode: Bool
    let isSelected: Bool
    let hoverPreview: HoverPreviewController
    let onOpen: (Int64?) -> Void
    @ViewBuilder let menuContent: () -> MenuContent

    @State private var isHovered = false
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                onOpen(hit?.hasTimestamp == true ? hit?.matchedTimestampMs : nil)
            } label: {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        VideoThumbnailImage(
                            path: video.thumbnailPath,
                            fallbackHue: VideoFormatting.hue(for: video.id),
                            maxPixelSize: 520
                        )
                    }
                    .overlay {
                        CardHoverPreviewOverlay(videoId: video.id, hoverPreview: hoverPreview)
                    }
                    .clipped()
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 4) {
                            if let hit {
                                VisualMatchPill(hit: hit)
                            } else if progress?.isWatched == true {
                                Label("Watched", systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(.black.opacity(0.76)))
                            }
                        }
                        .padding(8)
                    }
                    .overlay(alignment: .topTrailing) {
                        HStack(spacing: 4) {
                            if isSelectionMode {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? VidplayerTheme.accentPeach : .white)
                                    .shadow(radius: 3)
                            } else {
                                if video.isHDR {
                                    badgePill("HDR", color: VidplayerTheme.aiPeriwinkle)
                                }
                                if let res = video.resolutionBadge {
                                    badgePill(res, color: .white)
                                }
                                if video.prefersMpvBackend {
                                    badgePill("MPV", color: VidplayerTheme.accentPeach)
                                }
                            }
                        }
                        .padding(8)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if video.durationMs > 0 {
                            Text(VideoFormatting.duration(video.durationMs))
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(.black.opacity(0.75)))
                                .padding(8)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let p = progress, p.progressFraction > 0.01 {
                            ZStack(alignment: .leading) {
                                Rectangle().fill(Color.black.opacity(0.45))
                                Rectangle()
                                    .fill(VidplayerTheme.accentPeach)
                                    .scaleEffect(x: p.progressFraction, y: 1, anchor: .leading)
                            }
                            .frame(height: 3)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(isHovered ? VidplayerTheme.accentPeach.opacity(0.7) : VidplayerTheme.hairline, lineWidth: isHovered ? 1.5 : 1)
                    )
            }
            .buttonStyle(.plain)

            HStack(alignment: .top, spacing: 6) {
                Button {
                    onOpen(hit?.hasTimestamp == true ? hit?.matchedTimestampMs : nil)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(video.title)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(VidplayerTheme.onSurface)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 6) {
                            Text(VideoFormatting.bytes(video.sizeBytes))
                            Text("·")
                            Text(video.videoCodec ?? video.fileExtension.uppercased())
                            if video.isFavorite {
                                Image(systemName: "heart.fill")
                                    .foregroundStyle(VidplayerTheme.accentPeach)
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    }
                }
                .buttonStyle(.plain)

                if !isSelectionMode {
                    Menu {
                        menuContent()
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Video options")
                }
            }
        }
        .onHover { hovering in
            isHovered = hovering
            hoverTask?.cancel()
            if hovering && !video.prefersMpvBackend {
                let startMs: Int64? = if let hit, hit.hasTimestamp, hit.matchedTimestampMs > 0 {
                    hit.matchedTimestampMs
                } else {
                    nil
                }
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(550))
                    if !Task.isCancelled {
                        hoverPreview.startPreview(video: video, startPositionMs: startMs)
                    }
                }
            } else if hoverPreview.activeVideoId == video.id {
                hoverPreview.stopPreview()
            }
        }
    }
    private func badgePill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Capsule().fill(.black.opacity(0.76)))
    }
}

private struct VideoListRow<MenuContent: View>: View {
    let video: VideoItem
    let progress: PlaybackProgress?
    let hit: VisualSearchHit?
    let isSelectionMode: Bool
    let isSelected: Bool
    let detailed: Bool
    let onOpen: (Int64?) -> Void
    @ViewBuilder let menuContent: () -> MenuContent

    var body: some View {
        HStack(spacing: 14) {
            Button {
                onOpen(hit?.hasTimestamp == true ? hit?.matchedTimestampMs : nil)
            } label: {
                HStack(spacing: 14) {
                    if isSelectionMode {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? VidplayerTheme.accentPeach : VidplayerTheme.onSurfaceVariant)
                    }
                    VideoThumbnailImage(
                        path: video.thumbnailPath,
                        fallbackHue: VideoFormatting.hue(for: video.id),
                        maxPixelSize: detailed ? 320 : 220
                    )
                        .frame(width: detailed ? 148 : 96, height: detailed ? 84 : 54)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(video.title)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(VidplayerTheme.onSurface)
                                .lineLimit(1)
                            if let hit {
                                VisualMatchPill(hit: hit)
                            }
                        }
                        HStack(spacing: 8) {
                            if video.durationMs > 0 {
                                Text(VideoFormatting.duration(video.durationMs))
                            }
                            Text(VideoFormatting.bytes(video.sizeBytes))
                            if let res = video.resolutionBadge {
                                Text(res).foregroundStyle(VidplayerTheme.accentPeach)
                            }
                            if video.isHDR {
                                Text("HDR").foregroundStyle(VidplayerTheme.aiPeriwinkle)
                            }
                            Text(video.videoCodec ?? video.fileExtension.uppercased())
                            if detailed && !video.relativePath.isEmpty {
                                Text("· \(video.relativePath)")
                                    .lineLimit(1)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)

                        if detailed, let p = progress, p.progressFraction > 0.01 {
                            ProgressView(value: p.progressFraction)
                                .tint(VidplayerTheme.accentPeach)
                                .frame(maxWidth: 220)
                        }
                    }
                    Spacer()
                    if video.isFavorite {
                        Image(systemName: "heart.fill")
                            .foregroundStyle(VidplayerTheme.accentPeach)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !isSelectionMode {
                Menu {
                    menuContent()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Video options")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(VidplayerTheme.surfaceLow))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(VidplayerTheme.hairline))
    }
}

public struct VideoThumbnailImage: View {
    public let path: String?
    public var fallbackHue: Double = 0.08
    public var maxPixelSize: Int = 480

    @State private var asyncImage: CGImage?
    @State private var loadedKey: String?

    public init(path: String?, fallbackHue: Double = 0.08, maxPixelSize: Int = 480) {
        self.path = path
        self.fallbackHue = fallbackHue
        self.maxPixelSize = maxPixelSize
    }

    public var body: some View {
        let cacheKey = path.map { "\($0)#\(maxPixelSize)" }
        let displayImage: CGImage? = {
            guard let cacheKey else { return nil }
            if let hit = ThumbnailImageCache.shared.cachedImage(forKey: cacheKey) {
                return hit
            }
            return loadedKey == cacheKey ? asyncImage : nil
        }()

        Group {
            if let displayImage {
                Image(decorative: displayImage, scale: 1.0)
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(
                    colors: [
                        Color(hue: fallbackHue, saturation: 0.35, brightness: 0.24),
                        VidplayerTheme.surfaceHigh,
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay {
                    Image(systemName: "film")
                        .font(.title2)
                        .foregroundStyle(Color.white.opacity(0.28))
                }
            }
        }
        .task(id: cacheKey) {
            guard let path, let cacheKey else { return }
            if ThumbnailImageCache.shared.cachedImage(forKey: cacheKey) != nil { return }
            let decoded = await ThumbnailImageCache.shared.loadImage(
                forPath: path,
                key: cacheKey,
                maxPixelSize: maxPixelSize
            )
            if !Task.isCancelled, let decoded {
                loadedKey = cacheKey
                asyncImage = decoded
            }
        }
    }
}

private final class ThumbnailImageCache: @unchecked Sendable {
    static let shared = ThumbnailImageCache()
    private let cache = NSCache<NSString, CGImage>()
    private let lock = NSLock()
    private var inFlight: [String: Task<CGImage?, Never>] = [:]

    private init() {
        cache.countLimit = 600
        cache.totalCostLimit = 180 * 1024 * 1024
    }

    func cachedImage(forKey key: String) -> CGImage? {
        cache.object(forKey: key as NSString)
    }

    func loadImage(forPath path: String, key: String, maxPixelSize: Int) async -> CGImage? {
        if let hit = cache.object(forKey: key as NSString) {
            return hit
        }

        let task: Task<CGImage?, Never> = lock.withLock {
            if let existing = inFlight[key] {
                return existing
            }
            let created = Task.detached(priority: .userInitiated) { [cache] () -> CGImage? in
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
                ]
                let source: CGImageSource?
                if path.hasPrefix("http://") || path.hasPrefix("https://"), let remoteURL = URL(string: path) {
                    var req = URLRequest(url: remoteURL)
                    req.timeoutInterval = 8
                    guard let (data, resp) = try? await URLSession.shared.data(for: req),
                          let http = resp as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode)
                    else { return nil }
                    source = CGImageSourceCreateWithData(data as CFData, nil)
                } else {
                    let url = URL(fileURLWithPath: path)
                    source = CGImageSourceCreateWithURL(url as CFURL, nil)
                }
                guard let source,
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                else {
                    return nil
                }
                let cost = cg.bytesPerRow * cg.height
                cache.setObject(cg, forKey: key as NSString, cost: cost)
                return cg
            }
            inFlight[key] = created
            return created
        }

        let result = await task.value
        _ = lock.withLock {
            inFlight.removeValue(forKey: key)
        }
        return result
    }
}

private struct VideoInspectorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    let video: VideoItem
    let container: AppContainer

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Video Inspector")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(VidplayerTheme.onSurface)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            VideoThumbnailImage(path: video.thumbnailPath, fallbackHue: VideoFormatting.hue(for: video.id))
                .frame(height: 180)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 14))

            Text(video.title)
                .font(.headline)
                .foregroundStyle(VidplayerTheme.onSurface)

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                infoRow("File", video.fileName)
                infoRow("Format", "\(video.fileExtension.uppercased()) (\(video.prefersMpvBackend ? "libmpv / MoltenVK" : "AVFoundation HDR"))")
                infoRow("Duration", video.durationMs > 0 ? VideoFormatting.duration(video.durationMs) : "Unknown")
                infoRow("Size", VideoFormatting.bytes(video.sizeBytes))
                infoRow("Path", video.url?.path ?? video.relativePath)
            }

            Spacer()

            HStack {
                Button("Reveal in Finder") {
                    if let url = video.url {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                .buttonStyle(.bordered)

                Button("Find Similar") {
                    dismiss()
                    Task { await container.libraryVM.searchSimilarToVideo(video) }
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("New Window") {
                    dismiss()
                    openWindow(id: "standalone-player", value: video.urlString)
                }
                .buttonStyle(.bordered)

                Button("Play Video") {
                    dismiss()
                    container.openVideo(video, queue: container.libraryVM.displayedVideos)
                }
                .buttonStyle(.borderedProminent)
                .tint(VidplayerTheme.accentPeach)
                .foregroundStyle(.black)
            }
        }
        .padding(20)
        .frame(width: 480, height: 470)
        .background(VidplayerTheme.canvas)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            Text(value)
                .font(.caption)
                .foregroundStyle(VidplayerTheme.onSurface)
                .textSelection(.enabled)
                .lineLimit(2)
        }
    }
}

private struct QuickLookPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let video: VideoItem
    let container: AppContainer
    @State private var previewPlayer = AVPlayer()

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(video.title)
                    .font(.headline)
                    .foregroundStyle(VidplayerTheme.onSurface)
                    .lineLimit(1)
                Spacer()
                Button("Open in Player") {
                    dismiss()
                    container.openVideo(video, queue: container.libraryVM.displayedVideos)
                }
                .buttonStyle(.borderedProminent)
                .tint(VidplayerTheme.accentPeach)
                .foregroundStyle(.black)
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            AVPlayerSurfaceView(player: previewPlayer, resizeMode: .fit)
                .frame(height: 360)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .background(Color.black)
        }
        .padding(16)
        .frame(width: 680, height: 430)
        .background(VidplayerTheme.canvas)
        .onAppear {
            if let url = video.url {
                previewPlayer.replaceCurrentItem(with: AVPlayerItem(url: url))
                previewPlayer.play()
            }
        }
        .onDisappear {
            previewPlayer.pause()
            previewPlayer.replaceCurrentItem(with: nil)
        }
    }
}

public struct StandalonePlayerWindowView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    public let container: AppContainer
    public let urlString: String
    @State private var playerVM: PlayerViewModel?

    public init(container: AppContainer, urlString: String) {
        self.container = container
        self.urlString = urlString
    }

    public var body: some View {
        let fallbackTitle = URL(string: urlString)?.deletingPathExtension().lastPathComponent ?? "Vidplayer Window"
        ZStack {
            Color.black.ignoresSafeArea()
            if let vm = playerVM {
                CinemaPlayerView(
                    container: container,
                    playerVM: vm,
                    isStandaloneWindow: true,
                    onClose: {
                        vm.close()
                        dismiss()
                    }
                )
            } else {
                ProgressView()
                    .controlSize(.large)
                    .tint(VidplayerTheme.accentPeach)
            }
        }
        .preferredColorScheme(.dark)
        .navigationTitle(playerVM?.currentVideo?.title ?? fallbackTitle)
        .frame(minWidth: 560, minHeight: 340)
        .task(id: urlString) {
            let vm: PlayerViewModel
            if let existing = playerVM {
                vm = existing
            } else {
                let created = container.makeStandalonePlayerViewModel()
                created.onRequestClose = {
                    created.close()
                    dismiss()
                }
                created.onToast = { message in
                    container.showToast(message)
                }
                created.onRequestFindSimilar = { video, frameImage in
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                    if container.isPlayerPresented {
                        container.closePlayer()
                    }
                    Task {
                        if let frameImage {
                            await container.libraryVM.searchByCGImage(frameImage, label: "Scene from \(video.title)")
                        } else {
                            await container.libraryVM.searchSimilarToVideo(video)
                        }
                    }
                }
                playerVM = created
                vm = created
            }

            let resolvedItem: VideoItem? =
                container.libraryVM.videos.first(where: { $0.urlString == urlString })
                ?? URL(string: urlString).map { url in
                    VideoItem(
                        id: "win_\(urlString.hashValue)",
                        sourceId: "window",
                        fileName: url.lastPathComponent,
                        title: fallbackTitle,
                        urlString: urlString,
                        fileExtension: url.pathExtension.lowercased()
                    )
                }

            if let item = resolvedItem {
                let queue = container.libraryVM.displayedVideos.contains(where: { $0.id == item.id })
                    ? container.libraryVM.displayedVideos
                    : [item]
                await vm.open(
                    video: item,
                    queue: queue,
                    explicitStartMs: nil,
                    lockedSourceIds: container.libraryVM.lockedSourceIds
                )
            }
        }
        .onDisappear {
            playerVM?.close()
            Task {
                await container.libraryVM.reloadProgressAndVideos()
            }
        }
    }
}
