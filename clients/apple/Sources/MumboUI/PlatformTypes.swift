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
    public static let indentUnit: CGFloat = 12.0
    public static let splitThreshold: CGFloat = 550.0
    #else
    public static let rowSpacing: CGFloat = 7.0
    public static let rowPaddingVertical: CGFloat = 6.0
    public static let rowPaddingHorizontal: CGFloat = 12.0
    public static let contentHeight: CGFloat = 27.0
    public static let fontSize: CGFloat = 16.0
    public static let iconSize: CGFloat = 18.0
    public static let indentUnit: CGFloat = 16.0
    public static let splitThreshold: CGFloat = 700.0
    #endif
}
