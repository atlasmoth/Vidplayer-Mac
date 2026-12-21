import Foundation
import VidplayerModels

public enum SubtitleParser {
    public static func parse(url: URL) -> [SubtitleCue] {
        guard let raw = (try? String(contentsOf: url, encoding: .utf8))
            ?? (try? String(contentsOf: url, encoding: .isoLatin1))
        else { return [] }
        return parse(text: raw)
    }

    public static func parse(text: String) -> [SubtitleCue] {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        var nextId = 1

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            guard let timingIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timingParts = lines[timingIdx].components(separatedBy: "-->")
            let endRaw = timingParts.count >= 2
                ? (timingParts[1].trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? timingParts[1])
                : ""
            guard timingParts.count >= 2,
                  let startMs = parseTimestamp(timingParts[0]),
                  let endMs = parseTimestamp(endRaw)
            else { continue }

            let bodyLines = lines.dropFirst(timingIdx + 1)
            let rawText = bodyLines.joined(separator: "\n")
            let cleaned = stripTags(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }

            cues.append(SubtitleCue(id: nextId, startMs: startMs, endMs: max(endMs, startMs + 250), text: cleaned))
            nextId += 1
        }
        return cues.sorted { $0.startMs < $1.startMs }
    }

    public static func activeCue(in cues: [SubtitleCue], atMs positionMs: Int64) -> SubtitleCue? {
        guard !cues.isEmpty, positionMs >= 0 else { return nil }
        var lo = 0
        var hi = cues.count - 1
        var lastStartBefore = -1
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            let cue = cues[mid]
            if positionMs < cue.startMs {
                hi = mid - 1
            } else {
                lastStartBefore = mid
                if positionMs <= cue.endMs {
                    return cue
                }
                lo = mid + 1
            }
        }
        if lastStartBefore >= 0 {
            let lower = max(0, lastStartBefore - 6)
            for idx in stride(from: lastStartBefore, through: lower, by: -1) {
                let cue = cues[idx]
                if positionMs >= cue.startMs && positionMs <= cue.endMs {
                    return cue
                }
            }
        }
        return nil
    }

    public static func discoverSidecars(for videoURL: URL) -> [URL] {
        guard videoURL.isFileURL else { return [] }
        let dir = videoURL.deletingLastPathComponent()
        let base = videoURL.deletingPathExtension().lastPathComponent.lowercased()
        let exts: Set<String> = ["srt", "vtt", "ass", "ssa"]
        guard let children = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return []
        }
        return children.filter { child in
            let ext = child.pathExtension.lowercased()
            guard exts.contains(ext) else { return false }
            let stem = child.deletingPathExtension().lastPathComponent.lowercased()
            return stem == base || stem.hasPrefix("\(base).")
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func parseTimestamp(_ raw: String) -> Int64? {
        let clean = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let hours: Int64
        let minutes: Int64
        let secPart: String
        if parts.count == 3 {
            guard let h = Int64(parts[0]), let m = Int64(parts[1]) else { return nil }
            hours = h
            minutes = m
            secPart = String(parts[2])
        } else {
            guard let m = Int64(parts[0]) else { return nil }
            hours = 0
            minutes = m
            secPart = String(parts[1])
        }
        guard hours >= 0, hours <= 1_000, minutes >= 0, minutes < 600,
              let seconds = Double(secPart), seconds.isFinite, seconds >= 0, seconds < 3_600
        else { return nil }
        return (hours * 3_600 + minutes * 60) * 1_000 + Int64((seconds * 1_000.0).rounded())
    }

    private static func stripTags(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\{\\\\[^}]+\\}", with: "", options: .regularExpression)
    }
}
