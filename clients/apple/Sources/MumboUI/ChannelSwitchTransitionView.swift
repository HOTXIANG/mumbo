import MumboCore
import SwiftUI

/// Centralized layout, material, color, and motion tokens for channel switch transition UX.
/// Mirrored in `docs/ui-reference/channel-switch-transition/README.md` for cross-platform replication.
public enum ChannelSwitchVisualTokens {
    public static let progressBarHeight: CGFloat = 2.5
    public static let progressTrackOpacityLight: Double = 0.10
    public static let progressTrackOpacityDark: Double = 0.16
    public static let shimmerWidthFraction: CGFloat = 0.32
    public static let shimmerPeakOpacity: Double = 0.55
    public static let shimmerDuration: Double = 1.10

    public static let capsuleCornerRadius: CGFloat = 12.0
    public static let capsulePaddingHorizontal: CGFloat = 10.0
    public static let capsulePaddingVertical: CGFloat = 5.0
    public static let capsuleSpacing: CGFloat = 6.0

    public static let rowSpinnerSize: CGFloat = 13.0
    public static let rowSpinnerLineWidth: CGFloat = 1.75
    public static let rowHighlightCornerRadius: CGFloat = TintedGlassRowModifier.defaultCornerRadius

    public static let progressSpringResponse: Double = 0.28
    public static let progressSpringDamping: Double = 0.86
    public static let transitionFadeDuration: Double = 0.16
}

/// Pure, offline-testable presentation helpers for channel switch transition components.
public enum ChannelSwitchPresentation {
    /// Returns the concise user-facing text for the status capsule using the channel display name
    /// (never the raw LiveKit `roomName` slug).
    public static func statusText(for transition: ChannelSwitchTransition) -> String? {
        switch transition.status {
        case .idle:
            return nil
        case .switching:
            let phaseText = transition.phase?.statusLabel ?? "Switching…"
            if let channelName = transition.displayChannelName {
                return "\(phaseText) \(channelName)"
            }
            return phaseText
        case .failed:
            if let message = transition.failureMessage, !message.isEmpty {
                return message
            }
            if let channelName = transition.displayChannelName {
                return "Couldn't switch to \(channelName)"
            }
            return "Channel switch failed"
        }
    }

    /// Returns the phase label displayed separately alongside the channel display name.
    public static func phaseLabel(for transition: ChannelSwitchTransition) -> String? {
        guard transition.isSwitching else { return nil }
        return transition.phase?.statusLabel ?? "Switching…"
    }

    /// Returns the VoiceOver summary for the active or failed transition.
    public static func accessibilitySummary(for transition: ChannelSwitchTransition) -> String? {
        transition.accessibilityAnnouncement
    }

    /// Returns `true` only when a switch is active and Reduce Motion is disabled.
    public static func shouldAnimateShimmer(for transition: ChannelSwitchTransition, reduceMotion: Bool) -> Bool {
        !reduceMotion && transition.isSwitching
    }

    /// Returns `true` when spring/slide transitions should be used instead of opacity-only fallback.
    public static func shouldUseSpringMotion(reduceMotion: Bool) -> Bool {
        !reduceMotion
    }

    /// Clamped progress value safe for SwiftUI layout calculations.
    public static func effectiveProgress(for transition: ChannelSwitchTransition) -> Double {
        ChannelSwitchTransition.clampProgress(transition.progress)
    }

    /// Semantic tint color used by the progress bar and row indicator.
    public static func tintColor(for transition: ChannelSwitchTransition) -> Color {
        switch transition.status {
        case .idle:
            return .clear
        case .switching:
            return .accentColor
        case .failed:
            return .orange
        }
    }

    /// Disables the Join Voice button only when coarse loading is active or when the user is
    /// already switching to this exact channel — allowing latest-wins superseding clicks to others.
    public static func isJoinButtonDisabled(
        channelID: String,
        transition: ChannelSwitchTransition,
        isLoading: Bool
    ) -> Bool {
        isLoading || transition.isTargeting(channelID: channelID)
    }

    /// Percentage string for VoiceOver value reporting on the hairline progress bar.
    public static func accessibilityProgressValue(for transition: ChannelSwitchTransition) -> String {
        "\(Int((effectiveProgress(for: transition) * 100.0).rounded())) percent"
    }
}

/// Hairline (`2.5 pt`) animated progress indicator overlaid on the channel voice header bar.
/// Falls back to deterministic direct fill and opacity-only transitions when Reduce Motion is enabled.
public struct ChannelSwitchProgressBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    public let transition: ChannelSwitchTransition
    @State private var shimmerPhase: CGFloat = -1.0

    public init(transition: ChannelSwitchTransition) {
        self.transition = transition
    }

    public var body: some View {
        let isVisible = !transition.isIdle
        let progress = ChannelSwitchPresentation.effectiveProgress(for: transition)
        let tint = ChannelSwitchPresentation.tintColor(for: transition)
        let trackOpacity = colorScheme == .light
            ? ChannelSwitchVisualTokens.progressTrackOpacityLight
            : ChannelSwitchVisualTokens.progressTrackOpacityDark

        GeometryReader { proxy in
            let totalWidth = max(0, proxy.size.width)
            let fillWidth = totalWidth * CGFloat(progress)
            let shimmerWidth = max(24, totalWidth * ChannelSwitchVisualTokens.shimmerWidthFraction)

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(trackOpacity))

                Capsule(style: .continuous)
                    .fill(tint)
                    .frame(width: fillWidth)
                    .overlay(alignment: .leading) {
                        if ChannelSwitchPresentation.shouldAnimateShimmer(for: transition, reduceMotion: reduceMotion),
                           fillWidth > 0 {
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.0),
                                    .init(color: .white.opacity(ChannelSwitchVisualTokens.shimmerPeakOpacity), location: 0.5),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: shimmerWidth)
                            .offset(x: shimmerPhase * max(fillWidth, shimmerWidth))
                            .mask(Capsule(style: .continuous).frame(width: fillWidth))
                        }
                    }
                    .clipShape(Capsule(style: .continuous))
            }
        }
        .frame(height: ChannelSwitchVisualTokens.progressBarHeight)
        .opacity(isVisible ? 1.0 : 0.0)
        .animation(
            reduceMotion
                ? .easeInOut(duration: ChannelSwitchVisualTokens.transitionFadeDuration)
                : .spring(
                    response: ChannelSwitchVisualTokens.progressSpringResponse,
                    dampingFraction: ChannelSwitchVisualTokens.progressSpringDamping
                ),
            value: progress
        )
        .animation(.easeInOut(duration: ChannelSwitchVisualTokens.transitionFadeDuration), value: transition.status)
        .onAppear {
            updateShimmerAnimation()
        }
        .onChange(of: transition.status) { _, _ in
            updateShimmerAnimation()
        }
        .onChange(of: reduceMotion) { _, _ in
            updateShimmerAnimation()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityHidden(!isVisible)
        .accessibilityLabel("Channel switch progress")
        .accessibilityValue(ChannelSwitchPresentation.accessibilityProgressValue(for: transition))
    }

    private func updateShimmerAnimation() {
        guard ChannelSwitchPresentation.shouldAnimateShimmer(for: transition, reduceMotion: reduceMotion) else {
            shimmerPhase = -1.0
            return
        }
        shimmerPhase = -1.0
        withAnimation(.linear(duration: ChannelSwitchVisualTokens.shimmerDuration).repeatForever(autoreverses: false)) {
            shimmerPhase = 1.25
        }
    }
}

/// Compact Liquid Glass status capsule displaying channel display name, phase, and retry/dismiss affordances.
public struct ChannelSwitchStatusCapsule: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let transition: ChannelSwitchTransition
    public let onRetry: (() -> Void)?
    public let onDismiss: (() -> Void)?

    public init(
        transition: ChannelSwitchTransition,
        onRetry: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.transition = transition
        self.onRetry = onRetry
        self.onDismiss = onDismiss
    }

    public var body: some View {
        if !transition.isIdle {
            HStack(spacing: ChannelSwitchVisualTokens.capsuleSpacing) {
                switch transition.status {
                case .idle:
                    EmptyView()
                case .switching:
                    ChannelRowSwitchingIndicator(progress: transition.progress)
                    if let name = transition.displayChannelName {
                        Text(name)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    if let phaseLabel = ChannelSwitchPresentation.phaseLabel(for: transition) {
                        Text(phaseLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("\(Int((ChannelSwitchPresentation.effectiveProgress(for: transition) * 100.0).rounded()))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                case .failed:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text(ChannelSwitchPresentation.statusText(for: transition) ?? "Channel switch failed")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let onRetry {
                        Button("Retry", action: onRetry)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .accessibilityLabel("Retry switching channel")
                    }
                    if let onDismiss {
                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss channel switch error")
                    }
                }
            }
            .padding(.horizontal, ChannelSwitchVisualTokens.capsulePaddingHorizontal)
            .padding(.vertical, ChannelSwitchVisualTokens.capsulePaddingVertical)
            .modifier(GlassEffectModifier(cornerRadius: ChannelSwitchVisualTokens.capsuleCornerRadius))
            .transition(
                reduceMotion
                    ? .opacity
                    : .move(edge: .top).combined(with: .opacity)
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel(ChannelSwitchPresentation.accessibilitySummary(for: transition) ?? "")
        }
    }
}

/// Compact inline switching progress ring shown inside the target `ChannelRowView` and status capsule.
/// Renders a deterministic partial arc without rotation when Reduce Motion is enabled.
public struct ChannelRowSwitchingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let progress: Double
    @State private var isRotating: Bool = false

    public init(progress: Double = 0.25) {
        self.progress = ChannelSwitchTransition.clampProgress(progress)
    }

    public var body: some View {
        let arcEnd = max(0.22, min(0.88, progress == 0 ? 0.28 : progress))
        ZStack {
            Circle()
                .stroke(Color.accentColor.opacity(0.22), lineWidth: ChannelSwitchVisualTokens.rowSpinnerLineWidth)
            Circle()
                .trim(from: 0.0, to: reduceMotion ? arcEnd : 0.72)
                .stroke(
                    Color.accentColor,
                    style: StrokeStyle(lineWidth: ChannelSwitchVisualTokens.rowSpinnerLineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(reduceMotion ? -90 : (isRotating ? 270 : -90)))
        }
        .frame(
            width: ChannelSwitchVisualTokens.rowSpinnerSize,
            height: ChannelSwitchVisualTokens.rowSpinnerSize
        )
        .onAppear {
            guard !reduceMotion else {
                isRotating = false
                return
            }
            withAnimation(.linear(duration: 0.85).repeatForever(autoreverses: false)) {
                isRotating = true
            }
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced {
                isRotating = false
            } else {
                withAnimation(.linear(duration: 0.85).repeatForever(autoreverses: false)) {
                    isRotating = true
                }
            }
        }
        .accessibilityLabel("Switching channel")
        .accessibilityValue("\(Int((progress * 100.0).rounded())) percent")
    }
}
