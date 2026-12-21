import AppKit
import Foundation
import Libmpv
import QuartzCore
import SwiftUI
import VidplayerModels

@MainActor
public final class LibmpvBackend {
    private var mpv: OpaquePointer?
    private weak var hostLayer: CAMetalLayer?
    private var eventTask: Task<Void, Never>?
    private var pendingURL: URL?
    private var pendingStartMs: Int64 = 0
    private var pendingRate: Double = 1.0
    private var pendingVolume: Float = 1.0
    private var pendingMuted: Bool = false

    public var onPlaybackEnded: (() -> Void)?

    public init() {}

    public func attach(metalLayer: CAMetalLayer) {
        if hostLayer === metalLayer, mpv != nil { return }
        hostLayer = metalLayer
        initializeMpvIfNeeded()
        if let pendingURL {
            load(
                url: pendingURL,
                startMs: pendingStartMs,
                rate: pendingRate,
                volume: pendingVolume,
                muted: pendingMuted
            )
            self.pendingURL = nil
        }
    }

    private func initializeMpvIfNeeded() {
        guard mpv == nil, let layer = hostLayer else { return }
        guard let handle = mpv_create() else { return }

        var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)
        mpv_set_option_string(handle, "vo", "gpu-next")
        mpv_set_option_string(handle, "gpu-api", "vulkan")
        mpv_set_option_string(handle, "gpu-context", "moltenvk")
        mpv_set_option_string(handle, "hwdec", "videotoolbox")
        mpv_set_option_string(handle, "hr-seek", "yes")
        mpv_set_option_string(handle, "hr-seek-framedrop", "no")
        mpv_set_option_string(handle, "keep-open", "yes")
        mpv_set_option_string(handle, "sub-auto", "fuzzy")
        mpv_set_option_string(handle, "subs-with-matching-audio", "yes")
        mpv_set_option_string(handle, "osc", "no")
        mpv_set_option_string(handle, "input-default-bindings", "no")

        if mpv_initialize(handle) < 0 {
            mpv_terminate_destroy(handle)
            return
        }
        mpv = handle
    }

    public func load(url: URL, startMs: Int64, rate: Double, volume: Float, muted: Bool) {
        guard let mpv else {
            pendingURL = url
            pendingStartMs = startMs
            pendingRate = rate
            pendingVolume = volume
            pendingMuted = muted
            return
        }
        setPropertyDouble("speed", rate)
        setVolume(volume, muted: muted)
        if startMs > 0 {
            setPropertyString("start", String(format: "%.3f", Double(startMs) / 1_000.0))
        } else {
            setPropertyString("start", "none")
        }
        command(["loadfile", url.isFileURL ? url.path : url.absoluteString, "replace"])
        setPropertyFlag("pause", false)
        _ = mpv
    }

    public func play(rate: Double) {
        setPropertyDouble("speed", rate)
        setPropertyFlag("pause", false)
    }

    public func pause() {
        setPropertyFlag("pause", true)
    }

    public func stop() {
        command(["stop"])
    }

    public func seek(toMs targetMs: Int64, exact: Bool) {
        let secs = String(format: "%.3f", Double(max(0, targetMs)) / 1_000.0)
        command(["seek", secs, exact ? "absolute+exact" : "absolute+keyframes"])
    }

    public func setRate(_ rate: Double) {
        setPropertyDouble("speed", rate)
    }

    public func setVolume(_ volume: Float, muted: Bool) {
        setPropertyFlag("mute", muted)
        setPropertyDouble("volume", Double(max(0, min(200, volume * 100))))
    }

    public func setAudioBoostPercent(_ percent: Int) {
        setPropertyDouble("volume", Double(max(100, min(200, percent))))
    }

    public func setAudioDelayMs(_ delayMs: Int64) {
        setPropertyDouble("audio-delay", Double(delayMs) / 1_000.0)
    }

    public func setSubtitleDelayMs(_ delayMs: Int64) {
        setPropertyDouble("sub-delay", Double(delayMs) / 1_000.0)
    }

    public func setRotationDegrees(_ degrees: Int) {
        setPropertyString("video-rotate", "\(degrees)")
    }

    public func setResizeMode(_ mode: ResizeMode) {
        switch mode {
        case .fit:
            setPropertyDouble("panscan", 0.0)
            setPropertyString("keepaspect", "yes")
        case .fill:
            setPropertyDouble("panscan", 1.0)
            setPropertyString("keepaspect", "yes")
        case .stretch:
            setPropertyDouble("panscan", 0.0)
            setPropertyString("keepaspect", "no")
        }
    }

    public var isPlaying: Bool {
        guard mpv != nil else { return false }
        return !getPropertyFlag("pause") && !getPropertyFlag("eof-reached")
    }

    public var isBuffering: Bool {
        getPropertyFlag("paused-for-cache")
    }

    public var positionMs: Int64 {
        Int64(max(0, getPropertyDouble("time-pos")) * 1_000.0)
    }

    public var durationMs: Int64 {
        Int64(max(0, getPropertyDouble("duration")) * 1_000.0)
    }

    public var currentSubtitleText: String? {
        let txt = getPropertyString("sub-text")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return txt?.isEmpty == true ? nil : txt
    }

    public var currentSecondarySubtitleText: String? {
        let txt = getPropertyString("secondary-sub-text")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return txt?.isEmpty == true ? nil : txt
    }

    public func fetchTracks() -> (audio: [AudioTrackOption], subtitles: [SubtitleTrackOption], subtitlesDisabled: Bool) {
        guard let jsonStr = getPropertyString("track-list"),
              let data = jsonStr.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return ([], [], true) }

        var audio: [AudioTrackOption] = []
        var subs: [SubtitleTrackOption] = []
        var anySubSelected = false

        for item in raw {
            let type = item["type"] as? String ?? ""
            let id = item["id"] as? Int ?? 0
            let title = item["title"] as? String
            let lang = item["lang"] as? String
            let codec = (item["codec"] as? String)?.uppercased() ?? ""
            let selected = item["selected"] as? Bool ?? false
            let external = item["external"] as? Bool ?? false
            let extFile = item["external-filename"] as? String
            let label = [lang?.uppercased(), title].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")

            if type == "audio" {
                audio.append(
                    AudioTrackOption(
                        id: "mpv_a_\(id)",
                        trackNumber: id,
                        language: lang,
                        label: label.isEmpty ? "Audio Track \(id)" : label,
                        details: codec,
                        isSelected: selected
                    )
                )
            } else if type == "sub" {
                if selected { anySubSelected = true }
                subs.append(
                    SubtitleTrackOption(
                        id: "mpv_s_\(id)",
                        trackNumber: id,
                        language: lang,
                        label: label.isEmpty ? "Subtitle Track \(id)" : label,
                        details: external ? "\(codec) · External" : codec,
                        isExternal: external,
                        externalURLString: extFile.map { URL(fileURLWithPath: $0).absoluteString },
                        isSelected: selected
                    )
                )
            }
        }
        return (audio, subs, !anySubSelected)
    }

    public func selectAudioTrack(number: Int) {
        setPropertyString("aid", "\(number)")
    }

    public func selectSubtitleTrack(_ option: SubtitleTrackOption?) {
        if let option {
            setPropertyString("sid", "\(option.trackNumber)")
        } else {
            setPropertyString("sid", "no")
        }
    }

    public func selectSecondarySubtitleTrack(_ option: SubtitleTrackOption?) {
        if let option {
            setPropertyString("secondary-sid", "\(option.trackNumber)")
        } else {
            setPropertyString("secondary-sid", "no")
        }
    }

    public func setAudioOutputDevice(uid: String?) {
        if let uid, !uid.isEmpty {
            setPropertyString("audio-device", "coreaudio/\(uid)")
        } else {
            setPropertyString("audio-device", "auto")
        }
    }

    public func setDeinterlace(_ enabled: Bool) {
        setPropertyFlag("deinterlace", enabled)
    }

    public func setAspectCrop(_ mode: AspectCropMode) {
        switch mode {
        case .none:
            setPropertyString("vf", "")
            setPropertyString("video-aspect-override", "-1")
            setPropertyDouble("panscan", 0)
        case .auto:
            setPropertyString("video-aspect-override", "-1")
            setPropertyDouble("panscan", 0)
            setPropertyString("vf", "lavfi=[cropdetect=24:16:0]")
        case .widescreen21x9:
            setPropertyString("vf", "")
            setPropertyString("video-aspect-override", "2.39")
            setPropertyDouble("panscan", 1.0)
        case .widescreen16x9:
            setPropertyString("vf", "")
            setPropertyString("video-aspect-override", "1.777")
            setPropertyDouble("panscan", 1.0)
        case .classic4x3:
            setPropertyString("vf", "")
            setPropertyString("video-aspect-override", "1.333")
            setPropertyDouble("panscan", 0)
        }
    }

    public func applyGlslShader(preset: GlslShaderPreset, customURL: URL?) {
        switch preset {
        case .none:
            setPropertyString("glsl-shaders", "")
        case .custom:
            setPropertyString("glsl-shaders", customURL?.path ?? "")
        case .crispSharpen, .anime4kLite, .cinemaWarm:
            if let path = Self.materializeBuiltinShader(preset) {
                setPropertyString("glsl-shaders", path)
            }
        }
    }

    public func inspectMediaStats() -> MediaStatsSnapshot {
        let w = Int(getPropertyDouble("video-params/w"))
        let h = Int(getPropertyDouble("video-params/h"))
        return MediaStatsSnapshot(
            backend: .libmpv,
            videoCodec: (getPropertyString("video-codec") ?? "Unknown").uppercased(),
            resolution: (w > 0 && h > 0) ? "\(w) × \(h)" : "—",
            fps: getPropertyDouble("estimated-vf-fps"),
            bitrateKbps: Int(getPropertyDouble("video-bitrate") / 1_000.0),
            colorSpace: (getPropertyString("video-params/primaries") ?? "SDR").uppercased(),
            hwDecoder: getPropertyString("hwdec-current") ?? "Software",
            droppedFrames: Int(getPropertyDouble("frame-drop-count")),
            audioCodec: (getPropertyString("audio-codec-name") ?? "Unknown").uppercased(),
            audioChannels: max(1, Int(getPropertyDouble("audio-params/channel-count")))
        )
    }

    private static func materializeBuiltinShader(_ preset: GlslShaderPreset) -> String? {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("Vidplayer/Shaders", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let (fileName, glsl): (String, String) = switch preset {
        case .crispSharpen:
            ("cas_sharpen.glsl", """
            //!HOOK MAIN
            //!BIND HOOKED
            vec4 hook() {
                vec4 c = HOOKED_texOff(0);
                vec4 n = HOOKED_texOff(vec2(0, -1));
                vec4 s = HOOKED_texOff(vec2(0, 1));
                vec4 e = HOOKED_texOff(vec2(1, 0));
                vec4 w = HOOKED_texOff(vec2(-1, 0));
                vec4 blur = (n + s + e + w) * 0.25;
                return clamp(c + (c - blur) * 0.42, 0.0, 1.0);
            }
            """)
        case .anime4kLite:
            ("anime4k_lite.glsl", """
            //!HOOK MAIN
            //!BIND HOOKED
            vec4 hook() {
                vec4 c = HOOKED_texOff(0);
                vec4 avg = (HOOKED_texOff(vec2(-1, -1)) + HOOKED_texOff(vec2(1, -1))
                          + HOOKED_texOff(vec2(-1, 1)) + HOOKED_texOff(vec2(1, 1))) * 0.25;
                vec4 edge = c - avg;
                return clamp(c + edge * 0.65, 0.0, 1.0);
            }
            """)
        case .cinemaWarm:
            ("cinema_filmic.glsl", """
            //!HOOK MAIN
            //!BIND HOOKED
            vec4 hook() {
                vec4 c = HOOKED_texOff(0);
                vec3 rgb = pow(max(c.rgb, vec3(0.0)), vec3(1.04));
                rgb = mix(vec3(dot(rgb, vec3(0.299, 0.587, 0.114))), rgb, 1.08);
                rgb.r *= 1.02;
                rgb.b *= 0.98;
                return vec4(clamp(rgb, 0.0, 1.0), c.a);
            }
            """)
        default:
            ("", "")
        }
        guard !fileName.isEmpty else { return nil }
        let outURL = dir.appendingPathComponent(fileName)
        try? glsl.write(to: outURL, atomically: true, encoding: .utf8)
        return outURL.path
    }

    public func setEqualizerPreset(_ preset: EqualizerPreset) {
        guard preset != .off else {
            setPropertyString("af", "")
            return
        }
        let freqs = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
        let chain = zip(freqs, preset.bandGainsDB)
            .filter { abs($0.1) > 0.1 }
            .map { "equalizer=f=\($0.0):t=q:w=1.4:g=\(String(format: "%.1f", $0.1))" }
            .joined(separator: ",")
        setPropertyString("af", chain.isEmpty ? "" : "lavfi=[\(chain)]")
    }

    public func addExternalSubtitle(url: URL) {
        command(["sub-add", url.isFileURL ? url.path : url.absoluteString, "select"])
    }

    public func shutdown() {
        eventTask?.cancel()
        eventTask = nil
        if let handle = mpv {
            mpv = nil
            nonisolated(unsafe) let destroyPtr = handle
            DispatchQueue.global(qos: .utility).async {
                mpv_terminate_destroy(destroyPtr)
            }
        }
    }

    private func command(_ args: [String]) {
        guard let mpv else { return }
        var cStrings = args.map { strdup($0) }
        cStrings.append(nil)
        defer { cStrings.forEach { if let p = $0 { free(p) } } }
        var constPtrs: [UnsafePointer<CChar>?] = cStrings.map { $0.map { UnsafePointer($0) } }
        constPtrs.withUnsafeMutableBufferPointer { buf in
            _ = mpv_command(mpv, buf.baseAddress)
        }
    }

    private func setPropertyString(_ name: String, _ value: String) {
        guard let mpv else { return }
        _ = mpv_set_property_string(mpv, name, value)
    }

    private func setPropertyDouble(_ name: String, _ value: Double) {
        guard let mpv else { return }
        var v = value
        _ = mpv_set_property(mpv, name, MPV_FORMAT_DOUBLE, &v)
    }

    private func setPropertyFlag(_ name: String, _ value: Bool) {
        guard let mpv else { return }
        var v: Int32 = value ? 1 : 0
        _ = mpv_set_property(mpv, name, MPV_FORMAT_FLAG, &v)
    }

    private func getPropertyFlag(_ name: String) -> Bool {
        guard let mpv else { return false }
        var v: Int32 = 0
        guard mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &v) >= 0 else { return false }
        return v != 0
    }

    private func getPropertyDouble(_ name: String) -> Double {
        guard let mpv else { return 0 }
        var v: Double = 0
        guard mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &v) >= 0 else { return 0 }
        return v
    }

    private func getPropertyString(_ name: String) -> String? {
        guard let mpv, let ptr = mpv_get_property_string(mpv, name) else { return nil }
        defer { mpv_free(ptr) }
        return String(cString: ptr)
    }
}

public struct MpvMetalSurfaceView: NSViewRepresentable {
    public let backend: LibmpvBackend
    public let resizeMode: ResizeMode

    public init(backend: LibmpvBackend, resizeMode: ResizeMode) {
        self.backend = backend
        self.resizeMode = resizeMode
    }

    public func makeNSView(context: Context) -> MetalHostNSView {
        let view = MetalHostNSView()
        backend.attach(metalLayer: view.metalLayer)
        backend.setResizeMode(resizeMode)
        return view
    }

    public func updateNSView(_ nsView: MetalHostNSView, context: Context) {
        backend.attach(metalLayer: nsView.metalLayer)
        backend.setResizeMode(resizeMode)
    }

    public final class MetalHostNSView: NSView {
        public let metalLayer = CAMetalLayer()

        public override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            metalLayer.backgroundColor = NSColor.black.cgColor
            metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
            layer = metalLayer
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        public override func layout() {
            super.layout()
            metalLayer.frame = bounds
            metalLayer.drawableSize = CGSize(
                width: max(1, bounds.width * metalLayer.contentsScale),
                height: max(1, bounds.height * metalLayer.contentsScale)
            )
        }
    }
}
