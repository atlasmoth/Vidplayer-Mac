# Vidplayer for macOS

A native macOS cinema video player built with **Swift 6 strict concurrency**, **SwiftUI**, **AVFoundation + libmpv (`MPVKit`)**, and 100% offline multimodal scene search powered by Google's **EmbeddingGemma 2 (Text-Vision 440M)** via **`LiteRT-LM`**.

## Highlights

- **Hybrid Native Playback (`AVFoundation` + `libmpv`)**
  - `AVFoundation` + `AVPlayerLayer` for hardware-accelerated MP4/MOV/M4V playback with real-time Ambient Cinema Glow sampling and lossless PNG frame capture.
  - `libmpv` (`MPVKit` with `vo=gpu-next`, MoltenVK, VideoToolbox, `libplacebo`, `libass`, `libdovi`, `libdav1d`) for MKV, WebM, AVI, FLV, TS, and styled ASS/SSA subtitles.
  - Rapid-tap exact seeking (`-5s` / `+5s` and frame stepping `,` / `.`), thumb-tracking seek preview thumbnail, A-B looping with MP4 clip export, full Cinema standalone windows (**Open in New Window**), per-video audio & subtitle track memory, and globally persisted volume.
- **Offline Multimodal Search with EmbeddingGemma 2 (`LiteRT-LM`)**
  - Runs Google's **EmbeddingGemma 2 (Text-Vision 440M · 512-d · ~388 MB)** locally on Apple Silicon Metal GPU (with CPU fallback) via a lightweight `VidplayerLiteRTLM` package wrapping `CLiteRTLM_mac.xcframework` — matching Android's exact model, prompts, and search calibration.
  - Parallel 6–8× VideoToolbox scene-aware keyframe decoding (rejecting dark/flat fades, detecting scene cuts via dHash + RGB histograms, and keeping the sharpest frame per scene), cached content-fingerprint deduplication across sources, and an Accelerate BLAS 512-d vector store with strict Locked Vault isolation.
  - **Text-first search ranking** (exact/prefix title → substring title → filename/path → semantic-only matches), drag-and-drop / `⌘⇧V` image search, **Find Similar**, and live **hover preview starting directly at the matched semantic timestamp**.
  - Native **macOS Dock icon progress bar** during indexing, model downloads, and scans, plus persistent search & watch history with filter chips and one-click clear.
- **Vidplayer Link, Gradium Phonon TTS, Apple SpeechAnalyzer & Touch ID Vault**
  - **Vidplayer Link**: Two-way LAN & Tailscale peer-to-peer streaming, remote library browsing, remote AI search, playback handoff, and remote control between macOS and Android with QR / PIN pairing.
  - On-device macOS **`SpeechAnalyzer` + `SpeechTranscriber`** offline subtitle generation with automatic spoken-quote indexing into EmbeddingGemma 2.
  - **Gradium Phonon 31M TTS** (`gradium-ai/xn-ptts`, Core ML 8 on Apple Neural Engine, <40 ms latency) for Live AI Subtitle Dubbing with automatic audio ducking.
  - Touch ID Vault locking for private folders and **Exact SHA-256 Duplicate Finder** (100% byte-identical files with canonical physical-path deduplication so overlapping folders never flag a file as a duplicate of itself).

## Architecture

Modular SwiftPM workspace (`Packages/VidplayerKit`, Swift 6.2 / `.swiftLanguageMode(.v6)`):

| Module | Responsibility |
| --- | --- |
| `VidplayerModels` | `Sendable` domain models for library, playback, tracks, intelligence, and Vidplayer Link |
| `VidplayerDesignSystem` | Warm Obsidian theme, `AmbientCinemaGlowView`, expressive controls |
| `VidplayerPlatform` | Minimal isolated AppKit bridge (`NSOpenPanel`/bookmarks, `DockProgressController`, clipboard image, Touch ID, thermal/power monitor, `DirectoryWatcher`) |
| `VidplayerData` | SwiftData persistence (`@ModelActor`), `PreferencesStore`, `ThumbnailService`, `VidplayerLinkHostServer` / `VidplayerLinkClient`, `LanContinuityService` |
| `VidplayerPlayback` | `AVFoundationBackend`, `LibmpvBackend`, `AdaptivePlaybackController`, `HoverPreviewController`, `FilmstripService`, `ChapterAndExportService` |
| `VidplayerLiteRTLM` | Lightweight local wrapper around Google's official `CLiteRTLM_mac.xcframework` (`v0.21.0`) for EmbeddingGemma 2 |
| `VidplayerPhonon` | Dynamic local framework isolating Gradium `PhononTTS` Core ML 8 + ANE runtime |
| `VidplayerIntelligence` | `EmbeddingGemmaEngine` (`LiteRT-LM`), `VectorIndexActor` (512-d Accelerate BLAS), `VisualIndexCoordinator`, `DuplicateFinderService` (exact SHA-256), `OfflineSpeechService` |
| `VidplayerFeatures` | SwiftUI `@Observable` view models and views (Library, Cinema Player, Queue, Sources/Vault, Vidplayer Link, AI Hub) |
| `VidplayerApp` | `@main` macOS `App`, multi-window Cinema scenes, menu bar `Commands`, and Finder "Open With" handling |

## Requirements & Build

- macOS 27.0+ (Apple Silicon) with Xcode 27.3+ and `xcodegen` (`brew install xcodegen`)

```bash
xcodegen generate
swift test --package-path Packages/VidplayerKit
xcodebuild -project Vidplayer.xcodeproj -scheme Vidplayer -configuration Release -derivedDataPath build build
```

## License

Apache License 2.0 — see [LICENSE](LICENSE).
