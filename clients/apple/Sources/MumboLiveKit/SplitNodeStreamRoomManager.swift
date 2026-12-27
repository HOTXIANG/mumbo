import Foundation
import LiveKit
import MumboCore

/// Pure routing helper determining whether a primary Voice channel switch can reuse the
/// existing audio session or whether the secondary Live-Stream room must be torn down/reconnected.
public struct SplitStreamRoutingDecision: Equatable, Sendable {
    public let isSameVoiceOriginWarmEligible: Bool
    public let shouldConnectSecondaryStreamRoom: Bool
    public let shouldDisconnectSecondaryStreamRoom: Bool

    public static func evaluate(
        activeVoiceURL: String?,
        nextVoiceURL: String,
        previousStreamSplit: Bool,
        previousStreamNodeID: String?,
        previousLiveRoomName: String?,
        previousStreamConnected: Bool,
        nextStreamSplit: Bool,
        nextStreamNodeID: String?,
        nextLiveRoomName: String?
    ) -> SplitStreamRoutingDecision {
        let sameOrigin = activeVoiceURL.map {
            ChannelSwitchTransition.isSameServerOrigin($0, nextVoiceURL)
        } ?? false

        if !nextStreamSplit {
            return SplitStreamRoutingDecision(
                isSameVoiceOriginWarmEligible: sameOrigin,
                shouldConnectSecondaryStreamRoom: false,
                shouldDisconnectSecondaryStreamRoom: previousStreamSplit || previousStreamConnected
            )
        }

        let streamChanged = !previousStreamSplit
            || !previousStreamConnected
            || previousStreamNodeID != nextStreamNodeID
            || previousLiveRoomName != nextLiveRoomName

        return SplitStreamRoutingDecision(
            isSameVoiceOriginWarmEligible: sameOrigin,
            shouldConnectSecondaryStreamRoom: streamChanged,
            shouldDisconnectSecondaryStreamRoom: streamChanged && (previousStreamSplit || previousStreamConnected)
        )
    }
}

/// Manages an isolated secondary LiveKit `Room` on an independent Live-Stream media node
/// (`mumbo-live-<id>` on Node B) when `stream_split == true`.
///
/// Safety invariants:
/// - Connects with `autoSubscribe: false`.
/// - **NEVER** calls `setMicrophone(enabled:)`.
/// - **NEVER** mutates `AudioManager.shared.capturePostProcessingDelegate`,
///   `AudioEngineLifecycleCoordinator`, `audioSessionCoordinator` `.activeCall` leases,
///   or `LiveKitAudioRackBridge.shared`.
/// - Auto-subscribes remote `screenShareAudio` and WHIP audio tracks only; video tracks
///   are subscribed strictly on demand.
/// - Redacts raw join JWTs and URL query strings from all error strings.
@MainActor
public final class SplitNodeStreamRoomManager {
    public private(set) var state: SplitStreamRoomState = .disconnected {
        didSet {
            if state != oldValue {
                onStateChange?(state)
            }
        }
    }
    public private(set) var remoteVideoTracks: [RemoteVideoTrackInfo] = []
    public private(set) var activeStreamURL: String?
    public private(set) var activeRole: LiveStreamTokenRole?
    public private(set) var isScreenShareEnabled: Bool = false
    public private(set) var screenShareCaptureBackend: ScreenShareCaptureBackend?

    /// Strictly read-only diagnostic counter proving this manager never initiates mic capture.
    public let microphoneCaptureInvocationCount: Int = 0

    public var onStateChange: ((SplitStreamRoomState) -> Void)?
    public var onMediaChange: (() -> Void)?

    private var streamRoom: Room?
    private var delegateProxy: SplitStreamRoomDelegateProxy?
    private var streamGeneration: UInt64 = 0
    private var remoteStreamAudioVolumes: [String: Double] = [:]
    private var remoteStreamAudioMutedIDs: Set<String> = []
    private var videoQoSSnapshotsByTrackID: [String: VideoQoSSnapshot] = [:]
    private var isParentDeafened: Bool = false

    #if os(macOS)
    private var screenShareCaptureControllerStorage: AnyObject?
    #endif

    public var isConnected: Bool {
        state.status == .connected && streamRoom != nil
    }

    public var isActive: Bool {
        state.status != .disconnected
    }

    public init() {}

    /// Updates whether the parent Voice session is deafened so remote stream audio tracks
    /// follow global deafen state without altering the primary Voice audio graph.
    public func setParentDeafened(_ deafened: Bool) {
        isParentDeafened = deafened
        applyAllRemoteStreamAudioVolumes()
    }

    public func updateVideoQoSSnapshots(_ snapshots: [String: VideoQoSSnapshot]) {
        videoQoSSnapshotsByTrackID = snapshots
        rebuildRemoteVideoTracks()
    }

    /// Connects the isolated secondary Live-Stream `Room` using a token from
    /// `POST /api/v1/channels/{id}/live/token`. Tears down any prior secondary room first.
    public func connect(
        using liveToken: LiveStreamTokenResponse,
        videoPublishDefaults: VideoPublishDefaults,
        connectionOptions: VoiceConnectionOptions
    ) async throws {
        streamGeneration &+= 1
        let expectedGeneration = streamGeneration

        let priorRoom = streamRoom
        let priorProxy = delegateProxy
        streamRoom = nil
        delegateProxy = nil
        await stopScreenShareInternal(in: priorRoom)
        if let priorRoom {
            if let priorProxy {
                priorRoom.remove(delegate: priorProxy)
            }
            await priorRoom.disconnect()
        }

        guard expectedGeneration == streamGeneration else {
            return
        }

        remoteVideoTracks = []
        activeStreamURL = nil
        activeRole = nil
        state = SplitStreamRoomState(
            status: .connecting,
            streamNodeID: liveToken.streamNodeID,
            streamNodeRegion: liveToken.streamNodeRegion,
            liveRoomName: liveToken.roomName
        )

        let roomOptions = RoomOptions(
            defaultVideoPublishOptions: LiveKitVoiceTransport.makeVideoPublishOptions(from: videoPublishDefaults),
            adaptiveStream: videoPublishDefaults.adaptiveStream,
            dynacast: videoPublishDefaults.dynacast,
            singlePeerConnection: connectionOptions.singlePeerConnection
        )
        let newRoom = Room(roomOptions: roomOptions)
        let proxy = SplitStreamRoomDelegateProxy(owner: self, generation: expectedGeneration)
        newRoom.add(delegate: proxy)

        let connectOptions = LiveKitVoiceTransport.makeConnectOptions(
            from: connectionOptions,
            autoSubscribe: false
        )

        do {
            try await newRoom.connect(
                url: liveToken.url,
                token: liveToken.token,
                connectOptions: connectOptions
            )
            guard expectedGeneration == streamGeneration else {
                newRoom.remove(delegate: proxy)
                await newRoom.disconnect()
                return
            }
            streamRoom = newRoom
            delegateProxy = proxy
            activeStreamURL = liveToken.url
            activeRole = liveToken.role
            state = SplitStreamRoomState(
                status: .connected,
                streamNodeID: liveToken.streamNodeID,
                streamNodeRegion: liveToken.streamNodeRegion,
                liveRoomName: liveToken.roomName
            )
            await autoSubscribeExistingStreamAudio(in: newRoom, expectedGeneration: expectedGeneration)
            rebuildRemoteVideoTracks()
            onMediaChange?()
        } catch {
            newRoom.remove(delegate: proxy)
            await newRoom.disconnect()
            guard expectedGeneration == streamGeneration else {
                return
            }
            let redacted = Self.redactSensitiveText(error.localizedDescription)
            streamRoom = nil
            delegateProxy = nil
            activeStreamURL = nil
            activeRole = nil
            remoteVideoTracks = []
            state = SplitStreamRoomState(
                status: .failed,
                streamNodeID: liveToken.streamNodeID,
                streamNodeRegion: liveToken.streamNodeRegion,
                liveRoomName: liveToken.roomName,
                errorMessage: redacted
            )
            onMediaChange?()
            throw error
        }
    }

    /// Deterministically closes the secondary stream `Room` and clears stale track state.
    public func disconnect() async {
        streamGeneration &+= 1
        let existingRoom = streamRoom
        let existingProxy = delegateProxy
        streamRoom = nil
        delegateProxy = nil
        activeStreamURL = nil
        activeRole = nil

        await stopScreenShareInternal(in: existingRoom)

        remoteVideoTracks = []
        remoteStreamAudioVolumes.removeAll()
        remoteStreamAudioMutedIDs.removeAll()
        videoQoSSnapshotsByTrackID.removeAll()
        state = .disconnected
        onMediaChange?()

        if let existingRoom {
            if let existingProxy {
                existingRoom.remove(delegate: existingProxy)
            }
            await existingRoom.disconnect()
        }
    }

    /// Publishes or stops screen sharing on the secondary Live-Stream `Room`.
    /// Never initializes or toggles microphone capture.
    public func setScreenShareEnabled(
        _ enabled: Bool,
        config: ScreenShareCaptureOptionsConfig,
        videoPublishDefaults: VideoPublishDefaults,
        channelMediaACL: ChannelMediaACL
    ) async throws {
        guard enabled else {
            await stopScreenShareInternal(in: streamRoom)
            onMediaChange?()
            return
        }

        guard let streamRoom, state.status == .connected else {
            throw MediaPublishError.notConnected
        }
        guard channelMediaACL.allowScreenShare else {
            throw MediaPublishError.screenShareNotAllowed
        }
        let permissions = streamRoom.localParticipant.permissions
        guard LiveKitVoiceTransport.allowsSource(.screenShareVideo, permissions: permissions) else {
            throw MediaPublishError.sfuPermissionDenied(source: .screenShare)
        }

        var updatedDefaults = videoPublishDefaults
        updatedDefaults.screenShareFPS = config.preset.targetFPS
        updatedDefaults.screenShareMaxBitrateBps = config.preset.maxBitrateBps
        updatedDefaults.screenShareIncludeAppAudio = config.includeSystemAudio

        let publishOptions = LiveKitVoiceTransport.makeVideoPublishOptions(from: updatedDefaults)

        #if os(macOS)
        guard #available(macOS 12.3, *) else {
            throw MediaPublishError.unsupportedPlatform("ScreenCaptureKit requires macOS 12.3 or later.")
        }
        if #available(macOS 13.0, *), config.includeSystemAudio {
            let controller = (screenShareCaptureControllerStorage as? ScreenShareCaptureController)
                ?? ScreenShareCaptureController()
            screenShareCaptureControllerStorage = controller
            _ = try await controller.startCapture(
                in: streamRoom,
                config: config,
                publishOptions: publishOptions
            )
            isScreenShareEnabled = true
            screenShareCaptureBackend = .screenCaptureKit
            rebuildRemoteVideoTracks()
            onMediaChange?()
            return
        }
        let backend: ScreenShareCaptureBackend = .screenCaptureKit
        #elseif os(iOS)
        let captureOptionsPreview = LiveKitVoiceTransport.makeScreenShareCaptureOptions(
            from: updatedDefaults,
            preset: config.preset,
            includeAppAudio: config.includeSystemAudio,
            showCursor: config.showCursor
        )
        let backend: ScreenShareCaptureBackend = {
            if #available(iOS 27.0, *), captureOptionsPreview.useScreenCaptureKit {
                return .screenCaptureKit
            }
            return captureOptionsPreview.useBroadcastExtension ? .replayKitBroadcast : .replayKitInApp
        }()
        #else
        throw MediaPublishError.unsupportedPlatform("Screen capture is supported on macOS and iOS only.")
        #endif

        let captureOptions = LiveKitVoiceTransport.makeScreenShareCaptureOptions(
            from: updatedDefaults,
            preset: config.preset,
            includeAppAudio: config.includeSystemAudio,
            showCursor: config.showCursor
        )
        let publication = try await streamRoom.localParticipant.set(
            source: .screenShareVideo,
            enabled: true,
            captureOptions: captureOptions,
            publishOptions: publishOptions
        )
        let active = (publication != nil) || streamRoom.localParticipant.isScreenShareEnabled()
        isScreenShareEnabled = active
        screenShareCaptureBackend = active ? backend : nil
        rebuildRemoteVideoTracks()
        onMediaChange?()
    }

    public func setRemoteVideoTrackSubscribed(trackID: String, subscribed: Bool) async throws {
        guard let streamRoom, state.status == .connected else {
            throw MediaPublishError.notConnected
        }
        var target: RemoteTrackPublication?
        for remote in streamRoom.remoteParticipants.values {
            if let pub = remote.trackPublications.values.first(where: {
                $0.kind == .video && $0.sid.stringValue == trackID
            }) as? RemoteTrackPublication {
                target = pub
                break
            }
        }
        guard let target else {
            throw MediaPublishError.trackNotFound(trackID: trackID)
        }
        try await target.set(subscribed: subscribed)
        rebuildRemoteVideoTracks()
        onMediaChange?()
    }

    public func setRemoteStreamAudioVolume(trackID: String, volume: Double) async {
        let clamped = max(0.0, min(2.0, volume.isFinite ? volume : 1.0))
        remoteStreamAudioVolumes[trackID] = clamped
        applyRemoteStreamAudioState(trackID: trackID)
    }

    public func setRemoteStreamAudioMuted(trackID: String, muted: Bool) async {
        if muted {
            remoteStreamAudioMutedIDs.insert(trackID)
        } else {
            remoteStreamAudioMutedIDs.remove(trackID)
        }
        applyRemoteStreamAudioState(trackID: trackID)
    }

    public func videoTrack(for trackID: String) -> VideoTrack? {
        guard let streamRoom else { return nil }
        for pub in streamRoom.localParticipant.trackPublications.values {
            if pub.kind == .video, pub.sid.stringValue == trackID, let track = pub.track as? VideoTrack {
                return track
            }
        }
        for remote in streamRoom.remoteParticipants.values {
            for pub in remote.trackPublications.values {
                if pub.kind == .video, pub.sid.stringValue == trackID, let track = pub.track as? VideoTrack {
                    return track
                }
            }
        }
        return nil
    }

    private func stopScreenShareInternal(in targetRoom: Room?) async {
        #if os(macOS)
        if #available(macOS 13.0, *),
           let controller = screenShareCaptureControllerStorage as? ScreenShareCaptureController {
            await controller.stopCapture(in: targetRoom)
            screenShareCaptureControllerStorage = nil
        }
        #endif
        if let targetRoom, targetRoom.localParticipant.isScreenShareEnabled() {
            _ = try? await targetRoom.localParticipant.set(
                source: .screenShareVideo,
                enabled: false
            )
        }
        isScreenShareEnabled = false
        screenShareCaptureBackend = nil
    }

    private func autoSubscribeExistingStreamAudio(in room: Room, expectedGeneration: UInt64) async {
        for remote in room.remoteParticipants.values {
            for pub in remote.trackPublications.values {
                guard let remotePub = pub as? RemoteTrackPublication,
                      remotePub.kind == .audio,
                      !remotePub.isSubscribed,
                      LiveKitVoiceTransport.isStreamAudioPublication(remotePub, on: remote) else {
                    continue
                }
                try? await remotePub.set(subscribed: true)
                guard expectedGeneration == streamGeneration else { return }
            }
        }
        applyAllRemoteStreamAudioVolumes()
    }

    fileprivate func handleRemoteTrackPublished(
        generation: UInt64,
        participant: RemoteParticipant,
        publication: RemoteTrackPublication
    ) {
        guard generation == streamGeneration, let streamRoom else { return }
        if publication.kind == .audio,
           !publication.isSubscribed,
           LiveKitVoiceTransport.isStreamAudioPublication(publication, on: participant) {
            Task { @MainActor [weak self, weak streamRoom] in
                try? await publication.set(subscribed: true)
                guard let self,
                      generation == self.streamGeneration,
                      let currentRoom = self.streamRoom,
                      let streamRoom,
                      streamRoom === currentRoom else {
                    return
                }
                self.applyAllRemoteStreamAudioVolumes()
                self.rebuildRemoteVideoTracks()
                self.onMediaChange?()
            }
            return
        }
        _ = streamRoom
        rebuildRemoteVideoTracks()
        onMediaChange?()
    }

    fileprivate func handleRoomTopologyChanged(generation: UInt64) {
        guard generation == streamGeneration else { return }
        applyAllRemoteStreamAudioVolumes()
        rebuildRemoteVideoTracks()
        onMediaChange?()
    }

    fileprivate func handleRoomDisconnected(generation: UInt64, error: LiveKitError?) {
        guard generation == streamGeneration else { return }
        let priorNodeID = state.streamNodeID
        let priorRegion = state.streamNodeRegion
        let priorRoom = state.liveRoomName
        streamRoom = nil
        delegateProxy = nil
        activeStreamURL = nil
        activeRole = nil
        isScreenShareEnabled = false
        screenShareCaptureBackend = nil
        remoteVideoTracks = []
        if let error {
            let redacted = Self.redactSensitiveText(error.localizedDescription)
            state = SplitStreamRoomState(
                status: .failed,
                streamNodeID: priorNodeID,
                streamNodeRegion: priorRegion,
                liveRoomName: priorRoom,
                errorMessage: redacted
            )
        } else {
            state = .disconnected
        }
        onMediaChange?()
    }

    private func rebuildRemoteVideoTracks() {
        guard let streamRoom else {
            remoteVideoTracks = []
            return
        }
        var nextTracks: [RemoteVideoTrackInfo] = []
        for remote in streamRoom.remoteParticipants.values {
            guard let remoteID = remote.identity?.stringValue, !remoteID.isEmpty else { continue }
            let isWhip = LiveKitVoiceTransport.isWhipParticipant(remote)
            let associatedAudioPub = remote.trackPublications.values.first { pub in
                pub.kind == .audio && (pub.source == .screenShareAudio || isWhip)
            }
            for publication in remote.trackPublications.values where publication.kind == .video {
                let source: MediaPublishSource = (publication.source == .screenShareVideo || isWhip) ? .screenShare : .camera
                let kind: LiveStreamKind = isWhip ? .whipIngress : (source == .screenShare ? .screenShare : .camera)
                let videoQoS = videoQoSSnapshotsByTrackID[publication.sid.stringValue]
                nextTracks.append(
                    RemoteVideoTrackInfo(
                        id: publication.sid.stringValue,
                        participantID: remoteID,
                        source: source,
                        isSubscribed: publication.isSubscribed,
                        isMuted: publication.isMuted,
                        trackName: publication.name,
                        streamKind: kind,
                        width: videoQoS?.width ?? publication.dimensions.map { Int($0.width) },
                        height: videoQoS?.height ?? publication.dimensions.map { Int($0.height) },
                        fps: videoQoS?.fps,
                        hasAudioTrack: associatedAudioPub != nil,
                        audioTrackID: associatedAudioPub?.sid.stringValue,
                        codec: videoQoS?.codec
                    )
                )
            }
        }
        nextTracks.sort { $0.id < $1.id }
        remoteVideoTracks = nextTracks
    }

    private func applyRemoteStreamAudioState(trackID: String) {
        guard let streamRoom else { return }
        for remote in streamRoom.remoteParticipants.values {
            let matchedVideo = remote.trackPublications.values.first {
                $0.kind == .video && $0.sid.stringValue == trackID
            }
            for pub in remote.trackPublications.values where pub.kind == .audio {
                let isDirectAudioMatch = pub.sid.stringValue == trackID
                let isStreamAudioForVideo = (matchedVideo != nil)
                    && LiveKitVoiceTransport.isStreamAudioPublication(pub, on: remote)
                guard isDirectAudioMatch || isStreamAudioForVideo,
                      let audioTrack = pub.track as? RemoteAudioTrack else {
                    continue
                }
                audioTrack.volume = effectiveStreamAudioVolume(for: pub, on: remote)
            }
        }
    }

    private func applyAllRemoteStreamAudioVolumes() {
        guard let streamRoom else { return }
        for remote in streamRoom.remoteParticipants.values {
            for pub in remote.trackPublications.values where pub.kind == .audio {
                guard LiveKitVoiceTransport.isStreamAudioPublication(pub, on: remote),
                      let audioTrack = pub.track as? RemoteAudioTrack else {
                    continue
                }
                audioTrack.volume = effectiveStreamAudioVolume(for: pub, on: remote)
            }
        }
    }

    private func effectiveStreamAudioVolume(for publication: TrackPublication, on participant: RemoteParticipant) -> Double {
        if isParentDeafened {
            return 0.0
        }
        let audioSID = publication.sid.stringValue
        let associatedVideoSID: String? = {
            if publication.source == .screenShareAudio,
               let screenPub = participant.trackPublications.values.first(where: { $0.kind == .video && $0.source == .screenShareVideo }) {
                return screenPub.sid.stringValue
            }
            return participant.trackPublications.values.first { $0.kind == .video }?.sid.stringValue
        }()
        let isMuted = remoteStreamAudioMutedIDs.contains(audioSID)
            || (associatedVideoSID.map { remoteStreamAudioMutedIDs.contains($0) } ?? false)
        if isMuted {
            return 0.0
        }
        let uiVolume = remoteStreamAudioVolumes[audioSID]
            ?? associatedVideoSID.flatMap { remoteStreamAudioVolumes[$0] }
            ?? 1.0
        return min(10.0, max(0.0, uiVolume.isFinite ? uiVolume : 1.0))
    }

    public static func redactSensitiveText(_ raw: String) -> String {
        var sanitized = raw
        if let urlRegex = try? NSRegularExpression(pattern: #"wss?://[^\s\)]+"#) {
            let matches = urlRegex.matches(in: sanitized, range: NSRange(sanitized.startIndex..., in: sanitized)).reversed()
            for match in matches {
                if let range = Range(match.range, in: sanitized) {
                    let original = String(sanitized[range])
                    sanitized.replaceSubrange(range, with: mumboRedactedURLString(original))
                }
            }
        }
        if let jwtRegex = try? NSRegularExpression(pattern: #"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#) {
            sanitized = jwtRegex.stringByReplacingMatches(
                in: sanitized,
                range: NSRange(sanitized.startIndex..., in: sanitized),
                withTemplate: "[REDACTED_JWT]"
            )
        }
        return sanitized
    }
}

private final class SplitStreamRoomDelegateProxy: NSObject, RoomDelegate, @unchecked Sendable {
    private weak var owner: SplitNodeStreamRoomManager?
    private let generation: UInt64

    init(owner: SplitNodeStreamRoomManager, generation: UInt64) {
        self.owner = owner
        self.generation = generation
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.handleRoomDisconnected(generation: self.generation, error: error)
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.handleRemoteTrackPublished(
                generation: self.generation,
                participant: participant,
                publication: publication
            )
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnpublishTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.handleRoomTopologyChanged(generation: self.generation)
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.handleRoomTopologyChanged(generation: self.generation)
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.handleRoomTopologyChanged(generation: self.generation)
        }
    }

    func room(
        _ room: Room,
        participant: Participant,
        trackPublication: TrackPublication,
        didUpdateIsMuted isMuted: Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.owner?.handleRoomTopologyChanged(generation: self.generation)
        }
    }
}
