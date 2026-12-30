#if os(macOS)
import AppKit
import MumboCore
import MumboUI

/// Renders the canonical 5-state macOS menu bar `person.fill` silhouette icons
/// matching `MumboTalkingAvatarStyle` with unclipped speaking glow, transparent-knockout
/// color-blind-safe mute/deafen slash badges, and Light/Dark template adaptation.
@MainActor
final class MumboTrayIconRenderer {
    enum Metrics {
        static let canvasSize = NSSize(width: 22, height: 22)
        static let silhouettePointSize: CGFloat = 12.5
        static let badgePointSize: CGFloat = 8.0
        /// Scaled down from `MumboTalkingAvatarStyle.glowRadius` (5.0pt) so the Gaussian
        /// blur decays cleanly inside the 22×22pt menu bar canvas without edge clipping.
        static let talkingGlowBlurRadius: CGFloat = 3.2
        static let talkingInnerGlowBlurRadius: CGFloat = 1.4
        static let talkingInnerGlowOpacity: Double = 0.50
        static let increaseContrastGlowOpacity: Double = 0.88
        static let badgeKnockoutPadding: CGFloat = 1.2
        static let increaseContrastBadgeKnockoutPadding: CGFloat = 1.6
        static let badgedSilhouetteOffset = NSPoint(x: -1.0, y: 0.5)
        static let badgeCenter = NSPoint(x: 15.6, y: 6.2)
    }

    private struct CacheKey: Hashable {
        let state: MumboTrayIconState
        let reduceMotion: Bool
        let increaseContrast: Bool
    }

    private static let talkingGreen = NSColor(
        srgbRed: 0x34 / 255.0,
        green: 0xC7 / 255.0,
        blue: 0x59 / 255.0,
        alpha: 1.0
    )
    private static let mutedOrange = NSColor(
        srgbRed: 0xFF / 255.0,
        green: 0x95 / 255.0,
        blue: 0x00 / 255.0,
        alpha: 1.0
    )
    private static let deafenedRed = NSColor(
        srgbRed: 0xFF / 255.0,
        green: 0x3B / 255.0,
        blue: 0x30 / 255.0,
        alpha: 1.0
    )

    private var cache: [CacheKey: NSImage] = [:]
    private var accessibilityObserver: NSObjectProtocol?

    var onAccessibilityOptionsChanged: (() -> Void)?

    func startObserving() {
        guard accessibilityObserver == nil else { return }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.invalidateCache()
                self.onAccessibilityOptionsChanged?()
            }
        }
    }

    func stopObserving() {
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
            self.accessibilityObserver = nil
        }
    }

    func invalidateCache() {
        cache.removeAll()
    }

    func image(for state: MumboTrayIconState) -> NSImage {
        let workspace = NSWorkspace.shared
        let reduceMotion = workspace.accessibilityDisplayShouldReduceMotion
        let increaseContrast = workspace.accessibilityDisplayShouldIncreaseContrast
        let key = CacheKey(
            state: state,
            reduceMotion: reduceMotion,
            increaseContrast: increaseContrast
        )
        if let cached = cache[key] {
            return cached
        }
        let rendered = renderImage(
            for: state,
            reduceMotion: reduceMotion,
            increaseContrast: increaseContrast
        )
        cache[key] = rendered
        return rendered
    }

    private func renderImage(
        for state: MumboTrayIconState,
        reduceMotion: Bool,
        increaseContrast: Bool
    ) -> NSImage {
        _ = reduceMotion // Discrete 5-state silhouette renders with zero pulse or animation.
        let silhouetteWeight: NSFont.Weight = increaseContrast ? .bold : .semibold
        let badgeWeight: NSFont.Weight = increaseContrast ? .heavy : .bold
        let knockoutPadding = increaseContrast
            ? Metrics.increaseContrastBadgeKnockoutPadding
            : Metrics.badgeKnockoutPadding

        let image = NSImage(size: Metrics.canvasSize, flipped: false) { rect in
            let silhouetteColor: NSColor
            if state.usesTemplateRendering {
                silhouetteColor = .black
            } else {
                switch state.color {
                case .green: silhouetteColor = Self.talkingGreen
                case .orange: silhouetteColor = Self.mutedOrange
                case .red: silhouetteColor = Self.deafenedRed
                case .gray, .translucent: silhouetteColor = .black
                }
            }

            guard let silhouette = Self.tintedSymbolImage(
                systemName: state.symbolName,
                pointSize: Metrics.silhouettePointSize,
                weight: silhouetteWeight,
                color: silhouetteColor
            ) else {
                return false
            }

            let hasBadge = state.badgeSymbolName != nil
            let offset = hasBadge ? Metrics.badgedSilhouetteOffset : .zero
            let silhouetteRect = Self.centeredRect(
                of: silhouette.size,
                in: rect,
                offset: offset
            )

            if state.hasSpeakingGlow {
                let outerGlowOpacity = increaseContrast
                    ? Metrics.increaseContrastGlowOpacity
                    : MumboTalkingAvatarStyle.silhouetteGlowOpacity
                Self.drawSilhouetteWithGlow(
                    silhouette,
                    in: silhouetteRect,
                    glowColor: Self.talkingGreen,
                    outerOpacity: outerGlowOpacity,
                    increaseContrast: increaseContrast
                )
            } else {
                silhouette.draw(in: silhouetteRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }

            if let badgeSymbolName = state.badgeSymbolName,
               let badgeImage = Self.tintedSymbolImage(
                   systemName: badgeSymbolName,
                   pointSize: Metrics.badgePointSize,
                   weight: badgeWeight,
                   color: silhouetteColor
               ) {
                let badgeOrigin = NSPoint(
                    x: min(
                        max(1.0, Metrics.badgeCenter.x - badgeImage.size.width / 2.0),
                        rect.maxX - badgeImage.size.width - 1.0
                    ),
                    y: min(
                        max(1.0, Metrics.badgeCenter.y - badgeImage.size.height / 2.0),
                        rect.maxY - badgeImage.size.height - 1.0
                    )
                )
                let badgeRect = NSRect(origin: badgeOrigin, size: badgeImage.size)
                let knockoutRect = badgeRect.insetBy(dx: -knockoutPadding, dy: -knockoutPadding)

                if let cgContext = NSGraphicsContext.current?.cgContext {
                    cgContext.saveGState()
                    cgContext.setBlendMode(.clear)
                    NSBezierPath(ovalIn: knockoutRect).fill()
                    cgContext.restoreGState()
                }
                badgeImage.draw(in: badgeRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }

            return true
        }

        image.isTemplate = state.usesTemplateRendering
        image.accessibilityDescription = state.accessibilityLabel
        return image
    }

    private static func drawSilhouetteWithGlow(
        _ silhouette: NSImage,
        in rect: NSRect,
        glowColor: NSColor,
        outerOpacity: Double,
        increaseContrast: Bool
    ) {
        NSGraphicsContext.saveGraphicsState()
        let outerShadow = NSShadow()
        outerShadow.shadowOffset = .zero
        outerShadow.shadowBlurRadius = Metrics.talkingGlowBlurRadius
        outerShadow.shadowColor = glowColor.withAlphaComponent(CGFloat(outerOpacity))
        outerShadow.set()
        silhouette.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.saveGraphicsState()
        let innerShadow = NSShadow()
        innerShadow.shadowOffset = .zero
        innerShadow.shadowBlurRadius = Metrics.talkingInnerGlowBlurRadius
        innerShadow.shadowColor = glowColor.withAlphaComponent(
            CGFloat(increaseContrast ? outerOpacity : Metrics.talkingInnerGlowOpacity)
        )
        innerShadow.set()
        silhouette.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        silhouette.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    private static func centeredRect(
        of contentSize: NSSize,
        in bounds: NSRect,
        offset: NSPoint
    ) -> NSRect {
        let x = bounds.midX - contentSize.width / 2.0 + offset.x
        let y = bounds.midY - contentSize.height / 2.0 + offset.y
        return NSRect(origin: NSPoint(x: x, y: y), size: contentSize)
    }

    private static func tintedSymbolImage(
        systemName: String,
        pointSize: CGFloat,
        weight: NSFont.Weight,
        color: NSColor
    ) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let base = NSImage(systemSymbolName: systemName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else {
            return nil
        }
        let size = base.size
        guard size.width > 0, size.height > 0 else { return nil }
        let tinted = NSImage(size: size, flipped: false) { rect in
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            color.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        tinted.isTemplate = false
        return tinted
    }
}
#endif
