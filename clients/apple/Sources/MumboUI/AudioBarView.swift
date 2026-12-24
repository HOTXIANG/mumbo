import SwiftUI

/// Real-time 3-zone Canvas audio level bar ported from NeoMumble's `Preferences/AudioBarView.swift`.
public struct AudioBarView: View {
    public var level: Float
    public var lower: Float
    public var upper: Float
    public var height: CGFloat

    public init(
        level: Float,
        lower: Float = 0.08,
        upper: Float = 0.25,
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
                let safeLevel = min(1.0, max(0, CGFloat(level)))
                let safeLower = max(0, min(1, CGFloat(lower)))
                let safeUpper = max(safeLower, min(1, CGFloat(upper)))
                let lowerX = safeLower * width
                let upperX = safeUpper * width
                let levelX = safeLevel * width

                fillBand(in: &context, x: 0, width: lowerX, height: barHeight, color: .red.opacity(0.2))
                fillBand(in: &context, x: lowerX, width: upperX - lowerX, height: barHeight, color: .yellow.opacity(0.2))
                fillBand(in: &context, x: upperX, width: width - upperX, height: barHeight, color: .green.opacity(0.2))

                fillBand(in: &context, x: 0, width: min(lowerX, levelX), height: barHeight, color: .red)
                fillBand(in: &context, x: lowerX, width: min(max(levelX - lowerX, 0), upperX - lowerX), height: barHeight, color: .yellow)
                fillBand(in: &context, x: upperX, width: max(levelX - upperX, 0), height: barHeight, color: .green)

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
