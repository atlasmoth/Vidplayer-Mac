import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VidplayerModels

public actor PreferencesStore {
    private let rootDir: URL
    private let prefsURL: URL
    private let tracksURL: URL
    private let collectionsURL: URL
    private let historyURL: URL
    public let historyImagesDir: URL

    private var cachedPreferences: AppPreferences
    private var cachedTrackSelections: [String: VideoTrackSelection]
    private var cachedCollections: [SmartCollection]
    private var cachedHistory: [SearchHistoryEntry]

    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }()
    private let decoder = JSONDecoder()

    public init(appSupportSubfolder: String = "Vidplayer") {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent(appSupportSubfolder, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        self.rootDir = dir
        self.prefsURL = dir.appendingPathComponent("preferences.json")
        self.tracksURL = dir.appendingPathComponent("track_selections.json")
        self.collectionsURL = dir.appendingPathComponent("smart_collections.json")
        self.historyURL = dir.appendingPathComponent("search_history.json")
        self.historyImagesDir = dir.appendingPathComponent("search_history_images", isDirectory: true)
        try? FileManager.default.createDirectory(at: historyImagesDir, withIntermediateDirectories: true)

        self.cachedPreferences = (try? Data(contentsOf: prefsURL)).flatMap {
            try? JSONDecoder().decode(AppPreferences.self, from: $0)
        } ?? AppPreferences()

        self.cachedTrackSelections = (try? Data(contentsOf: tracksURL)).flatMap {
            try? JSONDecoder().decode([String: VideoTrackSelection].self, from: $0)
        } ?? [:]

        self.cachedCollections = (try? Data(contentsOf: collectionsURL)).flatMap {
            try? JSONDecoder().decode([SmartCollection].self, from: $0)
        } ?? []

        self.cachedHistory = (try? Data(contentsOf: historyURL)).flatMap {
            try? JSONDecoder().decode([SearchHistoryEntry].self, from: $0)
        } ?? []
    }

    public func loadPreferences() -> AppPreferences {
        cachedPreferences
    }

    public func updatePreferences(_ mutate: @Sendable (inout AppPreferences) -> Void) -> AppPreferences {
        mutate(&cachedPreferences)
        writeJSON(cachedPreferences, to: prefsURL)
        return cachedPreferences
    }

    public func trackSelection(for videoId: String) -> VideoTrackSelection? {
        cachedTrackSelections[videoId]
    }

    public func saveTrackSelection(
        for videoId: String,
        mutate: @Sendable (inout VideoTrackSelection) -> Void
    ) {
        var selection = cachedTrackSelections[videoId] ?? VideoTrackSelection()
        mutate(&selection)
        selection.updatedAt = .now
        cachedTrackSelections[videoId] = selection
        if cachedTrackSelections.count > 600 {
            let trimmed = cachedTrackSelections
                .sorted { $0.value.updatedAt > $1.value.updatedAt }
                .prefix(600)
            cachedTrackSelections = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        writeJSON(cachedTrackSelections, to: tracksURL)
    }

    public func loadSmartCollections() -> [SmartCollection] {
        cachedCollections
    }

    public func addSmartCollection(name: String, queryText: String) -> [SmartCollection] {
        let cleanQuery = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else { return cachedCollections }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let created = SmartCollection(name: cleanName.isEmpty ? cleanQuery : cleanName, queryText: cleanQuery)
        cachedCollections.insert(created, at: 0)
        writeJSON(cachedCollections, to: collectionsURL)
        return cachedCollections
    }

    public func deleteSmartCollection(id: String) -> [SmartCollection] {
        cachedCollections.removeAll { $0.id == id }
        writeJSON(cachedCollections, to: collectionsURL)
        return cachedCollections
    }

    public func loadSearchHistory() -> [SearchHistoryEntry] {
        cachedHistory
    }

    public func recordSearchHistory(_ entry: SearchHistoryEntry) -> [SearchHistoryEntry] {
        let previous = cachedHistory
        let filtered = previous.filter { existing in
            switch entry.kind {
            case .text:
                if existing.kind == .text, let q = entry.queryText, let oldQ = existing.queryText {
                    if oldQ.caseInsensitiveCompare(q) == .orderedSame { return false }
                    let delta = entry.createdAt.timeIntervalSince(existing.createdAt)
                    if delta >= 0 && delta <= 6.0 && q.lowercased().hasPrefix(oldQ.lowercased()) {
                        return false
                    }
                }
                return true
            case .video:
                return !(existing.kind == .video && existing.videoId == entry.videoId)
            case .image:
                return !(existing.kind == .image && existing.imagePath != nil && existing.imagePath == entry.imagePath)
            }
        }
        cachedHistory = Array(([entry] + filtered).prefix(25))
        let keptPaths = Set(cachedHistory.compactMap(\.imagePath))
        for old in previous where old.kind == .image {
            if let path = old.imagePath, !keptPaths.contains(path), path.hasPrefix(historyImagesDir.path) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        writeJSON(cachedHistory, to: historyURL)
        return cachedHistory
    }

    public func removeSearchHistoryEntry(id: String) -> [SearchHistoryEntry] {
        for removed in cachedHistory where removed.id == id && removed.kind == .image {
            if let path = removed.imagePath, path.hasPrefix(historyImagesDir.path) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
        cachedHistory.removeAll { $0.id == id }
        writeJSON(cachedHistory, to: historyURL)
        return cachedHistory
    }

    public func clearSearchHistory() -> [SearchHistoryEntry] {
        cachedHistory = []
        writeJSON(cachedHistory, to: historyURL)
        try? FileManager.default.removeItem(at: historyImagesDir)
        try? FileManager.default.createDirectory(at: historyImagesDir, withIntermediateDirectories: true)
        return []
    }

    public func persistHistoryImage(_ cgImage: CGImage) -> String? {
        try? FileManager.default.createDirectory(at: historyImagesDir, withIntermediateDirectories: true)
        let outURL = historyImagesDir.appendingPathComponent("img_\(UUID().uuidString.prefix(12)).jpg")
        guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.85,
            kCGImageDestinationImageMaxPixelSize: 320,
        ]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return outURL.path
    }

    public func persistHistoryImage(from url: URL) -> String? {
        if url.isFileURL && url.path.hasPrefix(historyImagesDir.path) && FileManager.default.fileExists(atPath: url.path) {
            return url.path
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }
        return persistHistoryImage(cg)
    }

    private func writeJSON<T: Encodable>(_ value: T, to url: URL) {
        if let data = try? encoder.encode(value) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
