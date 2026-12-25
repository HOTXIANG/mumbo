import AVFoundation
import Foundation
import LiveKit
import MumboCore

#if os(macOS)
import CoreMedia
import ScreenCaptureKit

/// macOS 13+ ScreenCaptureKit capture controller that enforces
/// `SCStreamConfiguration.excludesCurrentProcessAudio = true` so Mumbo's own
/// voice playout never echoes back into a screen-share broadcast.
@available(macOS 13.0, *)
@MainActor
public final class ScreenShareCaptureController: NSObject {
    public private(set) var isCapturing: Bool = false
    public private(set) var activeVideoTrack: LocalVideoTrack?
    public private(set) var lastConfig: ScreenShareCaptureOptionsConfig?
    public private(set) var lastExcludesCurrentProcessAudio: Bool = true
    public private(set) var lastIncludeCurrentApplication: Bool = false

    private var stream: SCStream?
    private var outputDelegate: StreamOutputDelegate?
    private var publishedPublication: LocalTrackPublication?
    private let sampleQueue = DispatchQueue(label: "com.mumbo.screenshare.capture", qos: .userInteractive)

    public override init() {
        super.init()
    }

    /// Builds a validated `SCStreamConfiguration` enforcing echo-prevention defaults.
    public static func makeStreamConfiguration(
        for config: ScreenShareCaptureOptionsConfig,
        displayWidth: Int,
        displayHeight: Int
    ) -> SCStreamConfiguration {
        let scConfig = SCStreamConfiguration()
        let targetWidth: Int
        let targetHeight: Int
        switch config.preset {
        case .p720_30:
            targetWidth = min(max(2, displayWidth), config.preset.targetWidth)
            targetHeight = min(max(2, displayHeight), config.preset.targetHeight)
        case .p1080_60:
            targetWidth = min(max(2, displayWidth), config.preset.targetWidth)
            targetHeight = min(max(2, displayHeight), config.preset.targetHeight)
        case .source:
            targetWidth = min(max(2, displayWidth), config.preset.targetWidth)
            targetHeight = min(max(2, displayHeight), config.preset.targetHeight)
        }
        scConfig.width = targetWidth
        scConfig.height = targetHeight
        scConfig.scalesToFit = true
        scConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, config.preset.targetFPS)))
        scConfig.queueDepth = 5
        scConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        scConfig.showsCursor = config.showCursor
        scConfig.capturesAudio = config.includeSystemAudio
        // Echo-loop prevention: ALWAYS exclude Mumbo's own process audio.
        scConfig.excludesCurrentProcessAudio = true
        return scConfig
    }

    /// Starts capturing the selected display/window via ScreenCaptureKit and publishes
    /// the video frames via LiveKit `BufferCapturer` plus optional system audio via
    /// `AudioManager.shared.mixer.capture(appAudio:)`.
    public func startCapture(
        in room: Room,
        config: ScreenShareCaptureOptionsConfig,
        publishOptions: VideoPublishOptions
    ) async throws -> LocalTrackPublication {
        await stopCapture(in: room)

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw MediaPublishError.unsupportedPlatform(
                "Screen Recording permission is required in System Settings > Privacy & Security > Screen Recording."
            )
        }

        let currentBundleID = Bundle.main.bundleIdentifier
        // Enforce includeCurrentApplication = false (echo & recursive mirror prevention).
        let includedApps = content.applications.filter { app in
            guard let currentBundleID, !currentBundleID.isEmpty else { return true }
            return app.bundleIdentifier != currentBundleID
        }

        let filter: SCContentFilter
        let width: Int
        let height: Int
        if let token = config.selectionToken,
           let windowID = UInt32(token),
           let targetWindow = content.windows.first(where: { $0.windowID == windowID }) {
            filter = SCContentFilter(desktopIndependentWindow: targetWindow)
            width = max(2, Int(targetWindow.frame.width) * 2)
            height = max(2, Int(targetWindow.frame.height) * 2)
        } else if let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first {
            filter = SCContentFilter(display: display, including: includedApps, exceptingWindows: [])
            width = max(2, display.width)
            height = max(2, display.height)
        } else {
            throw MediaPublishError.unsupportedPlatform("No shareable display or window found.")
        }

        var enforcedConfig = config
        enforcedConfig.excludeCurrentProcessAudio = true
        let scConfig = Self.makeStreamConfiguration(
            for: enforcedConfig,
            displayWidth: width,
            displayHeight: height
        )

        let videoTrack = await LocalVideoTrack.createBufferTrack(
            name: Track.screenShareVideoName,
            source: .screenShareVideo,
            options: BufferCaptureOptions(dimensions: Dimensions(width: Int32(scConfig.width), height: Int32(scConfig.height))),
            reportStatistics: true
        )
        guard let bufferCapturer = videoTrack.capturer as? BufferCapturer else {
            throw MediaPublishError.unsupportedPlatform("Unable to initialize LiveKit buffer capturer.")
        }

        let delegate = StreamOutputDelegate(
            bufferCapturer: bufferCapturer,
            captureAudio: enforcedConfig.includeSystemAudio
        )
        let scStream = SCStream(filter: filter, configuration: scConfig, delegate: delegate)
        try scStream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: sampleQueue)
        if enforcedConfig.includeSystemAudio {
            try scStream.addStreamOutput(delegate, type: .audio, sampleHandlerQueue: sampleQueue)
        }

        do {
            try await scStream.startCapture()
            let publication = try await room.localParticipant.publish(
                videoTrack: videoTrack,
                options: publishOptions
            )
            self.stream = scStream
            self.outputDelegate = delegate
            self.activeVideoTrack = videoTrack
            self.publishedPublication = publication
            self.lastConfig = enforcedConfig
            self.lastExcludesCurrentProcessAudio = scConfig.excludesCurrentProcessAudio
            self.lastIncludeCurrentApplication = false
            self.isCapturing = true
            return publication
        } catch {
            try? await scStream.stopCapture()
            self.stream = nil
            self.outputDelegate = nil
            self.activeVideoTrack = nil
            self.publishedPublication = nil
            self.isCapturing = false
            throw error
        }
    }

    public func stopCapture(in room: Room? = nil) async {
        let activeStream = stream
        let activePub = publishedPublication
        stream = nil
        outputDelegate = nil
        publishedPublication = nil
        activeVideoTrack = nil
        isCapturing = false

        if let activeStream {
            try? await activeStream.stopCapture()
        }
        if let room, let activePub {
            try? await room.localParticipant.unpublish(publication: activePub)
        }
    }
}

@available(macOS 13.0, *)
private final class StreamOutputDelegate: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let bufferCapturer: BufferCapturer
    private let captureAudio: Bool

    init(bufferCapturer: BufferCapturer, captureAudio: Bool) {
        self.bufferCapturer = bufferCapturer
        self.captureAudio = captureAudio
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            bufferCapturer.capture(sampleBuffer)
        case .audio:
            guard captureAudio, let pcm = Self.makePCMBuffer(from: sampleBuffer) else { return }
            AudioManager.shared.mixer.capture(appAudio: pcm)
        case .microphone:
            break
        @unknown default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Stream stopped externally (e.g., user revoked permission or closed target window).
    }

    private static func makePCMBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let audioFormat = AVAudioFormat(streamDescription: asbd) else {
            return nil
        }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: frameCount) else {
            return nil
        }
        pcmBuffer.frameLength = frameCount
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: pcmBuffer.mutableAudioBufferList
        )
        return status == noErr ? pcmBuffer : nil
    }
}
#endif
