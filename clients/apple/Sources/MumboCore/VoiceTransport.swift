import Foundation

public enum VoiceConnectionState: Equatable, Sendable {
    case disconnected
    case connecting(roomName: String)
    case connected(roomName: String)
    case failed(String)
}

/// Abstraction boundary between Mumbo's SwiftUI client and the underlying voice transport.
/// In M2, `LiveKitVoiceTransport` conforms to this protocol using `livekit/client-sdk-swift`,
/// while unit tests and SwiftUI previews use `MockVoiceTransport` offline.
@MainActor
public protocol VoiceTransport: AnyObject {
    var connectionState: VoiceConnectionState { get }
    var isMuted: Bool { get }
    var isDeafened: Bool { get }
    var participants: [MumboParticipant] { get }

    func connect(using joinToken: JoinTokenResponse) async throws
    func disconnect() async
    func setMuted(_ muted: Bool) async throws
    func setDeafened(_ deafened: Bool) async throws
}

/// In-memory `VoiceTransport` implementation for offline tests and previews.
@MainActor
public final class MockVoiceTransport: VoiceTransport {
    public private(set) var connectionState: VoiceConnectionState = .disconnected
    public private(set) var isMuted: Bool = false
    public private(set) var isDeafened: Bool = false
    public var participants: [MumboParticipant] = []

    public private(set) var lastJoinToken: JoinTokenResponse?

    public init(participants: [MumboParticipant] = []) {
        self.participants = participants
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        connectionState = .connecting(roomName: joinToken.roomName)
        lastJoinToken = joinToken
        connectionState = .connected(roomName: joinToken.roomName)
    }

    public func disconnect() async {
        connectionState = .disconnected
        lastJoinToken = nil
    }

    public func setMuted(_ muted: Bool) async throws {
        isMuted = muted
    }

    public func setDeafened(_ deafened: Bool) async throws {
        isDeafened = deafened
        if deafened {
            isMuted = true
        }
    }
}
