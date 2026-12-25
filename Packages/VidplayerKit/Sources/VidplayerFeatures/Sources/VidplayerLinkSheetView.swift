import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import VidplayerData
import VidplayerDesignSystem
import VidplayerModels

public struct VidplayerLinkSheetView: View {
    @Environment(\.dismiss) private var dismiss
    public let container: AppContainer

    @State private var manualURL: String = ""
    @State private var pairingPin: String = ""
    @State private var isPairing: Bool = false
    @State private var pairError: String?
    @State private var selectedRemotePeer: VidplayerLinkPeer?
    @State private var remoteState = LinkRemotePlaybackStateDTO()
    @State private var remotePollTask: Task<Void, Never>?

    public init(container: AppContainer) {
        self.container = container
    }

    public var body: some View {
        let host = container.linkHost
        let client = container.linkClient

        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(VidplayerTheme.accentPeachDeep.opacity(0.6))
                        .frame(width: 40, height: 40)
                    Image(systemName: "macbook.and.ipad")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.accentPeach)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Vidplayer Link · Remote Host & Devices")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.onSurface)
                    Text("Stream, AI-search, sync progress, hand off, and control playback across Mac & Android over Wi-Fi or Tailscale")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Divider().overlay(VidplayerTheme.hairline)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    hostSection(host: host)
                    connectSection(client: client)
                    pairedDevicesSection(client: client)
                    if let peer = selectedRemotePeer {
                        remoteControlDeck(peer: peer, client: client)
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 720, height: 660)
        .background(VidplayerTheme.canvas)
        .onAppear {
            client.startDiscovery()
            if selectedRemotePeer == nil {
                selectedRemotePeer = client.pairedPeers.first
            }
        }
        .onChange(of: selectedRemotePeer?.id) { _, _ in
            restartRemotePolling()
        }
        .onAppear {
            restartRemotePolling()
        }
        .onDisappear {
            remotePollTask?.cancel()
            remotePollTask = nil
        }
    }

    // MARK: - Host This Mac

    private func hostSection(host: VidplayerLinkHostServer) -> some View {
        let s = host.state
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text("Host This Mac")
                            .font(.headline)
                            .foregroundStyle(VidplayerTheme.onSurface)
                        Text(s.isRunning ? "Live" : "Off")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(s.isRunning ? Color.green : VidplayerTheme.onSurfaceVariant)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill((s.isRunning ? Color.green : Color.gray).opacity(0.18)))
                    }
                    Text("Let your Android tablet browse, stream, AI-search, and remotely control this Mac")
                        .font(.caption)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { s.isRunning },
                    set: { on in if on { host.start() } else { host.stop() } }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }

            if let err = s.errorMessage {
                Text(err).font(.caption).foregroundStyle(.red)
            }

            if s.isRunning {
                HStack(alignment: .top, spacing: 16) {
                    if let qr = s.qrPayload, let img = Self.makeQRCode(from: qr) {
                        Image(nsImage: img)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 132, height: 132)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("Pairing PIN:")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                            Text(s.pairingPin)
                                .font(.title2.monospacedDigit().weight(.bold))
                                .foregroundStyle(VidplayerTheme.accentPeach)
                                .textSelection(.enabled)
                            Button("New PIN") { host.regeneratePin() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }

                        if let lan = s.lanUrl {
                            addressRow(label: "LAN Wi-Fi", url: lan)
                        }
                        if let ts = s.tailscaleUrl {
                            addressRow(label: "Tailscale (Remote)", url: ts)
                        }
                        if let qr = s.qrPayload {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(qr, forType: .string)
                                container.showToast("Copied pairing link")
                            } label: {
                                Label("Copy Pairing Link", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                Divider().overlay(VidplayerTheme.hairline)

                HStack {
                    Toggle("Expose Touch ID locked Vault folders to paired devices", isOn: Binding(
                        get: { s.includeLockedVault },
                        set: { host.setIncludeLockedVault($0) }
                    ))
                    .font(.caption)
                    Spacer()
                    Button("Revoke Paired Devices", role: .destructive) {
                        host.revokeAllTokens()
                        container.showToast("Revoked all paired device tokens")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(VidplayerTheme.surfaceLow))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(VidplayerTheme.hairline))
    }

    private func addressRow(label: String, url: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                .frame(width: 105, alignment: .leading)
            Text(url)
                .font(.caption.monospaced())
                .foregroundStyle(VidplayerTheme.onSurface)
                .textSelection(.enabled)
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
                container.showToast("Copied \(label) address")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .help("Copy address")
        }
    }

    // MARK: - Connect to Another Device (Android or Mac)

    private func connectSection(client: VidplayerLinkClient) -> some View {
        let nearby = client.discoveredDevices.filter { dev in
            dev.name != container.linkHost.state.deviceName
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Connect to Device (Android / Mac)")
                    .font(.headline)
                    .foregroundStyle(VidplayerTheme.onSurface)
                Spacer()
                Button {
                    client.startDiscovery()
                } label: {
                    Label("Scan Wi-Fi", systemImage: "antenna.radiowaves.left.and.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if !nearby.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Discovered on Wi-Fi")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    ForEach(nearby) { device in
                        HStack {
                            Image(systemName: device.platform == "android" ? "ipad.landscape" : "desktopcomputer")
                                .foregroundStyle(VidplayerTheme.aiPeriwinkle)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(device.name)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(VidplayerTheme.onSurface)
                                Text(device.baseUrl)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                            }
                            Spacer()
                            Button("Fill Address") {
                                manualURL = device.baseUrl
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 10).fill(VidplayerTheme.surface))
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("LAN or Tailscale IP (e.g. 10.115.127.240:48921) or paste vidplayerlink://…", text: $manualURL)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: manualURL) { _, newValue in
                        if let parsed = VidplayerLinkPairingParser.parse(newValue) {
                            manualURL = parsed.url
                            pairingPin = parsed.pin
                        }
                    }

                TextField("6-digit PIN", text: $pairingPin)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 110)

                Button {
                    Task { await performPair() }
                } label: {
                    if isPairing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Pair", systemImage: "link.badge.plus")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(VidplayerTheme.accentPeach)
                .foregroundStyle(.black)
                .disabled(manualURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pairingPin.trimmingCharacters(in: .whitespacesAndNewlines).count < 4 || isPairing)
            }

            if let pairError {
                Text(pairError).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(VidplayerTheme.surfaceLow))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(VidplayerTheme.hairline))
    }

    // MARK: - Paired Devices

    private func pairedDevicesSection(client: VidplayerLinkClient) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Paired Devices (\(client.pairedPeers.count))")
                .font(.headline)
                .foregroundStyle(VidplayerTheme.onSurface)

            if client.pairedPeers.isEmpty {
                Text("No paired devices yet. Turn on Host Mode on your Android tablet (or another Mac) and pair above to stream and AI-search its library.")
                    .font(.caption)
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            } else {
                ForEach(client.pairedPeers) { peer in
                    HStack(spacing: 12) {
                        Image(systemName: peer.platform == "android" ? "ipad.landscape" : "desktopcomputer")
                            .font(.title3)
                            .foregroundStyle(VidplayerTheme.accentPeach)
                            .frame(width: 28)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.name)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(VidplayerTheme.onSurface)
                            Text("\(peer.platform.capitalized) · \(peer.baseUrl)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                        }

                        Spacer()

                        Button("Browse") {
                            container.libraryVM.selectSource(peer.id)
                            container.libraryVM.setViewMode(.all)
                            dismiss()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(VidplayerTheme.accentPeach)
                        .foregroundStyle(.black)
                        .controlSize(.small)

                        Button("Sync") {
                            if let src = container.libraryVM.sources.first(where: { $0.id == peer.id }) {
                                Task { await container.libraryVM.syncSource(src) }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("Remote") {
                            selectedRemotePeer = peer
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button(role: .destructive) {
                            if selectedRemotePeer?.id == peer.id { selectedRemotePeer = nil }
                            if let src = container.libraryVM.sources.first(where: { $0.id == peer.id }) {
                                Task { await container.libraryVM.deleteSource(src) }
                            } else {
                                client.removePeer(sourceId: peer.id)
                            }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(VidplayerTheme.surface))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(selectedRemotePeer?.id == peer.id ? VidplayerTheme.accentPeach.opacity(0.6) : VidplayerTheme.hairline)
                    )
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(VidplayerTheme.surfaceLow))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(VidplayerTheme.hairline))
    }

    // MARK: - Live Remote Control Deck

    private func remoteControlDeck(peer: VidplayerLinkPeer, client: VidplayerLinkClient) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Remote Control · \(peer.name)", systemImage: "appletvremote.gen4")
                    .font(.headline)
                    .foregroundStyle(VidplayerTheme.onSurface)
                Spacer()
                if remoteState.isActive {
                    Text(remoteState.isPlaying ? "Playing" : "Paused")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(remoteState.isPlaying ? .green : VidplayerTheme.accentPeach)
                } else {
                    Text("Idle")
                        .font(.caption2)
                        .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                }
            }

            if remoteState.isActive {
                Text(remoteState.title ?? "Now Playing")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(VidplayerTheme.onSurface)
                    .lineLimit(1)

                if remoteState.durationMs > 0 {
                    HStack(spacing: 8) {
                        Text(VideoFormatting.duration(remoteState.positionMs))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                        ProgressView(value: min(max(Double(remoteState.positionMs) / Double(remoteState.durationMs), 0), 1))
                            .tint(VidplayerTheme.accentPeach)
                        Text(VideoFormatting.duration(remoteState.durationMs))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                    }
                }

                HStack(spacing: 12) {
                    remoteBtn("backward.end.fill") { sendCmd(peer, "previous") }
                    remoteBtn("gobackward.5") { sendCmd(peer, "seek_by", -5_000) }
                    Button {
                        sendCmd(peer, "toggle")
                    } label: {
                        Image(systemName: remoteState.isPlaying ? "pause.fill" : "play.fill")
                            .font(.callout.weight(.bold))
                            .foregroundStyle(.black)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(VidplayerTheme.accentPeach))
                    }
                    .buttonStyle(.plain)
                    remoteBtn("goforward.5") { sendCmd(peer, "seek_by", 5_000) }
                    remoteBtn("forward.end.fill") { sendCmd(peer, "next") }

                    Spacer()

                    remoteBtn(remoteState.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                        sendCmd(peer, "toggle_mute")
                    }
                }
            } else {
                Text("Start playing any video on \(peer.name) (or send one from your Mac player) to control it live from here.")
                    .font(.caption)
                    .foregroundStyle(VidplayerTheme.onSurfaceVariant)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(VidplayerTheme.surfaceLow))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(VidplayerTheme.accentPeach.opacity(0.35)))
    }

    private func remoteBtn(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.callout.weight(.semibold))
                .foregroundStyle(VidplayerTheme.onSurface)
                .frame(width: 32, height: 32)
                .background(Circle().fill(VidplayerTheme.surface))
        }
        .buttonStyle(.plain)
    }

    private func sendCmd(_ peer: VidplayerLinkPeer, _ action: String, _ value: Double? = nil) {
        Task {
            if let updated = await container.linkClient.sendRemoteCommand(peer: peer, action: action, value: value) {
                remoteState = updated
            }
        }
    }

    private func restartRemotePolling() {
        remotePollTask?.cancel()
        guard let peer = selectedRemotePeer else {
            remoteState = LinkRemotePlaybackStateDTO()
            return
        }
        remotePollTask = Task {
            while !Task.isCancelled {
                if let st = await container.linkClient.fetchRemoteState(peer: peer) {
                    remoteState = st
                }
                try? await Task.sleep(for: .milliseconds(1_200))
            }
        }
    }

    private func performPair() async {
        pairError = nil
        isPairing = true
        defer { isPairing = false }
        do {
            let peer = try await container.pairRemoteDevice(baseUrl: manualURL, pin: pairingPin)
            manualURL = ""
            pairingPin = ""
            selectedRemotePeer = peer
        } catch {
            pairError = error.localizedDescription
        }
    }

    private static func makeQRCode(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
