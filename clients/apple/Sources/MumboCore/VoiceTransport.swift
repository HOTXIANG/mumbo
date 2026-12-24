import Foundation

public enum VoiceConnectionState: Equatable, Sendable {
    case disconnected
    case connecting(roomName: String)
    case connected(roomName: String)
    case failed(String)
}

/// Abstraction boundary between Mumbo's SwiftUI client and the underlying voice transport.
/// `LiveKitVoiceTransport` (in `MumboLiveKit`) conforms to this protocol using `livekit/client-sdk-swift`,
/// while unit tests and SwiftUI previews use `MockVoiceTransport` offline.
@MainActor
public protocol VoiceTransport: AnyObject {
    var connectionState: VoiceConnectionState { get }
    var isMuted: Bool { get }
    var isDeafened: Bool { get }
    var participants: [MumboParticipant] { get }
    var onStateChange: (() -> Void)? { get set }

    func connect(using joinToken: JoinTokenResponse) async throws
    func disconnect() async
    func setMuted(_ muted: Bool) async throws
    func setDeafened(_ deafened: Bool) async throws
}

/// In-memory `VoiceTransport` implementation for offline tests and previews.
@MainActor
public final class MockVoiceTransport: VoiceTransport {
    public private(set) var connectionState: VoiceConnectionState = .disconnected {
        didSet { onStateChange?() }
    }
    public private(set) var isMuted: Bool = false {
        didSet { onStateChange?() }
    }
    public private(set) var isDeafened: Bool = false {
        didSet { onStateChange?() }
    }
    public var participants: [MumboParticipant] = [] {
        didSet { onStateChange?() }
    }
    public var onStateChange: (() -> Void)?

    public private(set) var lastJoinToken: JoinTokenResponse?
    public private(set) var connectCallCount: Int = 0
    public private(set) var disconnectCallCount: Int = 0

    public init(participants: [MumboParticipant] = []) {
        self.participants = participants
    }

    public func connect(using joinToken: JoinTokenResponse) async throws {
        connectCallCount += 1
        connectionState = .connecting(roomName: joinToken.roomName)
        lastJoinToken = joinToken
        connectionState = .connected(roomName: joinToken.roomName)
    }

    public func disconnect() async {
        disconnectCallCount += 1
        lastJoinToken = nil
        connectionState = .disconnected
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

    /// Simulates a real-time transport state change (e.g., speaking indicator update).
    public func emitStateChange() {
        onStateChange?()
    }
}
