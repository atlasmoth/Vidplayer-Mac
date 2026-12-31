import AppKit
import SwiftUI
import VidplayerFeatures

@MainActor
final class VidplayerAppDelegate: NSObject, NSApplicationDelegate {
    var onOpenURLs: (([URL]) -> Void)?
    var onWillTerminate: (() -> Void)?
    private var pendingURLs: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        if let onOpenURLs {
            onOpenURLs(urls)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }

    func drainPendingURLs() -> [URL] {
        let copy = pendingURLs
        pendingURLs.removeAll()
        return copy
    }
}

@main
struct VidplayerApp: App {
    @NSApplicationDelegateAdaptor(VidplayerAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @State private var container = AppContainer()

    var body: some Scene {
        Window("Vidplayer", id: "main") {
            VidplayerRootView(container: container)
                .frame(minWidth: 980, minHeight: 640)
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onOpenURL { url in
                    container.handleExternalURLs([url])
                }
                .onAppear {
                    appDelegate.onOpenURLs = { [container] urls in
                        container.handleExternalURLs(urls)
                    }
                    appDelegate.onWillTerminate = { [container] in
                        container.handleWillTerminate()
                    }
                    let queued = appDelegate.drainPendingURLs()
                    if !queued.isEmpty {
                        container.handleExternalURLs(queued)
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Video Folder…") {
                    container.addFolder()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Open Network Stream / Server…") {
                    container.showingNetworkSheet = true
                }
                .keyboardShortcut("u", modifiers: [.command])

                Button("Search by Image…") {
                    if container.isPlayerPresented { container.closePlayer() }
                    container.libraryVM.pickAndSearchByImage()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Button("Paste Image to Search") {
                    container.pasteImageToSearch()
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            }

            CommandMenu("Library") {
                Button("Focus Search / Scene Search") {
                    if container.isPlayerPresented {
                        container.playerVM.activePopover = .inVideoSearch
                    } else {
                        container.libraryVM.searchFocusRequestID = UUID()
                    }
                }
                .keyboardShortcut("f", modifiers: [.command])

                Button("Select All Videos") {
                    if !container.isPlayerPresented {
                        container.libraryVM.selectAllDisplayed()
                    }
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])

                Button("Refresh Sources") {
                    Task { await container.libraryVM.syncAllSources() }
                }
                .keyboardShortcut("r", modifiers: [.command])

                Divider()

                Button("Vidplayer Link…") {
                    container.showingLinkSheet = true
                }
                .keyboardShortcut("l", modifiers: [.command])

                Button("Sources, Vault & Duplicates…") {
                    container.showingSourcesSheet = true
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button("AI Hub…") {
                    container.showingAIHubSheet = true
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            }

            CommandMenu("Playback") {
                Button("Play / Pause") {
                    if container.isPlayerPresented {
                        container.playerVM.togglePlayPause()
                    }
                }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(!container.isPlayerPresented)

                Button("Rewind 5 Seconds") {
                    container.playerVM.seekBackward()
                }
                .keyboardShortcut(.leftArrow, modifiers: [.command])
                .disabled(!container.isPlayerPresented)

                Button("Forward 5 Seconds") {
                    container.playerVM.seekForward()
                }
                .keyboardShortcut(.rightArrow, modifiers: [.command])
                .disabled(!container.isPlayerPresented)

                Divider()

                Button("Picture in Picture / Float on Top") {
                    container.playerVM.toggleNativePiP()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!container.isPlayerPresented)

                Button("Media Info HUD") {
                    container.playerVM.toggleMediaInfoHUD()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(!container.isPlayerPresented)

                Button("Subtitle CueJump Sidebar") {
                    container.playerVM.toggleTranscriptSidebar()
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(!container.isPlayerPresented)

                Button("Toggle Native Fullscreen") {
                    container.playerVM.toggleNativeFullScreen()
                }
                .keyboardShortcut("f", modifiers: [.control, .command])
                .disabled(!container.isPlayerPresented)

                Button("Toggle Queue Sidebar") {
                    container.playerVM.toggleQueueSidebar()
                }
                .keyboardShortcut("q", modifiers: [.command, .option])
                .disabled(!container.isPlayerPresented)

                Button("Toggle Theater / Edge-to-Edge") {
                    container.playerVM.toggleDisplayMode()
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!container.isPlayerPresented)
            }
        }

        WindowGroup("Vidplayer Window", id: "standalone-player", for: String.self) { $urlString in
            if let urlString {
                StandalonePlayerWindowView(container: container, urlString: urlString)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 660)

        Settings {
            VidplayerSettingsView(container: container)
        }

        MenuBarExtra("Vidplayer", systemImage: container.playbackController.isPlaying ? "play.circle.fill" : "play.circle") {
            if let video = container.playerVM.currentVideo {
                Text(video.title)
                    .font(.headline)
                Divider()
                Button(container.playbackController.isPlaying ? "Pause" : "Play") {
                    container.playerVM.togglePlayPause()
                }
                Button("Rewind 5s") { container.playerVM.seekBackward() }
                Button("Forward 5s") { container.playerVM.seekForward() }
                Button("Next Video") { container.playerVM.playNext() }
                Button("Previous Video") { container.playerVM.playPrevious() }
                Divider()
            } else {
                Text("Vidplayer — Idle")
                Divider()
            }
            Button("Show Vidplayer") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            Button("Open Network Stream…") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
                container.showingNetworkSheet = true
            }
            Divider()
            Button("Quit Vidplayer") {
                container.stopAllPlayback()
                NSApp.terminate(nil)
            }
        }
    }
}
