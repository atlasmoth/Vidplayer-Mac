import AVFoundation
import AVKit
import AppKit
import CoreImage
import Foundation
import MediaPlayer
import SwiftUI
import VidplayerDesignSystem
import VidplayerModels

@MainActor
public final class AVFoundationBackend: NSObject, AVPictureInPictureControllerDelegate {
    public let player = AVPlayer()
    private var videoOutput: AVPlayerItemVideoOutput?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var endObserver: NSObjectProtocol?
    private var currentURL: URL?
    private var externalSubtitleURLs: [URL] = []
    public private(set) var activeExternalSubCues: [SubtitleCue] = []
    private var activeExternalSubURL: URL?
    private var secondaryExternalSubCues: [SubtitleCue] = []
    private var secondaryExternalSubURL: URL?

    private var pipController: AVPictureInPictureController?
    public private(set) var isPiPActive = false
    public var onPiPStateChanged: ((Bool) -> Void)?
    public var onPlaybackEnded: (() -> Void)?

    public override init() {
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .pause
        player.allowsExternalPlayback = true
    }

    public func attachPlayerLayer(_ layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipController?.playerLayer !== layer {
            let ctrl = AVPictureInPictureController(playerLayer: layer)
            ctrl?.delegate = self
            pipController = ctrl
        }
    }

    public var isPiPSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported() && pipController != nil
    }

    public func togglePiP() {
        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
        }
    }

    nonisolated public func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = true
            self.onPiPStateChanged?(true)
        }
    }

    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = false
            self.onPiPStateChanged?(false)
        }
    }

    public func setAudioOutputDevice(uid: String?) {
        player.audioOutputDeviceUniqueID = uid
    }

    public func load(url: URL, startMs: Int64, rate: Double, volume: Float, muted: Bool) async {
        teardownItemObservers()
        currentURL = url
        externalSubtitleURLs = url.isFileURL ? SubtitleParser.discoverSidecars(for: url) : []
        activeExternalSubCues = []
        activeExternalSubURL = nil
        secondaryExternalSubCues = []
        secondaryExternalSubURL = nil

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)

        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        item.add(output)
        videoOutput = output

        player.replaceCurrentItem(with: item)
        player.volume = muted ? 0 : volume
        player.isMuted = muted

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.onPlaybackEnded?()
            }
        }

        if startMs > 0 {
            let target = CMTime(value: startMs, timescale: 1_000)
            await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.playImmediately(atRate: Float(rate))
    }

    public func play(rate: Double) {
        if let dur = player.currentItem?.duration, dur.isNumeric,
           player.currentTime() >= dur - CMTime(seconds: 0.25, preferredTimescale: 600)
        {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.playImmediately(atRate: Float(rate))
    }

    public func pause() {
        player.pause()
    }

    public func stop() {
        teardownItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        videoOutput = nil
        activeExternalSubCues = []
        activeExternalSubURL = nil
    }

    public func seek(toMs targetMs: Int64, exact: Bool) {
        let clamped = max(0, targetMs)
        let time = CMTime(value: clamped, timescale: 1_000)
        if exact {
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            let tol = CMTime(seconds: 0.35, preferredTimescale: 600)
            player.seek(to: time, toleranceBefore: tol, toleranceAfter: tol)
        }
    }

    public func setRate(_ rate: Double) {
        if player.timeControlStatus == .playing {
            player.rate = Float(rate)
        }
    }

    public func setVolume(_ volume: Float, muted: Bool) {
        player.isMuted = muted
        player.volume = muted ? 0 : max(0, min(1, volume))
    }

    public var isPlaying: Bool {
        player.timeControlStatus == .playing
    }

    public var isBuffering: Bool {
        player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }

    public var positionMs: Int64 {
        let t = player.currentTime()
        guard t.isNumeric && t.seconds.isFinite && t.seconds >= 0 else { return 0 }
        return Int64(t.seconds * 1_000)
    }

    public var durationMs: Int64 {
        guard let d = player.currentItem?.duration, d.isNumeric && d.seconds.isFinite && d.seconds > 0 else { return 0 }
        return Int64(d.seconds * 1_000)
    }

    public func fetchTracks() async -> (audio: [AudioTrackOption], subtitles: [SubtitleTrackOption], subtitlesDisabled: Bool) {
        guard let item = player.currentItem else { return ([], [], true) }
        let asset = item.asset
        var audioOptions: [AudioTrackOption] = []
        var subOptions: [SubtitleTrackOption] = []

        if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
            let selected = item.currentMediaSelection.selectedMediaOption(in: group)
            for (idx, opt) in group.options.enumerated() {
                let lang = opt.extendedLanguageTag ?? opt.locale?.identifier
                audioOptions.append(
                    AudioTrackOption(
                        id: "av_a_\(idx)_\(opt.displayName)",
                        trackNumber: idx,
                        language: lang,
                        label: opt.displayName,
                        details: lang?.uppercased() ?? "Audio",
                        isSelected: opt == selected
                    )
                )
            }
        }

        var embeddedSelected = false
        if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
            let selected = item.currentMediaSelection.selectedMediaOption(in: group)
            for (idx, opt) in group.options.enumerated() {
                let isSel = (activeExternalSubURL == nil) && (opt == selected)
                if isSel { embeddedSelected = true }
                let lang = opt.extendedLanguageTag ?? opt.locale?.identifier
                subOptions.append(
                    SubtitleTrackOption(
                        id: "av_s_\(idx)_\(opt.displayName)",
                        trackNumber: idx,
                        language: lang,
                        label: opt.displayName,
                        details: "Embedded",
                        isExternal: false,
                        isSelected: isSel
                    )
                )
            }
        }

        for (idx, subURL) in externalSubtitleURLs.enumerated() {
            let isSel = activeExternalSubURL == subURL
            subOptions.append(
                SubtitleTrackOption(
                    id: "ext_s_\(idx)_\(subURL.lastPathComponent)",
                    trackNumber: 1_000 + idx,
                    language: nil,
                    label: subURL.deletingPathExtension().lastPathComponent,
                    details: "\(subURL.pathExtension.uppercased()) · External",
                    isExternal: true,
                    externalURLString: subURL.absoluteString,
                    isSelected: isSel
                )
            )
        }

        let disabled = !embeddedSelected && activeExternalSubURL == nil
        return (audioOptions, subOptions, disabled)
    }

    public func selectAudioTrack(index: Int) async {
        guard let item = player.currentItem,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
              group.options.indices.contains(index)
        else { return }
        item.select(group.options[index], in: group)
    }

    public func selectSubtitleTrack(_ option: SubtitleTrackOption?) async {
        guard let item = player.currentItem else { return }
        let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)

        guard let option else {
            activeExternalSubURL = nil
            activeExternalSubCues = []
            if let group { item.select(nil, in: group) }
            return
        }

        if option.isExternal, let urlStr = option.externalURLString, let subURL = URL(string: urlStr) {
            if let group { item.select(nil, in: group) }
            activeExternalSubURL = subURL
            activeExternalSubCues = SubtitleParser.parse(url: subURL)
        } else if let group, group.options.indices.contains(option.trackNumber) {
            activeExternalSubURL = nil
            activeExternalSubCues = []
            item.select(group.options[option.trackNumber], in: group)
        }
    }

    public func addExternalSubtitle(url: URL) async {
        if !externalSubtitleURLs.contains(url) {
            externalSubtitleURLs.append(url)
        }
        if let item = player.currentItem,
           let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
        {
            item.select(nil, in: group)
        }
        activeExternalSubURL = url
        activeExternalSubCues = SubtitleParser.parse(url: url)
    }

    public func currentSubtitleText(delayMs: Int64) -> String? {
        guard !activeExternalSubCues.isEmpty else { return nil }
        return SubtitleParser.activeCue(in: activeExternalSubCues, atMs: positionMs - delayMs)?.text
    }

    public func selectSecondarySubtitleTrack(_ option: SubtitleTrackOption?) {
        guard let option, option.isExternal,
              let urlStr = option.externalURLString,
              let subURL = URL(string: urlStr)
        else {
            secondaryExternalSubURL = nil
            secondaryExternalSubCues = []
            return
        }
        secondaryExternalSubURL = subURL
        secondaryExternalSubCues = SubtitleParser.parse(url: subURL)
    }

    public func currentSecondarySubtitleText(delayMs: Int64) -> String? {
        guard !secondaryExternalSubCues.isEmpty else { return nil }
        return SubtitleParser.activeCue(in: secondaryExternalSubCues, atMs: positionMs - delayMs)?.text
    }

    public func inspectMediaStats() async -> MediaStatsSnapshot {
        guard let item = player.currentItem else { return MediaStatsSnapshot(backend: .avFoundation) }
        var stats = MediaStatsSnapshot(backend: .avFoundation, hwDecoder: "VideoToolbox (Native)")
        let asset = item.asset
        if let vTracks = try? await asset.loadTracks(withMediaType: .video), let vt = vTracks.first {
            if let natural = try? await vt.load(.naturalSize),
               let tf = try? await vt.load(.preferredTransform)
            {
                let sz = natural.applying(tf)
                stats.resolution = "\(Int(abs(sz.width).rounded())) × \(Int(abs(sz.height).rounded()))"
            }
            if let fps = try? await vt.load(.nominalFrameRate) {
                stats.fps = Double(fps)
            }
            if let br = try? await vt.load(.estimatedDataRate) {
                stats.bitrateKbps = Int(br / 1_000)
            }
            let chars = (try? await vt.load(.mediaCharacteristics)) ?? []
            stats.colorSpace = chars.contains(.containsHDRVideo) ? "HDR / EDR" : "Rec.709 SDR"
            if let descs = try? await vt.load(.formatDescriptions), let first = descs.first {
                let code = CMFormatDescriptionGetMediaSubType(first)
                stats.videoCodec = Self.fourCCString(code)
            }
        }
        if let aTracks = try? await asset.loadTracks(withMediaType: .audio), let at = aTracks.first {
            if let descs = try? await at.load(.formatDescriptions), let first = descs.first {
                let code = CMFormatDescriptionGetMediaSubType(first)
                stats.audioCodec = Self.fourCCString(code)
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(first)?.pointee {
                    stats.audioChannels = Int(asbd.mChannelsPerFrame)
                }
            }
        }
        return stats
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        switch code {
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha: "HEVC (H.265)"
        case kCMVideoCodecType_H264: "H.264 / AVC"
        case kCMVideoCodecType_AV1: "AV1"
        case kCMVideoCodecType_VP9: "VP9"
        case kAudioFormatMPEG4AAC: "AAC"
        case kAudioFormatAC3: "Dolby Digital (AC-3)"
        case kAudioFormatEnhancedAC3: "Dolby Digital+ (E-AC-3)"
        case kAudioFormatFLAC: "FLAC"
        case kAudioFormatOpus: "Opus"
        default:
            String(format: "%c%c%c%c", (code >> 24) & 0xff, (code >> 16) & 0xff, (code >> 8) & 0xff, code & 0xff)
        }
    }

    public func sampleAmbientGlow() -> AmbientGlowPalette? {
        guard let output = videoOutput else { return nil }
        let t = player.currentTime()
        guard output.hasNewPixelBuffer(forItemTime: t),
              let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil)
        else { return nil }

        let ci = CIImage(cvPixelBuffer: pb)
        let extent = ci.extent
        guard extent.width > 16 && extent.height > 16 else { return nil }

        let leftRect = CGRect(x: extent.minX, y: extent.minY, width: extent.width * 0.25, height: extent.height)
        let rightRect = CGRect(x: extent.maxX - extent.width * 0.25, y: extent.minY, width: extent.width * 0.25, height: extent.height)

        guard let left = averageRGB(ciImage: ci, rect: leftRect),
              let right = averageRGB(ciImage: ci, rect: rightRect)
        else { return nil }

        return AmbientGlowPalette(
            leftRed: left.0, leftGreen: left.1, leftBlue: left.2,
            rightRed: right.0, rightGreen: right.1, rightBlue: right.2
        )
    }

    public func captureCurrentFrame() -> CGImage? {
        guard let output = videoOutput else { return nil }
        let t = player.currentTime()
        guard let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) else { return nil }
        let ci = CIImage(cvPixelBuffer: pb)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    private func averageRGB(ciImage: CIImage, rect: CGRect) -> (Double, Double, Double)? {
        guard let filter = CIFilter(
            name: "CIAreaAverage",
            parameters: [kCIInputImageKey: ciImage, kCIInputExtentKey: CIVector(cgRect: rect)]
        ), let out = filter.outputImage else { return nil }

        var bitmap = [UInt8](repeating: 0, count: 4)
        ciContext.render(
            out,
            toBitmap: &bitmap,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return (Double(bitmap[0]) / 255.0, Double(bitmap[1]) / 255.0, Double(bitmap[2]) / 255.0)
    }

    private func teardownItemObservers() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}

public struct AVPlayerSurfaceView: NSViewRepresentable {
    public let player: AVPlayer
    public let resizeMode: ResizeMode
    public var onLayerReady: ((AVPlayerLayer) -> Void)?

    public init(player: AVPlayer, resizeMode: ResizeMode, onLayerReady: ((AVPlayerLayer) -> Void)? = nil) {
        self.player = player
        self.resizeMode = resizeMode
        self.onLayerReady = onLayerReady
    }

    public func makeNSView(context: Context) -> PlayerLayerNSView {
        let view = PlayerLayerNSView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = gravity(for: resizeMode)
        onLayerReady?(view.playerLayer)
        return view
    }

    public func updateNSView(_ nsView: PlayerLayerNSView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
        nsView.playerLayer.videoGravity = gravity(for: resizeMode)
        onLayerReady?(nsView.playerLayer)
    }

    private func gravity(for mode: ResizeMode) -> AVLayerVideoGravity {
        switch mode {
        case .fit: .resizeAspect
        case .fill: .resizeAspectFill
        case .stretch: .resize
        }
    }

    public final class PlayerLayerNSView: NSView {
        public let playerLayer = AVPlayerLayer()

        public override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = playerLayer
            layer?.backgroundColor = NSColor.black.cgColor
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        public override func layout() {
            super.layout()
            playerLayer.frame = bounds
        }
    }
}

public struct AirPlayRoutePickerView: NSViewRepresentable {
    public let player: AVPlayer

    public init(player: AVPlayer) {
        self.player = player
    }

    public func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.player = player
        view.isRoutePickerButtonBordered = false
        view.setRoutePickerButtonColor(.white, for: .normal)
        view.setRoutePickerButtonColor(NSColor(red: 1.0, green: 0.718, blue: 0.518, alpha: 1.0), for: .active)
        return view
    }

    public func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        nsView.player = player
    }
}
