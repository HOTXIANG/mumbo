import SwiftUI

// MARK: - Centralized Apple-HIG Motion Tokens (Single Source of Truth)

/// Enumeration of all canonical Mumbo UI motion tokens.
/// Documented as the cross-platform Apple-First motion benchmark in
/// `docs/ui-reference/ui-motion-and-chat-polish/README.md`.
public enum MumboMotionTokenKind: String, CaseIterable, Equatable, Hashable, Sendable {
    case floatingControlAppear
    case bannerSlide
    case badgePop
    case interactivePress
    case selectionHighlight
    case stateCrossfade
}

/// Parametric curve representation for deterministic offline verification and cross-platform replication.
public enum MumboMotionCurveKind: Equatable, Hashable, Sendable {
    case spring(response: Double, dampingFraction: Double, blendDuration: Double = 0.0)
    case easeInOut(duration: Double)
    case easeOut(duration: Double)
}

/// Structured metadata for a single `MumboMotionTokens` entry.
public struct MumboMotionSpec: Equatable, Hashable, Sendable {
    public let kind: MumboMotionTokenKind
    public let normalCurve: MumboMotionCurveKind
    public let reducedMotionDuration: Double
    public let allowsSpatialDisplacementUnderReduceMotion: Bool

    public init(
        kind: MumboMotionTokenKind,
        normalCurve: MumboMotionCurveKind,
        reducedMotionDuration: Double,
        allowsSpatialDisplacementUnderReduceMotion: Bool = false
    ) {
        self.kind = kind
        self.normalCurve = normalCurve
        self.reducedMotionDuration = reducedMotionDuration
        self.allowsSpatialDisplacementUnderReduceMotion = allowsSpatialDisplacementUnderReduceMotion
    }

    /// Primary timing parameter in seconds (`response` for springs, `duration` for eased curves).
    public var nominalDuration: Double {
        switch normalCurve {
        case let .spring(response, _, _):
            return response
        case let .easeInOut(duration), let .easeOut(duration):
            return duration
        }
    }

    /// Spring response in seconds, or `nil` for eased non-spring curves.
    public var springResponse: Double? {
        if case let .spring(response, _, _) = normalCurve {
            return response
        }
        return nil
    }

    /// Spring damping fraction, or `nil` for eased non-spring curves.
    public var springDampingFraction: Double? {
        if case let .spring(_, dampingFraction, _) = normalCurve {
            return dampingFraction
        }
        return nil
    }

    /// Deterministic SwiftUI `Animation` for the requested Reduce Motion state.
    public func animation(reduceMotion: Bool) -> Animation {
        if reduceMotion {
            return .easeOut(duration: reducedMotionDuration)
        }
        switch normalCurve {
        case let .spring(response, dampingFraction, blendDuration):
            return .spring(
                response: response,
                dampingFraction: dampingFraction,
                blendDuration: blendDuration
            )
        case let .easeInOut(duration):
            return .easeInOut(duration: duration)
        case let .easeOut(duration):
            return .easeOut(duration: duration)
        }
    }

    /// Returns `nil` under Reduce Motion when callers strictly want zero spatial displacement,
    /// otherwise returns the normal curve.
    public func spatialDisplacementAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : animation(reduceMotion: false)
    }
}

/// Centralized Apple-HIG motion curves, springs, spatial transition constants, and deterministic
/// `accessibilityReduceMotion` fallbacks across `MumboUI`.
///
/// Scroll-performance & accessibility red lines:
/// - Always bind animations to explicit value-scoped state (`.animation(token, value: state)`),
///   never implicit `.animation(_:)` or scroll-offset-driven layout animations.
/// - Zero per-item refractive/blur shaders inside scrolling lists.
/// - Zero always-running idle animations on off-screen or non-interactive rows.
public enum MumboMotionTokens {
    // MARK: - Canonical Geometry & Spatial Constants

    /// Starting/ending scale for floating controls (e.g. jump-to-bottom button).
    public static let floatingControlScale: CGFloat = 0.85
    /// Starting/ending vertical offset (pt) for floating controls anchored to bottom edges.
    public static let floatingControlOffsetY: CGFloat = 8.0
    /// Starting/ending scale for pending attachment preview tiles in the composer.
    public static let attachmentTileScale: CGFloat = 0.88
    /// Starting/ending scale for the typing indicator row entrance/exit.
    public static let typingIndicatorScale: CGFloat = 0.90
    /// Starting/ending scale for toolbar auxiliary buttons (e.g. Leave Voice Channel).
    public static let toolbarControlScale: CGFloat = 0.82
    /// Tactile down-press scale factor for compact icon and pill buttons.
    public static let interactivePressScaleFactor: CGFloat = 0.94

    // MARK: - Canonical Token Specs (Single Source of Truth)

    /// Jump-to-bottom button and floating overlay controls.
    public static let floatingControlAppearSpec = MumboMotionSpec(
        kind: .floatingControlAppear,
        normalCurve: .spring(response: 0.28, dampingFraction: 0.82, blendDuration: 0.0),
        reducedMotionDuration: 0.14
    )

    /// Composer notices, mention popover, guest DM banner, edit/reply banner, toasts, and top stage/alert banners.
    public static let bannerSlideSpec = MumboMotionSpec(
        kind: .bannerSlide,
        normalCurve: .spring(response: 0.28, dampingFraction: 0.86, blendDuration: 0.0),
        reducedMotionDuration: 0.14
    )

    /// Unread count badges, `@` mention badges, reaction pills, live stream badges, and pending attachment tiles.
    public static let badgePopSpec = MumboMotionSpec(
        kind: .badgePop,
        normalCurve: .spring(response: 0.26, dampingFraction: 0.72, blendDuration: 0.0),
        reducedMotionDuration: 0.12
    )

    /// Tactile button press/hover micro-feedback and disclosure chevron rotation.
    public static let interactivePressSpec = MumboMotionSpec(
        kind: .interactivePress,
        normalCurve: .spring(response: 0.20, dampingFraction: 0.86, blendDuration: 0.0),
        reducedMotionDuration: 0.10
    )

    /// Jump-to-reply highlight ring, active toggles, drag-drop target highlight, and row/pill selection tint.
    public static let selectionHighlightSpec = MumboMotionSpec(
        kind: .selectionHighlight,
        normalCurve: .easeInOut(duration: 0.22),
        reducedMotionDuration: 0.12
    )

    /// Status pills, audio-mix `Server Mix` <-> `Split Track · Local FX` transitions, footnotes, and sticky header handoff.
    public static let stateCrossfadeSpec = MumboMotionSpec(
        kind: .stateCrossfade,
        normalCurve: .easeInOut(duration: 0.18),
        reducedMotionDuration: 0.12
    )

    /// All canonical motion specs in declaration order for exhaustive verification.
    public static let allSpecs: [MumboMotionSpec] = [
        floatingControlAppearSpec,
        bannerSlideSpec,
        badgePopSpec,
        interactivePressSpec,
        selectionHighlightSpec,
        stateCrossfadeSpec
    ]

    /// Looks up the structured specification for a canonical token kind.
    public static func spec(for kind: MumboMotionTokenKind) -> MumboMotionSpec {
        switch kind {
        case .floatingControlAppear: return floatingControlAppearSpec
        case .bannerSlide: return bannerSlideSpec
        case .badgePop: return badgePopSpec
        case .interactivePress: return interactivePressSpec
        case .selectionHighlight: return selectionHighlightSpec
        case .stateCrossfade: return stateCrossfadeSpec
        }
    }

    // MARK: - Canonical Animation Accessors

    /// Floating control enter/exit animation (jump-to-bottom button & floating overlays).
    public static func floatingControlAppear(reduceMotion: Bool) -> Animation {
        floatingControlAppearSpec.animation(reduceMotion: reduceMotion)
    }

    /// Banner/popover/toast slide enter/exit animation.
    public static func bannerSlide(reduceMotion: Bool) -> Animation {
        bannerSlideSpec.animation(reduceMotion: reduceMotion)
    }

    /// Badge and reaction pill pop enter/exit & numeric count animation.
    public static func badgePop(reduceMotion: Bool) -> Animation {
        badgePopSpec.animation(reduceMotion: reduceMotion)
    }

    /// Interactive button press, hover, and chevron micro-feedback animation.
    public static func interactivePress(reduceMotion: Bool) -> Animation {
        interactivePressSpec.animation(reduceMotion: reduceMotion)
    }

    /// Highlight ring, active toggle, and drag-drop target selection animation.
    public static func selectionHighlight(reduceMotion: Bool) -> Animation {
        selectionHighlightSpec.animation(reduceMotion: reduceMotion)
    }

    /// Status pill, audio-mix badge/footnote, disclosure, and sticky header crossfade animation.
    public static func stateCrossfade(reduceMotion: Bool) -> Animation {
        stateCrossfadeSpec.animation(reduceMotion: reduceMotion)
    }

    /// Resolves any token by kind with deterministic `accessibilityReduceMotion` fallback.
    public static func animation(for kind: MumboMotionTokenKind, reduceMotion: Bool) -> Animation {
        spec(for: kind).animation(reduceMotion: reduceMotion)
    }

    /// Resolves an optional animation that returns `nil` when `reduceMotion == true`
    /// for callers gating purely spatial displacement.
    public static func spatialDisplacementAnimation(
        for kind: MumboMotionTokenKind,
        reduceMotion: Bool
    ) -> Animation? {
        spec(for: kind).spatialDisplacementAnimation(reduceMotion: reduceMotion)
    }

    // MARK: - Deterministic Reduce-Motion-Safe Spatial Values

    /// Entry scale for floating controls (`0.85` normally, `1.0` under Reduce Motion).
    public static func floatingControlEntryScale(reduceMotion: Bool) -> CGFloat {
        reduceMotion ? 1.0 : floatingControlScale
    }

    /// Entry vertical offset for floating controls (`8 pt` normally, `0 pt` under Reduce Motion).
    public static func floatingControlEntryOffsetY(reduceMotion: Bool) -> CGFloat {
        reduceMotion ? 0.0 : floatingControlOffsetY
    }

    /// Entry scale for pending attachment tiles (`0.88` normally, `1.0` under Reduce Motion).
    public static func attachmentTileEntryScale(reduceMotion: Bool) -> CGFloat {
        reduceMotion ? 1.0 : attachmentTileScale
    }

    /// Tactile button press scale (`0.94` when pressed & normal motion, `1.0` otherwise or under Reduce Motion).
    public static func pressScale(isPressed: Bool, reduceMotion: Bool) -> CGFloat {
        (isPressed && !reduceMotion) ? interactivePressScaleFactor : 1.0
    }

    /// Canonical disclosure chevron rotation (`0°` collapsed, `90°` expanded).
    public static func disclosureChevronDegrees(isExpanded: Bool) -> Double {
        isExpanded ? 90.0 : 0.0
    }

    // MARK: - Canonical AnyTransition Builders (Reduce Motion -> Pure Opacity)

    /// Transition for jump-to-bottom and bottom-anchored floating controls.
    public static func floatingControlTransition(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .scale(scale: floatingControlScale, anchor: .bottom)
            .combined(with: .opacity)
            .combined(with: .offset(y: floatingControlOffsetY))
    }

    /// Transition for top/bottom composer banners, notices, mention popovers, toasts, and stage banners.
    public static func bannerSlideTransition(edge: Edge, reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .move(edge: edge).combined(with: .opacity)
    }

    /// Transition for unread count badges, `@` mention badges, live badges, and reaction pills.
    public static func badgePopTransition(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .scale.combined(with: .opacity)
    }

    /// Transition for pending attachment preview tiles in the composer tray.
    public static func attachmentTileTransition(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .scale(scale: attachmentTileScale).combined(with: .opacity)
    }

    /// Transition for the chat typing indicator row.
    public static func typingIndicatorTransition(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .scale(scale: typingIndicatorScale, anchor: .bottomLeading).combined(with: .opacity)
    }

    /// Transition for toolbar contextual controls (e.g. `Leave` button appearing/disappearing on voice join/leave).
    public static func toolbarControlTransition(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .scale(scale: toolbarControlScale).combined(with: .opacity)
    }

    /// Transition for channel child-list and collapsible sidebar section disclosures.
    public static func disclosureTransition(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .opacity.combined(with: .move(edge: .top))
    }
}

// MARK: - Lightweight Reusable Tactile Press Style

/// Concrete, stack-light `ButtonStyle` applying subtle Apple-HIG press feedback
/// (`scale = 0.94` in normal motion, neutral `1.0` scale + opacity dimming under Reduce Motion).
public struct MumboInteractivePressButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration)
    }

    private struct BodyView: View {
        let configuration: Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .scaleEffect(
                    MumboMotionTokens.pressScale(
                        isPressed: configuration.isPressed,
                        reduceMotion: reduceMotion
                    )
                )
                .opacity(configuration.isPressed ? 0.86 : 1.0)
                .animation(
                    MumboMotionTokens.interactivePress(reduceMotion: reduceMotion),
                    value: configuration.isPressed
                )
        }
    }
}
