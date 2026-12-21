import SwiftUI

public struct AmbientGlowPalette: Hashable, Sendable {
    public let leftRed: Double
    public let leftGreen: Double
    public let leftBlue: Double
    public let rightRed: Double
    public let rightGreen: Double
    public let rightBlue: Double

    public static let defaultWarm = AmbientGlowPalette(
        leftRed: 0.32, leftGreen: 0.18, leftBlue: 0.11,
        rightRed: 0.16, rightGreen: 0.14, rightBlue: 0.28
    )

    public init(
        leftRed: Double, leftGreen: Double, leftBlue: Double,
        rightRed: Double, rightGreen: Double, rightBlue: Double
    ) {
        self.leftRed = leftRed
        self.leftGreen = leftGreen
        self.leftBlue = leftBlue
        self.rightRed = rightRed
        self.rightGreen = rightGreen
        self.rightBlue = rightBlue
    }

    public var leftColor: Color { Color(red: leftRed, green: leftGreen, blue: leftBlue) }
    public var rightColor: Color { Color(red: rightRed, green: rightGreen, blue: rightBlue) }
}

public struct AmbientCinemaGlowView: View {
    public let palette: AmbientGlowPalette

    public init(palette: AmbientGlowPalette) {
        self.palette = palette
    }

    public var body: some View {
        ZStack {
            Color.black
            LinearGradient(
                colors: [
                    palette.leftColor.opacity(0.55),
                    Color(red: 0.025, green: 0.03, blue: 0.04),
                    palette.rightColor.opacity(0.55),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            RadialGradient(
                colors: [palette.leftColor.opacity(0.35), .clear],
                center: .topLeading,
                startRadius: 20,
                endRadius: 640
            )
            RadialGradient(
                colors: [palette.rightColor.opacity(0.35), .clear],
                center: .bottomTrailing,
                startRadius: 20,
                endRadius: 640
            )
        }
        .animation(.easeInOut(duration: 1.2), value: palette)
        .ignoresSafeArea()
    }
}
