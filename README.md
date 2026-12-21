# Vidplayer for macOS

A native macOS cinema video player built with **Swift 6 strict concurrency**, **SwiftUI**, **AVFoundation + libmpv (`MPVKit`)**, and 100% offline multimodal scene search powered by **Mistral Clipstral** via Apple **`CoreAI.framework`**.

## Highlights

- **Hybrid Native Playback (`AVFoundation` + `libmpv`)**
  - `AVFoundation` + `AVPlayerLayer` for hardware-accelerated MP4/MOV/M4V playback with real-time Ambient Cinema Glow sampling and lossless PNG frame capture.
  - `libmpv` (`MPVKit` with `vo=gpu-next`, MoltenVK, VideoToolbox, `libplacebo`, `libass`, `libdovi`, `libdav1d`) for MKV, WebM, AVI, FLV, TS, and styled ASS/SSA subtitles.
  - Rapid-tap exact seeking (`-5s` / `+5s` and frame stepping `,` / `.`), centered Play/Pause dock, 5-frame hover filmstrip scrubber, A-B looping with MP4 clip export, per-video audio & subtitle track memory, and globally persisted volume.
- **Offline Multimodal Search with Mistral Clipstral (`CoreAI`)**
  - Runs `Mistral-Multimodal-Embed-1B` locally on Apple Silicon via [`clipstral-coreai`](https://github.com/harshav167/clipstral-coreai) (`gpu-int8-block32`, `gpu-fp16`, plus optional `ane-fp16` Apple Neural Engine vision offload).
  - Indexes titles/folders, thumbnails, deduplicated scene keyframes, native 16-frame spatio-temporal video clips, and spoken subtitle quotes into a 1024-d Accelerate AMX vector store.
  - Search by natural language, drag-and-drop image, `⌘⇧V` clipboard image, "Find Similar Scene", or semantic search inside the live playback queue — clicking a match jumps straight to the timestamp.
  - Persistent search history (text, image thumbnails, and similar-video queries) with one-click clear.
- **Apple Silicon Speech, Touch ID Vault & Continuity**
  - On-device `SFSpeechRecognizer` subtitle generation with automatic quote indexing into Clipstral, plus live `AVSpeechSynthesizer` subtitle dubbing with audio ducking.
  - Touch ID Vault locking for private folders, perceptual duplicate finder (`>= 96%` cosine similarity), and Bonjour `_vids._tcp` LAN playback handoff.

## Architecture

Modular SwiftPM workspace (`Packages/VidplayerKit`, Swift 6.2 / `.swiftLanguageMode(.v6)`):

| Module | Responsibility |
| --- | --- |
| `VidplayerModels` | `Sendable` domain models for library, playback, tracks, and intelligence |
| `VidplayerDesignSystem` | Warm Obsidian theme, `AmbientCinemaGlowView`, expressive controls |
| `VidplayerPlatform` | Minimal isolated AppKit bridge (`NSOpenPanel`/bookmarks, clipboard image, Touch ID, thermal/power monitor, `DirectoryWatcher`) |
| `VidplayerData` | SwiftData persistence (`@ModelActor`), `PreferencesStore` (tracks, history, collections), `ThumbnailService`, `LanContinuityService` |
| `VidplayerPlayback` | `AVFoundationBackend`, `LibmpvBackend`, `AdaptivePlaybackController`, `HoverPreviewController`, `FilmstripService`, `ChapterAndExportService` |
| `VidplayerIntelligence` | `ClipstralEngine` (`CoreAI`), `VectorIndexActor` (Accelerate BLAS), `VisualIndexCoordinator`, `OfflineSpeechService` |
| `VidplayerFeatures` | SwiftUI `@Observable` view models and views (Library, Cinema Player, Queue, Sources/Vault, Clipstral AI Hub) |
| `VidplayerApp` | `@main` macOS `App`, menu bar `Commands`, and Finder "Open With" handling |

## Requirements & Build

- macOS 27.0+ (Apple Silicon) with Xcode 27.3+ and `xcodegen` (`brew install xcodegen`)

```bash
xcodegen generate
xcodebuild -project Vidplayer.xcodeproj -scheme Vidplayer -configuration Debug -derivedDataPath build build
open build/Build/Products/Debug/Vidplayer.app
```

## License

Apache License 2.0 — see [LICENSE](LICENSE).
