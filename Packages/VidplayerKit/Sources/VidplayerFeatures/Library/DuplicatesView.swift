import AppKit
import SwiftUI
import VidplayerDesignSystem
import VidplayerModels

public struct DuplicatesView: View {
    public let container: AppContainer

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        let vm = container.libraryVM
        VStack(alignment: .leading, spacing: 18) {
            headerCard(vm: vm)

            if !vm.duplicateGroups.isEmpty {
                filterAndActionBar(vm: vm)
            }

            if vm.isScanningDuplicates && vm.duplicateGroups.isEmpty {
                VStack(spacing: 12) {
                    ProgressView(value: vm.duplicateScanProgress.fraction)
                        .tint(VidplayerTheme.aiPeriwinkle)
                        .frame(maxWidth: 360)
                    Text(vm.duplicateScanProgress.stageLabel)
                        .font(.callout)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 60)
            } else if vm.filteredDuplicateGroups.isEmpty {
                HStack {
                    Spacer()
                    ExpressiveEmptyCard(
                        systemImage: "checkmark.seal.fill",
                        title: vm.duplicateGroups.isEmpty ? "No duplicates scanned yet" : "No matches in this filter",
                        message: vm.duplicateGroups.isEmpty
                            ? "Run a 3-tier scan: exact SHA-256 byte copies, re-encode/resolution variants (dHash + AI), and shorter trimmed clips."
                            : "Switch filter pills above to inspect other duplicate categories.",
                        primaryTitle: "Scan for Duplicates",
                        onPrimary: { vm.scanDuplicates() }
                    )
                    Spacer()
                }
                .padding(.top, 30)
            } else {
                LazyVStack(spacing: 14) {
                    ForEach(vm.filteredDuplicateGroups) { group in
                        duplicateGroupCard(group: group, vm: vm)
                    }
                }
            }
        }
    }

    private func headerCard(vm: LibraryViewModel) -> some View {
        HStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(VidplayerTheme.aiPeriwinkleContainer)
                    .frame(width: 52, height: 52)
                Image(systemName: "square.on.square.dashed")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(VidplayerTheme.aiPeriwinkle)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Duplicate Finder")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(VidplayerTheme.onSurface)
                if vm.duplicateGroups.isEmpty {
                    Text("3-tier detection: Exact SHA-256 · Visual dHash + AI Re-encodes · Trimmed Clips")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                } else {
                    Text("\(vm.duplicateGroups.count) group\(vm.duplicateGroups.count == 1 ? "" : "s") · \(VideoFormatting.bytes(vm.totalReclaimableBytes)) reclaimable")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.accentPeach)
                }
            }

            Spacer()

            if vm.isScanningDuplicates {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(vm.duplicateScanProgress.stageLabel)
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
            }

            Button {
                vm.scanDuplicates()
            } label: {
                Label(vm.duplicateGroups.isEmpty ? "Scan Library" : "Rescan", systemImage: "sparkles")
            }
            .buttonStyle(.borderedProminent)
            .tint(VidplayerTheme.accentPeach)
            .foregroundStyle(.black)
            .disabled(vm.isScanningDuplicates)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(VidplayerTheme.surfaceLow)
                .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(VidplayerTheme.hairline))
        )
    }

    private func filterAndActionBar(vm: LibraryViewModel) -> some View {
        HStack(spacing: 8) {
            filterPill(label: "All (\(vm.duplicateGroups.count))", active: vm.duplicateFilterKind == nil) {
                vm.duplicateFilterKind = nil
            }
            ForEach(DuplicateMatchKind.allCases) { kind in
                let count = vm.duplicateGroups.filter { $0.kind == kind }.count
                if count > 0 {
                    filterPill(label: "\(kind.rawValue) (\(count))", active: vm.duplicateFilterKind == kind) {
                        vm.duplicateFilterKind = kind
                    }
                }
            }

            Spacer()

            Button("Select Exact Copies") {
                vm.selectAllExactDuplicates()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if !vm.selectedDuplicateIds.isEmpty {
                Button(role: .destructive) {
                    vm.requestTrashSelectedDuplicates()
                } label: {
                    Label(
                        "Trash \(vm.selectedDuplicateIds.count) (\(VideoFormatting.bytes(vm.selectedDuplicatesBytes)))",
                        systemImage: "trash"
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
            }
        }
    }

    private func filterPill(label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? .black : VidplayerTheme.onSurfaceVariant)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(Capsule().fill(active ? VidplayerTheme.accentPeach : VidplayerTheme.surface))
        }
        .buttonStyle(.plain)
    }

    private func duplicateGroupCard(group: DuplicateGroup, vm: LibraryViewModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                kindBadge(group.kind)
                Text("\(Int((group.similarity * 100).rounded()))% match")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                Spacer()
                Text("Reclaim \(VideoFormatting.bytes(group.reclaimableBytes))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(VidplayerTheme.accentPeach)
            }

            ForEach(group.videos) { video in
                let isKeeper = video.id == group.recommendedKeeperId
                let isSelectedForTrash = vm.selectedDuplicateIds.contains(video.id)

                HStack(spacing: 12) {
                    Button {
                        vm.toggleDuplicateSelection(video.id)
                    } label: {
                        Image(systemName: isSelectedForTrash ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelectedForTrash ? .red : VidplayerTheme.onSurfaceVariant)
                    }
                    .buttonStyle(.plain)
                    .help(isSelectedForTrash ? "Unmark for Trash" : "Mark for Trash")

                    VideoThumbnailImage(path: video.thumbnailPath, fallbackHue: VideoFormatting.hue(for: video.id))
                        .frame(width: 112, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .onTapGesture {
                            container.openVideo(video, queue: group.videos)
                        }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(video.title)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(VidplayerTheme.onSurface)
                                .lineLimit(1)
                            if isKeeper {
                                Text("Keep · Best Quality")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.green.opacity(0.16)))
                            }
                        }

                        HStack(spacing: 6) {
                            if let res = video.resolutionBadge {
                                Text(res).foregroundStyle(VidplayerTheme.accentPeach)
                            }
                            if video.isHDR {
                                Text("HDR").foregroundStyle(VidplayerTheme.aiPeriwinkle)
                            }
                            Text(video.videoCodec ?? video.fileExtension.uppercased())
                            Text("·")
                            Text(VideoFormatting.bytes(video.sizeBytes))
                            if video.durationMs > 0 {
                                Text("·")
                                Text(VideoFormatting.duration(video.durationMs))
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)

                        Text(video.url?.path ?? video.relativePath)
                            .font(.caption2)
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant.opacity(0.8))
                            .lineLimit(1)
                    }

                    Spacer()

                    Button {
                        container.openVideo(video, queue: group.videos)
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Play to verify")

                    Button {
                        if let url = video.url {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Reveal in Finder")
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(isSelectedForTrash ? Color.red.opacity(0.08) : VidplayerTheme.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(isKeeper ? Color.green.opacity(0.32) : (isSelectedForTrash ? Color.red.opacity(0.4) : VidplayerTheme.hairline))
                )
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(VidplayerTheme.surfaceLow)
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(VidplayerTheme.hairline))
        )
    }

    private func kindBadge(_ kind: DuplicateMatchKind) -> some View {
        let (icon, color): (String, Color) = switch kind {
        case .exactHash: ("equal.circle.fill", Color.green)
        case .reencode: ("sparkles.rectangle.stack", VidplayerTheme.aiPeriwinkle)
        case .trimmedClip: ("scissors", VidplayerTheme.accentPeach)
        }
        return Label(kind.rawValue, systemImage: icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.16)))
    }
}
