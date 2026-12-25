import LiveKit
import MumboCore
import SwiftUI

/// Concrete `LiveKit` video view factory wrapping `LiveKit.SwiftUIVideoView`.
/// Bound to `MumboUI.LiveVideoViewProviding` inside `MumboApp` so `MumboUI`
/// keeps zero direct dependency on `LiveKit`.
@MainActor
public final class LiveKitVideoViewFactory {
    private weak var transport: LiveKitVoiceTransport?

    public init(transport: LiveKitVoiceTransport) {
        self.transport = transport
    }

    public func makeVideoView(
        trackID: String,
        layoutMode: LiveVideoLayoutMode,
        isRendering: Binding<Bool>?
    ) -> AnyView {
        guard let videoTrack = transport?.videoTrack(for: trackID) else {
            return AnyView(
                ZStack {
                    Color.black.opacity(0.88)
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white.opacity(0.8))
                        Text("Waiting for video frame…")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                    }
                }
            )
        }

        let liveKitLayout: VideoView.LayoutMode = (layoutMode == .fill) ? .fill : .fit
        return AnyView(
            SwiftUIVideoView(
                videoTrack,
                layoutMode: liveKitLayout,
                mirrorMode: .auto,
                renderMode: .auto,
                isRendering: isRendering
            )
        )
    }

    public func hasRenderableTrack(trackID: String) -> Bool {
        transport?.hasRenderableVideoTrack(trackID: trackID) ?? false
    }
}
