import SwiftUI
import VidplayerModels

public struct VisualMatchPill: View {
    public let hit: VisualSearchHit

    public init(hit: VisualSearchHit) {
        self.hit = hit
    }

    public var body: some View {
        let pct = max(1, min(99, Int((hit.score * 100).rounded())))
        let label = hit.hasTimestamp
            ? "\(VideoFormatting.duration(hit.matchedTimestampMs)) · \(pct)%"
            : "\(pct)% match"

        HStack(spacing: 4) {
            Image(systemName: "sparkles")
                .font(.system(size: 10, weight: .semibold))
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(VidplayerTheme.aiPeriwinkle)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(VidplayerTheme.aiPeriwinkleContainer.opacity(0.92))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(VidplayerTheme.aiPeriwinkle.opacity(0.32), lineWidth: 0.8)
        )
    }
}

public struct ExpressivePlayButton: View {
    public let isPlaying: Bool
    public let action: () -> Void

    public init(isPlaying: Bool, action: @escaping () -> Void) {
        self.isPlaying = isPlaying
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(Color.black.opacity(0.88))
                .frame(width: 58, height: 42)
                .background(
                    RoundedRectangle(cornerRadius: isPlaying ? 13 : 21, style: .continuous)
                        .fill(VidplayerTheme.accentPeach)
                )
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.26, dampingFraction: 0.78), value: isPlaying)
        .help(isPlaying ? "Pause (Space)" : "Play (Space)")
    }
}

public struct ExpressiveEmptyCard: View {
    public let systemImage: String
    public let title: String
    public let message: String
    public var primaryTitle: String?
    public var onPrimary: (() -> Void)?
    public var secondaryTitle: String?
    public var onSecondary: (() -> Void)?

    public init(
        systemImage: String,
        title: String,
        message: String,
        primaryTitle: String? = nil,
        onPrimary: (() -> Void)? = nil,
        secondaryTitle: String? = nil,
        onSecondary: (() -> Void)? = nil
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.primaryTitle = primaryTitle
        self.onPrimary = onPrimary
        self.secondaryTitle = secondaryTitle
        self.onSecondary = onSecondary
    }

    public var body: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(VidplayerTheme.accentPeachDeep.opacity(0.55))
                    .frame(width: 60, height: 60)
                Image(systemName: systemImage)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(VidplayerTheme.accentPeach)
            }
            Text(title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(VidplayerTheme.onSurface)
            Text(message)
                .font(.callout)
                .foregroundStyle(VidplayerTheme.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            if primaryTitle != nil || secondaryTitle != nil {
                HStack(spacing: 10) {
                    if let primaryTitle, let onPrimary {
                        Button(action: onPrimary) {
                            Text(primaryTitle)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(Color.black.opacity(0.9))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(VidplayerTheme.accentPeach))
                        }
                        .buttonStyle(.plain)
                    }
                    if let secondaryTitle, let onSecondary {
                        Button(action: onSecondary) {
                            Text(secondaryTitle)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(VidplayerTheme.onSurface)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(VidplayerTheme.surfaceHigh))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(32)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(VidplayerTheme.surfaceLow)
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .strokeBorder(VidplayerTheme.hairline, lineWidth: 1)
                )
        )
    }
}
