import SwiftUI
import VidplayerDesignSystem
import VidplayerModels

public struct NetworkStreamSheetView: View {
    @Environment(\.dismiss) private var dismiss
    public let container: AppContainer

    @State private var selectedTab = 0
    @State private var streamURL = ""
    @State private var streamTitle = ""

    @State private var serverKind: RemoteMediaServer.Kind = .jellyfin
    @State private var serverName = ""
    @State private var serverBaseURL = ""
    @State private var serverToken = ""

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        let vm = container.libraryVM
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Network Streams & Media Servers")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.onSurface)
                    Text("Stream HTTP/HLS/M3U8/RTSP URLs or connect Jellyfin, Emby, Plex, and WebDAV servers.")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Picker("", selection: $selectedTab) {
                Text("Open Stream URL").tag(0)
                Text("Jellyfin / Emby / Plex").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            Divider().overlay(VidplayerTheme.hairline)

            if selectedTab == 0 {
                streamTab(vm: vm)
            } else {
                serversTab(vm: vm)
            }
        }
        .frame(width: 620, height: 480)
        .background(VidplayerTheme.canvas)
    }

    private func streamTab(vm: LibraryViewModel) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("https://example.com/stream.m3u8 or rtsp://…", text: $streamURL)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    TextField("Optional display title", text: $streamTitle)
                        .textFieldStyle(.roundedBorder)
                    Button("Play Stream") {
                        container.openNetworkStream(urlString: streamURL, title: streamTitle)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(VidplayerTheme.accentPeach)
                    .foregroundStyle(.black)
                    .disabled(streamURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)

            if !vm.networkStreams.isEmpty {
                Text("Recent Streams")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    .padding(.horizontal, 20)
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(vm.networkStreams) { entry in
                            HStack {
                                Button {
                                    container.openNetworkStream(urlString: entry.urlString, title: entry.title)
                                } label: {
                                    HStack {
                                        Image(systemName: "play.circle.fill")
                                            .foregroundStyle(VidplayerTheme.accentPeach)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(entry.title).font(.callout.weight(.medium)).foregroundStyle(VidplayerTheme.onSurface)
                                            Text(entry.urlString).font(.caption2).foregroundStyle(VidplayerTheme.onSurfaceVariant).lineLimit(1)
                                        }
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.plain)

                                Button(role: .destructive) {
                                    vm.deleteNetworkStream(entry)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(VidplayerTheme.surfaceLow))
                        }
                    }
                    .padding(.horizontal, 20)
                }
            } else {
                Spacer()
            }
        }
    }

    private func serversTab(vm: LibraryViewModel) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Server Type", selection: $serverKind) {
                        ForEach(RemoteMediaServer.Kind.allCases) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("Server Name (e.g. Home NAS)", text: $serverName)
                        .textFieldStyle(.roundedBorder)
                    TextField("Base URL (e.g. http://192.168.1.10:8096)", text: $serverBaseURL)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        SecureField("API Key / Token", text: $serverToken)
                            .textFieldStyle(.roundedBorder)
                        Button("Connect") {
                            let srv = RemoteMediaServer(
                                kind: serverKind,
                                name: serverName.isEmpty ? serverKind.rawValue : serverName,
                                baseURLString: serverBaseURL,
                                apiToken: serverToken
                            )
                            vm.addRemoteServer(srv)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(VidplayerTheme.accentPeach)
                        .foregroundStyle(.black)
                        .disabled(serverBaseURL.isEmpty)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(VidplayerTheme.surfaceLow))

                if !vm.remoteServers.isEmpty {
                    Text("Connected Servers").font(.caption.weight(.semibold)).foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    ForEach(vm.remoteServers) { srv in
                        HStack {
                            VStack(alignment: .leading) {
                                Text("\(srv.name) · \(srv.kind.rawValue)").font(.callout.weight(.semibold))
                                Text(srv.baseURLString).font(.caption2).foregroundStyle(VidplayerTheme.onSurfaceVariant)
                            }
                            Spacer()
                            Button("Browse") {
                                Task { await vm.loadRemoteServerVideos(srv) }
                            }
                            .buttonStyle(.bordered)
                            Button(role: .destructive) { vm.deleteRemoteServer(srv) } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(VidplayerTheme.surfaceLow))
                    }
                }

                if vm.isLoadingRemoteServer {
                    ProgressView("Fetching remote library…")
                } else if !vm.remoteServerVideos.isEmpty {
                    Text("Remote Videos (\(vm.remoteServerVideos.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    ForEach(vm.remoteServerVideos) { video in
                        Button {
                            dismiss()
                            container.openVideo(video, queue: vm.remoteServerVideos, startPositionMs: 0)
                        } label: {
                            HStack {
                                Image(systemName: "play.rectangle.fill").foregroundStyle(VidplayerTheme.accentPeach)
                                Text(video.title).font(.callout).foregroundStyle(VidplayerTheme.onSurface).lineLimit(1)
                                Spacer()
                                if video.durationMs > 0 {
                                    Text(VideoFormatting.duration(video.durationMs))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                                }
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(VidplayerTheme.surface))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(20)
        }
    }
}
