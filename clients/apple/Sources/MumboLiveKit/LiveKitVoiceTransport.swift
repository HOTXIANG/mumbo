import Foundation
import LiveKit
import MumboCore

/// `VoiceTransport` implementation backed by `livekit/client-sdk-swift` v2.
///
/// Obeys NeoMumble's Audio Lifecycle Rule: the LiveKit `Room` and microphone
/// capture are only created/enabled when `connect(using:)` is invoked.
@MainActor
public final class LiveKitVoiceTransport: VoiceTransport {
    public private(set) var connectionState: VoiceConnectionState = .disconnected {
        didSet { onStateChange?() }
    }
    public private(set) var isMuted: Bool = false
    public private(set) var isDeafened: Bool = false
    public private(set) var participants: [MumboParticipant] = []
    public var onStateChange: (() -> Void)?

    private var room: Room?
    private var delegateProxy: RoomDelegateProxy?
    private var activeChannelID: String = ""
    private var activeRoomName: String = ""

    public init() {}

    public func connect(using joinToken: JoinTokenResponse) async throws {
        // Always tear down any prior room before joining a new channel.
        if room != nil {
            await disconnect()
        }

        activeChannelID = joinToken.channelID
        activeRoomName = joinToken.roomName
        connectionState = .connecting(roomName: joinToken.roomName)

        let newRoom = Room()
        let proxy = RoomDelegateProxy(owner: self)
        newRoom.add(delegate: proxy)

        self.room = newRoom
        self.delegateProxy = proxy

        do {
            try await newRoom.connect(url: joinToken.url, token: joinToken.token)
            applyRemoteAudioPlayoutMute(isDeafened, in: newRoom)

            let shouldEnableMic = !isMuted && !isDeafened
            try await newRoom.localParticipant.setMicrophone(enabled: shouldEnableMic)

            connectionState = .connected(roomName: joinToken.roomName)
            rebuildParticipants()
        } catch {
            newRoom.remove(delegate: proxy)
            await newRoom.disconnect()
            self.room = nil
            self.delegateProxy = nil
            self.participants = []
            self.activeChannelID = ""
            self.activeRoomName = ""
            connectionState = .failed(error.localizedDescription)
            throw error
        }
    }

    public func disconnect() async {
        let existingRoom = room
        let existingProxy = delegateProxy

        room = nil
        delegateProxy = nil
        activeChannelID = ""
        activeRoomName = ""
        participants = []

        if let existingRoom {
            if let existingProxy {
                existingRoom.remove(delegate: existingProxy)
            }
            await existingRoom.disconnect()
        }

        connectionState = .disconnected
    }

    public func setMuted(_ muted: Bool) async throws {
        isMuted = muted
        if let room, case .connected = connectionState {
            let shouldEnableMic = !muted && !isDeafened
            try await room.localParticipant.setMicrophone(enabled: shouldEnableMic)
        }
        rebuildParticipants()
    }

    public func setDeafened(_ deafened: Bool) async throws {
        isDeafened = deafened
        if deafened {
            isMuted = true
        }
        if let room {
            applyRemoteAudioPlayoutMute(deafened, in: room)
            if case .connected = connectionState {
                let shouldEnableMic = !isMuted && !deafened
                try await room.localParticipant.setMicrophone(enabled: shouldEnableMic)
            }
        }
        rebuildParticipants()
    }

    // MARK: - Participant & Audio Sync

    fileprivate func handleRoomDidUpdateParticipants() {
        rebuildParticipants()
    }

    fileprivate func handleRoomDidSubscribeRemoteTrack(_ publication: RemoteTrackPublication) {
        if publication.kind == .audio, let audioTrack = publication.track as? RemoteAudioTrack {
            let targetVolume: Double = isDeafened ? 0.0 : 1.0
            Task.detached(priority: .userInitiated) {
                audioTrack.volume = targetVolume
            }
        }
        rebuildParticipants()
    }

    fileprivate func handleRoomDidDisconnect(error: LiveKitError?) {
        guard room != nil else { return }
        room = nil
        delegateProxy = nil
        participants = []
        activeChannelID = ""
        activeRoomName = ""

        if let error {
            connectionState = .failed(error.localizedDescription)
        } else {
            connectionState = .disconnected
        }
    }

    private func rebuildParticipants() {
        guard let room else {
            participants = []
            onStateChange?()
            return
        }

        var mapped: [MumboParticipant] = []

        if let localID = room.localParticipant.identity?.stringValue, !localID.isEmpty {
            let localName = (room.localParticipant.name?.isEmpty == false)
                ? room.localParticipant.name!
                : localID
            mapped.append(
                MumboParticipant(
                    id: localID,
                    displayName: localName,
                    channelID: activeChannelID,
                    isMuted: isMuted || !room.localParticipant.isMicrophoneEnabled(),
                    isDeafened: isDeafened,
                    talkingState: room.localParticipant.isSpeaking ? .talking : .passive
                )
            )
        }

        for remote in room.remoteParticipants.values {
            guard let remoteID = remote.identity?.stringValue, !remoteID.isEmpty else { continue }
            let remoteName = (remote.name?.isEmpty == false) ? remote.name! : remoteID
            mapped.append(
                MumboParticipant(
                    id: remoteID,
                    displayName: remoteName,
                    channelID: activeChannelID,
                    isMuted: !remote.isMicrophoneEnabled(),
                    isDeafened: false,
                    talkingState: remote.isSpeaking ? .talking : .passive
                )
            )
        }

        mapped.sort { lhs, rhs in
            let cmp = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }

        participants = mapped
        onStateChange?()
    }

    private func applyRemoteAudioPlayoutMute(_ muted: Bool, in room: Room) {
        let targetVolume: Double = muted ? 0.0 : 1.0
        let tracks: [RemoteAudioTrack] = room.remoteParticipants.values.flatMap { participant in
            participant.trackPublications.values.compactMap { publication in
                guard publication.kind == .audio else { return nil }
                return publication.track as? RemoteAudioTrack
            }
        }
        guard !tracks.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            for track in tracks {
                track.volume = targetVolume
            }
        }
    }
}

private final class RoomDelegateProxy: NSObject, RoomDelegate, @unchecked Sendable {
    weak var owner: LiveKitVoiceTransport?

    init(owner: LiveKitVoiceTransport) {
        self.owner = owner
    }

    func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, didUpdateSpeakingParticipants participants: [Participant]) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, participant: Participant, didUpdateName name: String) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, participant: LocalParticipant, didPublishTrack publication: LocalTrackPublication) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, participant: LocalParticipant, didUnpublishTrack publication: LocalTrackPublication) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnpublishTrack publication: RemoteTrackPublication) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor [weak self] in
            self?.owner?.handleRoomDidSubscribeRemoteTrack(publication)
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
        notifyParticipantsChanged()
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor [weak self] in
            self?.owner?.handleRoomDidDisconnect(error: error)
        }
    }

    private func notifyParticipantsChanged() {
        Task { @MainActor [weak self] in
            self?.owner?.handleRoomDidUpdateParticipants()
        }
    }
}
