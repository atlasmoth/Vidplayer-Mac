import AppKit
import Foundation
import MediaPlayer
import VidplayerModels

@MainActor
public final class NowPlayingBridge {
    public var onPlay: (() -> Void)?
    public var onPause: (() -> Void)?
    public var onTogglePlayPause: (() -> Void)?
    public var onNextTrack: (() -> Void)?
    public var onPreviousTrack: (() -> Void)?
    public var onSeekToMs: ((Int64) -> Void)?
    public var onSkipByMs: ((Int64) -> Void)?

    private var isConfigured = false
    private var cachedArtworkPath: String?
    private var cachedArtwork: MPMediaItemArtwork?

    public init() {}

    public func activate() {
        guard !isConfigured else { return }
        isConfigured = true
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPlay?() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPause?() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onTogglePlayPause?() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onNextTrack?() }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPreviousTrack?() }
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [5]
        center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 5
            Task { @MainActor in self?.onSkipByMs?(-Int64(interval * 1_000)) }
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [5]
        center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 5
            Task { @MainActor in self?.onSkipByMs?(Int64(interval * 1_000)) }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.onSeekToMs?(Int64(max(0, posEvent.positionTime) * 1_000)) }
            return .success
        }
    }

    public func update(
        video: VideoItem,
        positionMs: Int64,
        durationMs: Int64,
        isPlaying: Bool,
        rate: Double
    ) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyArtist: "Vidplayer",
            MPMediaItemPropertyMediaType: MPMediaType.anyVideo.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(max(0, positionMs)) / 1_000.0,
            MPMediaItemPropertyPlaybackDuration: Double(max(durationMs, video.durationMs)) / 1_000.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
        ]

        if let path = video.thumbnailPath {
            if cachedArtworkPath != path {
                cachedArtworkPath = path
                if let img = NSImage(contentsOfFile: path) {
                    cachedArtwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                } else {
                    cachedArtwork = nil
                }
            }
            if let cachedArtwork {
                info[MPMediaItemPropertyArtwork] = cachedArtwork
            }
        }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }

    public func clear() {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }
}
