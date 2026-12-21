import AppKit
import SwiftUI
import VidplayerFeatures

@MainActor
final class VidplayerAppDelegate: NSObject, NSApplicationDelegate {
    var onOpenURLs: (([URL]) -> Void)?
    private var pendingURLs: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        if let onOpenURLs {
            onOpenURLs(urls)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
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
    @State private var container = AppContainer()

    var body: some Scene {
        WindowGroup("Vidplayer") {
            VidplayerRootView(container: container)
                .frame(minWidth: 980, minHeight: 640)
                .onOpenURL { url in
                    container.handleExternalURLs([url])
                }
                .onAppear {
                    appDelegate.onOpenURLs = { [container] urls in
                        container.handleExternalURLs(urls)
                    }
                    let queued = appDelegate.drainPendingURLs()
                    if !queued.isEmpty {
                        container.handleExternalURLs(queued)
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Video Folder…") {
                    container.addFolder()
                }
                .keyboardShortcut("o", modifiers: [.command])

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
                .keyboardShortcut("a", modifiers: [.command])

                Button("Refresh Sources") {
                    Task { await container.libraryVM.syncAllSources() }
                }
                .keyboardShortcut("r", modifiers: [.command])

                Divider()

                Button("Sources, Vault & Duplicates…") {
                    container.showingSourcesSheet = true
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button("Mistral Clipstral AI Hub…") {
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
                .keyboardShortcut(" ", modifiers: [])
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

                Button("Float on Top (Mini-Player)") {
                    container.playerVM.toggleAlwaysOnTop()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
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

        Settings {
            VidplayerSettingsView(container: container)
        }
    }
}
