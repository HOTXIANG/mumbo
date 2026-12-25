import Foundation
import SwiftUI

// Resolve this at the app root: a split-view column or sheet can report a
// compact size class even when the surrounding window uses the tablet layout.
private struct UsesTabletLayoutKey: EnvironmentKey {
    static let defaultValue = false
}

public extension EnvironmentValues {
    var usesTabletLayout: Bool {
        get { self[UsesTabletLayoutKey.self] }
        set { self[UsesTabletLayoutKey.self] = newValue }
    }
}

#if canImport(UIKit)
import UIKit
public typealias PlatformImage = UIImage

public extension Image {
    init(platformImage: PlatformImage) {
        self.init(uiImage: platformImage)
    }
}

public extension Color {
    static var systemGray2: Color { Color(uiColor: .systemGray).opacity(0.65) }
    static var systemGray3: Color { Color(uiColor: .systemGray).opacity(0.5) }
    static var systemGray4: Color { Color(uiColor: .systemGray).opacity(0.35) }
    static var systemGray5: Color { Color(uiColor: .systemGray).opacity(0.2) }
    static var secondarySystemBackground: Color { Color(uiColor: .secondarySystemBackground) }
}
#elseif canImport(AppKit)
import AppKit
public typealias PlatformImage = NSImage

public extension Image {
    init(platformImage: PlatformImage) {
        self.init(nsImage: platformImage)
    }
}

public extension Color {
    static var systemGray2: Color { Color(nsColor: .systemGray).opacity(0.65) }
    static var systemGray3: Color { Color(nsColor: .systemGray).opacity(0.5) }
    static var systemGray4: Color { Color(nsColor: .systemGray).opacity(0.35) }
    static var systemGray5: Color { Color(nsColor: .systemGray).opacity(0.2) }
    static var secondarySystemBackground: Color { Color(nsColor: .controlBackgroundColor) }
}
#endif

/// Cross-platform layout metrics migrated from NeoMumble's `ChannelView.swift`.
public enum MumboChannelMetrics {
    #if os(macOS)
    public static let rowSpacing: CGFloat = 6.0
    public static let rowPaddingVertical: CGFloat = 4.0
    public static let rowPaddingHorizontal: CGFloat = 8.0
    public static let contentHeight: CGFloat = 24.0
    public static let fontSize: CGFloat = 13.0
    public static let iconSize: CGFloat = 14.0
    public static let arrowSize: CGFloat = 10.0
    public static let arrowWidth: CGFloat = 14.0
    public static let channelIconSize: CGFloat = 13.0
    public static let channelIconWidth: CGFloat = 16.0
    public static let indentUnit: CGFloat = 12.0
    public static let splitThreshold: CGFloat = 550.0
    #else
    public static let rowSpacing: CGFloat = 7.0
    public static let rowPaddingVertical: CGFloat = 6.0
    public static let rowPaddingHorizontal: CGFloat = 12.0
    public static let contentHeight: CGFloat = 27.0
    public static let fontSize: CGFloat = 16.0
    public static let iconSize: CGFloat = 18.0
    public static let arrowSize: CGFloat = 11.0
    public static let arrowWidth: CGFloat = 18.0
    public static let channelIconSize: CGFloat = 15.0
    public static let channelIconWidth: CGFloat = 20.0
    public static let indentUnit: CGFloat = 16.0
    public static let splitThreshold: CGFloat = 700.0
    #endif
}

// MARK: - Bundled NeoMumble Glass Logo Assets

public enum MumboLogoVariant: String {
    case purpleGlass = "TransparentLogoPurpleGlass"
    case darkGlass = "TransparentLogoDarkGlass"
    case brightGlass = "TransparentLogoBrightGlass"
}

private final class MumboUIBundleToken {}

public enum MumboAssets {
    static let resourceBundleName = "MumboApple_MumboUI.bundle"

    /// Candidate locations for `MumboApple_MumboUI.bundle` in priority order:
    /// macOS `.app/Contents/Resources`, SwiftPM/flat root, and test/build outputs.
    static func candidateResourceBundleURLs(
        mainResourceURL: URL? = Bundle.main.resourceURL,
        mainBundleURL: URL = Bundle.main.bundleURL,
        mainExecutableURL: URL? = Bundle.main.executableURL,
        classBundle: Bundle = Bundle(for: MumboUIBundleToken.self),
        bundleName: String = resourceBundleName
    ) -> [URL] {
        var seen = Set<String>()
        var candidates: [URL] = []

        func append(_ url: URL?) {
            guard let url else { return }
            let key = url.standardizedFileURL.path
            if seen.insert(key).inserted {
                candidates.append(url)
            }
        }

        append(mainResourceURL?.appendingPathComponent(bundleName))
        append(mainBundleURL.appendingPathComponent(bundleName))
        append(classBundle.resourceURL?.appendingPathComponent(bundleName))
        append(classBundle.bundleURL.appendingPathComponent(bundleName))
        append(
            classBundle.bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent(bundleName)
        )
        append(
            mainExecutableURL?
                .deletingLastPathComponent()
                .appendingPathComponent(bundleName)
        )
        return candidates
    }

    static func resolveResourceBundle(
        candidates: [URL] = candidateResourceBundleURLs()
    ) -> Bundle? {
        for candidate in candidates {
            if let bundle = Bundle(url: candidate) {
                return bundle
            }
        }
        return nil
    }

    static func loadLogoImage(
        _ variant: MumboLogoVariant,
        candidates: [URL]
    ) -> PlatformImage? {
        for candidate in candidates {
            guard let bundle = Bundle(url: candidate),
                  let url = bundle.url(forResource: variant.rawValue, withExtension: "png") else {
                continue
            }
            #if canImport(UIKit)
            if let image = UIImage(contentsOfFile: url.path) {
                return image
            }
            #elseif canImport(AppKit)
            if let image = NSImage(contentsOf: url) {
                return image
            }
            #endif
        }
        return nil
    }

    public static func loadLogoImage(_ variant: MumboLogoVariant) -> PlatformImage? {
        loadLogoImage(variant, candidates: candidateResourceBundleURLs())
    }

    /// Standard resource bundle for OS-managed localization (`.xcstrings`),
    /// with zero runtime bundle swizzling.
    public static var localizationBundle: Bundle {
        resolveResourceBundle() ?? .module
    }
}

public struct MumboLogoView: View {
    public let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    public init(size: CGFloat) {
        self.size = size
    }

    private var preferredVariant: MumboLogoVariant {
        colorScheme == .light ? .purpleGlass : .darkGlass
    }

    private var glowColor: Color {
        colorScheme == .light
            ? Color(red: 0.55, green: 0.50, blue: 1.0).opacity(0.16)
            : Color.white.opacity(0.18)
    }

    private var glowRadius: CGFloat {
        colorScheme == .light ? 7 : 9
    }

    public var body: some View {
        ZStack {
            if colorScheme == .dark {
                Ellipse()
                    .fill(Color.black.opacity(0.22))
                    .frame(width: size, height: size * 0.84)
                    .blur(radius: 14)
                    .offset(y: 6)
            }

            if let image = MumboAssets.loadLogoImage(preferredVariant) {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .shadow(color: glowColor, radius: glowRadius, x: 0, y: 0)
                    .shadow(color: glowColor.opacity(0.30), radius: glowRadius * 0.35, x: 0, y: 0)
            } else {
                Image(systemName: "waveform.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.72, height: size * 0.72)
                    .foregroundStyle(Color.accentColor)
                    .shadow(color: glowColor, radius: glowRadius, x: 0, y: 0)
            }
        }
    }
}

// MARK: - NeoMumble Liquid Glass / Material Modifiers (Cross-SDK Safe)

public enum MumboScrollEdgeStyle: String, CaseIterable, Equatable, Sendable {
    case soft
    case hard
    case automatic
    case hidden
}

/// Applies native Liquid Glass scroll edge effects on iOS 26+ / macOS 26+ when compiled
/// with Swift 6.2+, falling back cleanly to unmodified native scroll containers on earlier
/// SDKs/OSes with zero fake blur overlays.
public struct MumboScrollEdgeEffectModifier: ViewModifier {
    public var edges: Edge.Set
    public var style: MumboScrollEdgeStyle
    public var hasContent: Bool

    public init(
        edges: Edge.Set = [.top, .bottom],
        style: MumboScrollEdgeStyle = .soft,
        hasContent: Bool = true
    ) {
        self.edges = edges
        self.style = style
        self.hasContent = hasContent
    }

    public var isHidden: Bool {
        style == .hidden || !hasContent
    }

    public func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            if isHidden {
                content.scrollEdgeEffectHidden(true, for: edges)
            } else {
                switch style {
                case .soft:
                    content
                        .scrollEdgeEffectStyle(.soft, for: edges)
                        .scrollEdgeEffectHidden(false, for: edges)
                case .hard:
                    content
                        .scrollEdgeEffectStyle(.hard, for: edges)
                        .scrollEdgeEffectHidden(false, for: edges)
                case .automatic:
                    content
                        .scrollEdgeEffectStyle(.automatic, for: edges)
                        .scrollEdgeEffectHidden(false, for: edges)
                case .hidden:
                    content.scrollEdgeEffectHidden(true, for: edges)
                }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

public extension View {
    func mumboScrollEdgeEffect(
        edges: Edge.Set = [.top, .bottom],
        style: MumboScrollEdgeStyle = .soft,
        hasContent: Bool = true
    ) -> some View {
        modifier(
            MumboScrollEdgeEffectModifier(
                edges: edges,
                style: style,
                hasContent: hasContent
            )
        )
    }
}

public struct ChannelTopScrollEdgeModifier: ViewModifier {
    public var alwaysTransparent: Bool
    public var hasContent: Bool

    public init(alwaysTransparent: Bool = false, hasContent: Bool = true) {
        self.alwaysTransparent = alwaysTransparent
        self.hasContent = hasContent
    }

    public var delegatedModifier: MumboScrollEdgeEffectModifier {
        MumboScrollEdgeEffectModifier(
            edges: .top,
            style: alwaysTransparent ? .hidden : (hasContent ? .soft : .automatic),
            hasContent: alwaysTransparent ? false : hasContent
        )
    }

    public func body(content: Content) -> some View {
        content.modifier(delegatedModifier)
    }
}

/// Applies Liquid Glass when compiled & run on iOS 26+/macOS 26+,
/// falling back cleanly to `.regularMaterial` on earlier SDKs/OSes.
public struct GlassEffectModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    public var cornerRadius: CGFloat

    public init(cornerRadius: CGFloat = 12) {
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
                .shadow(
                    color: colorScheme == .light ? .black.opacity(0.10) : .clear,
                    radius: colorScheme == .light ? 8 : 0,
                    x: 0,
                    y: colorScheme == .light ? 3 : 0
                )
        } else {
            fallbackBody(content)
        }
        #else
        fallbackBody(content)
        #endif
    }

    private func fallbackBody(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(
                color: colorScheme == .light ? .black.opacity(0.08) : .clear,
                radius: colorScheme == .light ? 6 : 0,
                x: 0,
                y: colorScheme == .light ? 2 : 0
            )
    }
}

/// Red-tinted glass capsule for destructive / disconnect actions.
public struct RedGlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    public init() {}

    public func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(.regular.tint(.red.opacity(0.5)).interactive(), in: Capsule())
                .shadow(
                    color: colorScheme == .light ? .black.opacity(0.10) : .clear,
                    radius: colorScheme == .light ? 7 : 0,
                    x: 0,
                    y: colorScheme == .light ? 2 : 0
                )
        } else {
            fallbackBody(content)
        }
        #else
        fallbackBody(content)
        #endif
    }

    private func fallbackBody(_ content: Content) -> some View {
        content
            .background(.red.opacity(0.6), in: Capsule())
            .shadow(
                color: colorScheme == .light ? .black.opacity(0.08) : .clear,
                radius: colorScheme == .light ? 5 : 0,
                x: 0,
                y: colorScheme == .light ? 2 : 0
            )
    }
}

/// Tinted glass row highlight for channel & user rows.
public struct TintedGlassRowModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    public var isHighlighted: Bool
    public var highlightColor: Color
    public var cornerRadius: CGFloat

    #if os(iOS)
    public static let defaultCornerRadius: CGFloat = 13
    #else
    public static let defaultCornerRadius: CGFloat = 12
    #endif

    public init(
        isHighlighted: Bool,
        highlightColor: Color = .blue,
        cornerRadius: CGFloat = TintedGlassRowModifier.defaultCornerRadius
    ) {
        self.isHighlighted = isHighlighted
        self.highlightColor = highlightColor
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        let highlightTint: Color = colorScheme == .light
            ? highlightColor.opacity(0.28)
            : highlightColor.opacity(0.5)

        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            if ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26 {
                content
                    .glassEffect(
                        .clear.interactive().tint(isHighlighted ? highlightTint : .clear),
                        in: .rect(cornerRadius: cornerRadius)
                    )
                    .shadow(
                        color: colorScheme == .light ? .black.opacity(isHighlighted ? 0.08 : 0.06) : .clear,
                        radius: colorScheme == .light ? 4 : 0,
                        x: 0,
                        y: colorScheme == .light ? 1 : 0
                    )
            } else {
                content
                    .glassEffect(
                        .regular.tint(isHighlighted ? highlightTint : .clear).interactive(),
                        in: .rect(cornerRadius: cornerRadius)
                    )
                    .shadow(
                        color: colorScheme == .light ? .black.opacity(isHighlighted ? 0.08 : 0.06) : .clear,
                        radius: colorScheme == .light ? 4 : 0,
                        x: 0,
                        y: colorScheme == .light ? 1 : 0
                    )
            }
        } else {
            fallbackBody(content)
        }
        #else
        fallbackBody(content)
        #endif
    }

    private func fallbackBody(_ content: Content) -> some View {
        content
            .background(
                isHighlighted
                    ? (colorScheme == .light ? highlightColor.opacity(0.16) : highlightColor.opacity(0.15))
                    : (colorScheme == .light ? Color.black.opacity(0.05) : Color.clear),
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .shadow(
                color: colorScheme == .light ? .black.opacity(isHighlighted ? 0.07 : 0.05) : .clear,
                radius: colorScheme == .light ? 3 : 0,
                x: 0,
                y: colorScheme == .light ? 1 : 0
            )
    }
}

/// Clear glass effect with rounded rect shape (server rows & cards).
public struct ClearGlassModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    public var cornerRadius: CGFloat
    public var lightTintColor: Color
    public var lightTintOpacity: Double
    public var lightFallbackOverlayOpacity: Double
    public var lightShadowOpacity: Double
    public var lightShadowRadius: CGFloat
    public var lightShadowYOffset: CGFloat

    public init(
        cornerRadius: CGFloat = 12,
        lightTintColor: Color = .black,
        lightTintOpacity: Double = 0.12,
        lightFallbackOverlayOpacity: Double = 0.05,
        lightShadowOpacity: Double = 0.10,
        lightShadowRadius: CGFloat = 7,
        lightShadowYOffset: CGFloat = 2
    ) {
        self.cornerRadius = cornerRadius
        self.lightTintColor = lightTintColor
        self.lightTintOpacity = lightTintOpacity
        self.lightFallbackOverlayOpacity = lightFallbackOverlayOpacity
        self.lightShadowOpacity = lightShadowOpacity
        self.lightShadowRadius = lightShadowRadius
        self.lightShadowYOffset = lightShadowYOffset
    }

    public func body(content: Content) -> some View {
        let subtleTint: Color = colorScheme == .light
            ? lightTintColor.opacity(lightTintOpacity)
            : .clear

        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            content
                .glassEffect(
                    .clear.interactive().tint(subtleTint),
                    in: .rect(cornerRadius: cornerRadius)
                )
                .shadow(
                    color: colorScheme == .light ? .black.opacity(lightShadowOpacity) : .clear,
                    radius: colorScheme == .light ? lightShadowRadius : 0,
                    x: 0,
                    y: colorScheme == .light ? lightShadowYOffset : 0
                )
        } else {
            fallbackBody(content)
        }
        #else
        fallbackBody(content)
        #endif
    }

    private func fallbackBody(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(colorScheme == .light ? Color.black.opacity(lightFallbackOverlayOpacity) : Color.clear)
            )
            .shadow(
                color: colorScheme == .light ? .black.opacity(lightShadowOpacity * 0.8) : .clear,
                radius: colorScheme == .light ? max(lightShadowRadius - 2, 0) : 0,
                x: 0,
                y: colorScheme == .light ? lightShadowYOffset : 0
            )
    }
}
