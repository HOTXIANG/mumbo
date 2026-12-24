import Foundation

#if os(iOS)
import UIKit

public typealias PlatformImpactFeedback = UIImpactFeedbackGenerator
public typealias PlatformNotificationFeedback = UINotificationFeedbackGenerator
public typealias PlatformSelectionFeedback = UISelectionFeedbackGenerator
#else
/// No-op haptic generator for macOS.
public final class PlatformImpactFeedback {
    public enum Style { case light, medium, heavy, rigid, soft }
    public init(style: Style = .medium) {}
    public func impactOccurred() {}
    public func prepare() {}
}

public final class PlatformNotificationFeedback {
    public enum FeedbackType { case success, warning, error }
    public init() {}
    public func notificationOccurred(_ type: FeedbackType) {}
    public func prepare() {}
}

public final class PlatformSelectionFeedback {
    public init() {}
    public func selectionChanged() {}
    public func prepare() {}
}
#endif

public enum InteractionFeedback {
    #if os(iOS)
    private typealias ImpactStyle = UIImpactFeedbackGenerator.FeedbackStyle
    #else
    private typealias ImpactStyle = PlatformImpactFeedback.Style
    #endif

    public static func cancel() {
        trigger(style: .light)
    }

    public static func action() {
        trigger(style: .medium)
    }

    public static func heavy() {
        trigger(style: .heavy)
    }

    private static func trigger(style: ImpactStyle) {
        #if os(iOS)
        Task { @MainActor in
            let feedback = PlatformImpactFeedback(style: style)
            feedback.prepare()
            feedback.impactOccurred()
        }
        #else
        let feedback = PlatformImpactFeedback(style: style)
        feedback.prepare()
        feedback.impactOccurred()
        #endif
    }
}
