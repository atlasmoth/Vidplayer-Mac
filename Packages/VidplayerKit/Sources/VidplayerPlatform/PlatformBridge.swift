import AppKit
import CoreAudio
import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import LocalAuthentication
import UniformTypeIdentifiers
import VidplayerModels

@MainActor
public enum FolderPickerBridge {
    public struct PickedFolder: Sendable {
        public let url: URL
        public let bookmarkData: Data?
        public let sourceType: MediaSourceType
    }

    public static func pickFolder() -> PickedFolder? {
        let panel = NSOpenPanel()
        panel.title = "Choose Video Folder or Drive"
        panel.message = "Pick any local folder, Downloads, Movies, external USB/SD drive, or mounted SMB/NAS share."
        panel.prompt = "Add Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }

        let bookmark = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        return inspectFolderURL(url, bookmarkData: bookmark)
    }

    public static func inspectFolderURL(_ url: URL, bookmarkData: Data? = nil) -> PickedFolder {
        let bm = bookmarkData ?? (try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ))
        let values = try? url.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeIsLocalKey])
        let sourceType: MediaSourceType = if values?.volumeIsLocal == false {
            .smbMount
        } else if values?.volumeIsRemovable == true || url.path.hasPrefix("/Volumes/") {
            .externalVolume
        } else {
            .localFolder
        }
        return PickedFolder(url: url, bookmarkData: bm, sourceType: sourceType)
    }

    public static func pickImageURL() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Search Videos by Photo"
        panel.prompt = "Search"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image, .png, .jpeg, .heic, .webP]
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    public static func pickSubtitleURL() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Load External Subtitle"
        panel.prompt = "Load"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "srt") ?? .plainText,
            UTType(filenameExtension: "vtt") ?? .plainText,
            UTType(filenameExtension: "ass") ?? .plainText,
            UTType(filenameExtension: "ssa") ?? .plainText,
            .plainText,
        ]
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    public static func pickVideoExportDestination(suggestedName: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export Video Clip"
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = [.mpeg4Movie]
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    public static func pickShaderURL() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Load Custom GLSL Video Shader"
        panel.prompt = "Load Shader"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "glsl") ?? .plainText,
            UTType(filenameExtension: "hook") ?? .plainText,
            .plainText,
        ]
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    public static func resolveBookmark(_ bookmarkData: Data) -> URL? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        _ = url.startAccessingSecurityScopedResource()
        return url
    }
}

@MainActor
public enum ClipboardImageBridge {
    public static func readClipboardImage() -> CGImage? {
        let pb = NSPasteboard.general
        if let image = NSImage(pasteboard: pb) {
            var rect = CGRect(origin: .zero, size: image.size)
            if let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
                return cg
            }
        }
        if let urls = pb.readObjects(forClasses: [NSURL.self]) as? [URL],
           let first = urls.first,
           let img = NSImage(contentsOf: first)
        {
            var rect = CGRect(origin: .zero, size: img.size)
            return img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
        return nil
    }
}

public enum TouchIDVault {
    public static func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return true
        }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }
}

public enum PowerThermalMonitor {
    public static var thermalState: ProcessInfo.ThermalState {
        ProcessInfo.processInfo.thermalState
    }

    public static var isSevereThermal: Bool {
        let state = ProcessInfo.processInfo.thermalState
        return state == .serious || state == .critical
    }

    public static var isModerateThermal: Bool {
        ProcessInfo.processInfo.thermalState == .fair
    }

    public static var isPluggedIn: Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as String?
        else {
            return true
        }
        return type == kIOPSACPowerValue
    }
}

@MainActor
public final class DisplaySleepAssertion {
    private var assertionID: IOPMAssertionID = 0
    private var isActive = false

    public init() {}

    public func setPreventSleep(_ prevent: Bool, reason: String = "Vidplayer video playback") {
        if prevent && !isActive {
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason as CFString,
                &assertionID
            )
            isActive = (result == kIOReturnSuccess)
        } else if !prevent && isActive {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            isActive = false
        }
    }
}

public final class DirectoryWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ebuka.vidplayer.dirwatcher", qos: .utility)
    private var sources: [DispatchSourceFileSystemObject] = []

    public init() {}

    public func watch(urls: [URL], onChange: @escaping @Sendable () -> Void) {
        stop()
        for url in urls {
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .extend],
                queue: queue
            )
            source.setEventHandler(handler: onChange)
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    public func stop() {
        for source in sources {
            source.cancel()
        }
        sources.removeAll()
    }

    deinit {
        stop()
    }
}

@MainActor
public final class WindowBridge {
    public static let shared = WindowBridge()
    private var cursorIsHidden = false

    private init() {}

    public var isNativeFullScreen: Bool {
        activeWindow?.styleMask.contains(.fullScreen) ?? false
    }

    public func toggleNativeFullScreen() {
        activeWindow?.toggleFullScreen(nil)
    }

    public func exitNativeFullScreenIfNeeded() {
        if isNativeFullScreen {
            activeWindow?.toggleFullScreen(nil)
        }
    }

    public func setAlwaysOnTop(_ enabled: Bool) {
        guard let window = activeWindow else { return }
        window.level = enabled ? .floating : .normal
        if enabled {
            window.collectionBehavior.insert(.canJoinAllSpaces)
        } else {
            window.collectionBehavior.remove(.canJoinAllSpaces)
        }
    }

    public func setCursorHidden(_ hidden: Bool) {
        if hidden && !cursorIsHidden {
            NSCursor.hide()
            cursorIsHidden = true
        } else if !hidden && cursorIsHidden {
            NSCursor.unhide()
            cursorIsHidden = false
        }
    }

    public func configureMainWindowAppearance() {
        guard let window = activeWindow else { return }
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(red: 0.047, green: 0.047, blue: 0.063, alpha: 1.0)
        window.isMovableByWindowBackground = false
    }

    private var activeWindow: NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible })
    }
}

public enum FileTrashBridge {
    @discardableResult
    public static func moveToTrash(url: URL) -> Bool {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            return true
        } catch {
            return false
        }
    }
}

public enum SiblingQueueResolver {
    public static func siblingVideos(around fileURL: URL) -> [VideoItem] {
        let dir = fileURL.deletingLastPathComponent()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { VideoItem.supportedVideoExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { url in
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
                return VideoItem(
                    id: "external_\(url.standardizedFileURL.path.hashValue)",
                    sourceId: "external",
                    fileName: url.lastPathComponent,
                    title: VideoFormatting.title(from: url.lastPathComponent),
                    urlString: url.absoluteString,
                    sizeBytes: Int64(vals?.fileSize ?? 0),
                    createdAt: vals?.creationDate ?? .now,
                    modifiedAt: vals?.contentModificationDate ?? .now,
                    fileExtension: url.pathExtension.lowercased(),
                    relativePath: url.lastPathComponent
                )
            }
    }
}

public enum AudioDeviceBridge {
    public static func outputDevices() -> [AudioOutputDevice] {
        var defaultID = AudioDeviceID(0)
        var defaultSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            0,
            nil,
            &defaultSize,
            &defaultID
        )

        var propSize: UInt32 = 0
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize) == noErr,
              propSize > 0
        else { return [] }

        let count = Int(propSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &propSize, &deviceIDs) == noErr else {
            return []
        }

        var results: [AudioOutputDevice] = []
        for id in deviceIDs {
            var streamSize: UInt32 = 0
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = AudioObjectGetPropertyDataSize(id, &streamAddr, 0, nil, &streamSize)
            guard status == noErr, streamSize > 0 else { continue }

            let name = copyStringProperty(deviceID: id, selector: kAudioObjectPropertyName) ?? "Audio Output"
            let uid = copyStringProperty(deviceID: id, selector: kAudioDevicePropertyDeviceUID) ?? "\(id)"
            results.append(AudioOutputDevice(deviceID: id, uid: uid, name: name, isDefault: id == defaultID))
        }
        return results
    }

    private static func copyStringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value) == noErr,
              let str = value?.takeRetainedValue()
        else { return nil }
        return str as String
    }
}

@MainActor
public final class PlayerScrollMonitor {
    private var monitor: Any?

    public init() {}

    public func start(
        onHorizontalDelta: @escaping @MainActor (CGFloat) -> Void,
        onVerticalDelta: @escaping @MainActor (CGFloat) -> Void
    ) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            // Only intercept trackpad/mouse wheel when not scrolling inside a sidebar/popover scroll view
            if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) && abs(event.scrollingDeltaX) > 1.5 {
                let dx = event.scrollingDeltaX
                Task { @MainActor in onHorizontalDelta(dx) }
            } else if abs(event.scrollingDeltaY) > 1.5 && event.modifierFlags.contains(.option) {
                let dy = event.scrollingDeltaY
                Task { @MainActor in onVerticalDelta(dy) }
            }
            return event
        }
    }

    public func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}

/// Manages a native macOS Dock icon progress bar (`NSApplication.shared.dockTile`)
/// across multiple concurrent background operations (indexing, model downloads, scans).
@MainActor
public final class DockProgressController {
    public static let shared = DockProgressController()

    private struct TaskEntry {
        var progress: Double? // nil = indeterminate
    }

    private var activeTasks: [String: TaskEntry] = [:]
    private var lastRenderedProgress: Double?
    private var lastRenderedIndeterminate: Bool = false
    private var lastRenderTime: Date = .distantPast
    private var dockView: DockProgressTileView?

    private init() {}

    /// Updates or registers a background task's progress in `[0, 1]` (or `nil` for indeterminate).
    public func update(taskId: String, progress: Double?, active: Bool = true) {
        guard active else {
            clear(taskId: taskId)
            return
        }
        let clamped = progress.map { min(max($0, 0.0), 1.0) }
        activeTasks[taskId] = TaskEntry(progress: clamped)
        refreshDockTile(force: false)
    }

    /// Removes a completed/cancelled task; restores the standard app icon when no tasks remain.
    public func clear(taskId: String) {
        guard activeTasks.removeValue(forKey: taskId) != nil else { return }
        refreshDockTile(force: true)
    }

    /// Clears all active tasks and restores the default app icon immediately.
    public func clearAll() {
        guard !activeTasks.isEmpty || dockView != nil else { return }
        activeTasks.removeAll()
        refreshDockTile(force: true)
    }

    private func refreshDockTile(force: Bool) {
        guard let app = NSApp else { return }
        let dockTile = app.dockTile

        guard !activeTasks.isEmpty else {
            if dockTile.contentView != nil || dockView != nil {
                dockTile.contentView = nil
                dockTile.display()
                dockView = nil
                lastRenderedProgress = nil
                lastRenderedIndeterminate = false
            }
            return
        }

        // Prefer determinate tasks (average if multiple); fall back to indeterminate.
        let determinates = activeTasks.values.compactMap(\.progress)
        let aggregateProgress: Double? = determinates.isEmpty
            ? nil
            : determinates.reduce(0, +) / Double(determinates.count)
        let isIndeterminate = aggregateProgress == nil

        let now = Date.now
        if !force && dockView != nil && isIndeterminate == lastRenderedIndeterminate {
            if let cur = aggregateProgress, let prev = lastRenderedProgress {
                if abs(cur - prev) < 0.005 && now.timeIntervalSince(lastRenderTime) < 0.25 {
                    return
                }
            } else if now.timeIntervalSince(lastRenderTime) < 0.25 {
                return
            }
        }

        let size = dockTile.size
        let view: DockProgressTileView
        if let existing = dockView, existing.frame.size == size {
            view = existing
        } else {
            view = DockProgressTileView(frame: NSRect(origin: .zero, size: size))
            dockView = view
        }
        view.iconImage = app.applicationIconImage
        view.progress = aggregateProgress
        if dockTile.contentView !== view {
            dockTile.contentView = view
        }
        view.needsDisplay = true
        dockTile.display()

        lastRenderedProgress = aggregateProgress
        lastRenderedIndeterminate = isIndeterminate
        lastRenderTime = now
    }
}

private final class DockProgressTileView: NSView {
    var iconImage: NSImage?
    var progress: Double?

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let bounds = self.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }

        if let iconImage {
            iconImage.draw(
                in: bounds,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0
            )
        }

        let barHeight = max(12, bounds.height * 0.12)
        let horizontalInset = bounds.width * 0.08
        let bottomInset = bounds.height * 0.08
        let trackRect = NSRect(
            x: horizontalInset,
            y: bottomInset,
            width: bounds.width - horizontalInset * 2,
            height: barHeight
        )
        let trackRadius = barHeight * 0.5

        // High-contrast translucent dark capsule track (readable on light & dark docks)
        let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: trackRadius, yRadius: trackRadius)
        NSColor(white: 0.06, alpha: 0.86).setFill()
        trackPath.fill()

        NSColor(white: 1.0, alpha: 0.28).setStroke()
        trackPath.lineWidth = max(1.0, bounds.height * 0.01)
        trackPath.stroke()

        // Inner progress bar fill
        let innerPad = max(2.0, barHeight * 0.18)
        let innerMaxWidth = max(0, trackRect.width - innerPad * 2)
        let innerHeight = max(4.0, trackRect.height - innerPad * 2)
        let innerRadius = innerHeight * 0.5

        let fillRect: NSRect
        if let progress {
            let clamped = min(max(progress, 0.0), 1.0)
            let fillWidth = max(innerHeight, innerMaxWidth * CGFloat(clamped))
            fillRect = NSRect(
                x: trackRect.minX + innerPad,
                y: trackRect.minY + innerPad,
                width: min(innerMaxWidth, fillWidth),
                height: innerHeight
            )
        } else {
            // Indeterminate centered capsule segment
            let segWidth = innerMaxWidth * 0.35
            fillRect = NSRect(
                x: trackRect.minX + innerPad + (innerMaxWidth - segWidth) * 0.5,
                y: trackRect.minY + innerPad,
                width: segWidth,
                height: innerHeight
            )
        }

        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: innerRadius, yRadius: innerRadius)
        NSColor.controlAccentColor.setFill()
        fillPath.fill()
    }
}
