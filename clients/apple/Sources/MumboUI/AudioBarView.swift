import MumboCore
import SwiftUI

/// Real-time 3-zone Canvas audio level bar ported from NeoMumble's `Preferences/AudioBarView.swift`.
/// Level and threshold values use the shared normalized logarithmic dBFS scale
/// (`[-60.0 dBFS, 0.0 dBFS]` -> `[0.0, 1.0]`).
public struct AudioBarView: View {
    public var level: Float
    public var lower: Float
    public var upper: Float
    public var height: CGFloat

    public init(
        level: Float,
        lower: Float = MumboVADConfiguration.defaultLowerThreshold,
        upper: Float = MumboVADConfiguration.defaultUpperThreshold,
        height: CGFloat = 24
    ) {
        self.level = level
        self.lower = lower
        self.upper = upper
        self.height = height
    }

    public var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                let width = size.width
                let barHeight = size.height
                let finiteLevel = level.isFinite ? level : 0
                let finiteLower = lower.isFinite ? lower : 0
                let finiteUpper = upper.isFinite ? upper : 1
                let safeLevel = min(1.0, max(0, CGFloat(finiteLevel)))
                let safeLower = max(0, min(1, CGFloat(finiteLower)))
                let safeUpper = max(safeLower, min(1, CGFloat(finiteUpper)))
                let lowerX = safeLower * width
                let upperX = safeUpper * width
                let levelX = safeLevel * width

                fillBand(in: &context, x: 0, width: lowerX, height: barHeight, color: .red.opacity(0.2))
                fillBand(in: &context, x: lowerX, width: upperX - lowerX, height: barHeight, color: .yellow.opacity(0.2))
                fillBand(in: &context, x: upperX, width: width - upperX, height: barHeight, color: .green.opacity(0.2))

                fillBand(in: &context, x: 0, width: min(lowerX, levelX), height: barHeight, color: .red)
                fillBand(in: &context, x: lowerX, width: min(max(levelX - lowerX, 0), upperX - lowerX), height: barHeight, color: .yellow)
                fillBand(in: &context, x: upperX, width: max(levelX - upperX, 0), height: barHeight, color: .green)

                if safeLevel > 0.005 {
                    let indicatorWidth: CGFloat = min(2, max(1, width))
                    let indicatorX = max(0, min(width - indicatorWidth, levelX - indicatorWidth))
                    fillBand(in: &context, x: indicatorX, width: indicatorWidth, height: barHeight, color: .white.opacity(0.75))
                }

                fillBand(in: &context, x: lowerX, width: 2, height: barHeight, color: .primary.opacity(0.5))
                fillBand(in: &context, x: upperX, width: 2, height: barHeight, color: .primary.opacity(0.5))
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }

    private func fillBand(
        in context: inout GraphicsContext,
        x: CGFloat,
        width: CGFloat,
        height: CGFloat,
        color: Color
    ) {
        guard width > 0 else { return }
        context.fill(
            Path(CGRect(x: x, y: 0, width: width, height: height)),
            with: .color(color)
        )
    }
}
