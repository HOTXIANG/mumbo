import MumboCore
import SwiftUI

/// LiveKit-free rendering boundary between `MumboUI` and `MumboLiveKit`.
/// `MumboApp` injects `LiveKitVideoViewFactory` at launch; tests and previews
/// use `OfflinePlaceholderVideoViewProvider` with zero `LiveKit` imports.
@MainActor
public protocol LiveVideoViewProviding: AnyObject {
    func makeVideoView(
        trackID: String,
        layoutMode: LiveVideoLayoutMode,
        isRendering: Binding<Bool>?
    ) -> AnyView

    func hasRenderableTrack(trackID: String) -> Bool
}

/// Pure SwiftUI placeholder renderer used by offline tests, previews, and screenshots.
@MainActor
public final class OfflinePlaceholderVideoViewProvider: LiveVideoViewProviding {
    public init() {}

    public func makeVideoView(
        trackID: String,
        layoutMode: LiveVideoLayoutMode,
        isRendering: Binding<Bool>?
    ) -> AnyView {
        AnyView(
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.11, blue: 0.18),
                        Color(red: 0.13, green: 0.18, blue: 0.28)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                VStack(spacing: 8) {
                    Image(systemName: layoutMode == .fit ? "play.tv.fill" : "rectangle.inset.filled")
                        .font(.system(size: layoutMode == .fit ? 36 : 20, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                    if layoutMode == .fit {
                        Text("Live Preview")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.88))
                    }
                }
            }
            .accessibilityHidden(true)
        )
    }

    public func hasRenderableTrack(trackID: String) -> Bool {
        false
    }
}
