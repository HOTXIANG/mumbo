import Foundation
import LiveKit
#if os(iOS)
import AVFAudio
#endif

/// Physical output route category used to decide whether to override the default port.
public enum MumboCallAudioRoutePort: Equatable, Sendable {
    case builtInSpeaker
    case builtInReceiver
    case external
}

/// Output port override passed to `AVAudioSession.overrideOutputAudioPort(_:)`.
public enum MumboCallAudioPortOverride: Equatable, Sendable {
    case none
    case speaker
}

/// Pure route-override policy that never hijacks external outputs (Bluetooth, wired, CarPlay, AirPlay)
/// or overrides the port before the session is active / when outputs are empty.
public enum MumboCallAudioRoutePolicy {
    public static func outputPortOverride(
        speakerPreferred: Bool,
        currentOutputs: [MumboCallAudioRoutePort],
        isSessionActive: Bool = true
    ) -> MumboCallAudioPortOverride {
        if !isSessionActive || currentOutputs.isEmpty || currentOutputs.contains(.external) {
            return .none
        }
        return speakerPreferred ? .speaker : .none
    }
}

/// The audio operations a call needs from the system and from LiveKit.
public protocol MumboCallAudioBackend: AnyObject, Sendable {
    /// Lets LiveKit configure and activate `AVAudioSession` by itself.
    func setAutomaticSessionConfiguration(_ isEnabled: Bool)
    /// Sets category and mode without activating the session; only overrides output port when active.
    func configureCallSession(speakerPreferred: Bool, isSessionActive: Bool) throws
    /// Allows or forbids the LiveKit audio engine to run. LiveKit keeps pending requests while forbidden.
    func setEngineAllowed(_ isAllowed: Bool) throws
}

/// Decides who activates the iOS audio session during a call.
///
/// With CallKit the system activates it, so the LiveKit engine must stay stopped until CallKit says
/// the session is active. Without CallKit, LiveKit configures and activates the session itself.
public final class MumboCallAudioSession: @unchecked Sendable {
    private struct State {
        var usesSystemCalls = false
        var isInCall = false
        /// CallKit owns the session of the current call. Turned off when CallKit fails.
        var isSystemOwned = false
        var isSystemActivated = false
        var isInterrupted = false
        var isSpeakerPreferred = true
    }

    private let lock = NSLock()
    private let backend: any MumboCallAudioBackend
    private var state = State()

    public init(backend: any MumboCallAudioBackend) {
        self.backend = backend
    }

    /// Whether the app must leave `AVAudioSession.setActive` to CallKit.
    public var isSystemOwned: Bool {
        lock.withLock { state.isSystemOwned }
    }

    /// `false` while a call waits for CallKit, is on hold or is interrupted, so silence is expected.
    public var isAudioRunning: Bool {
        lock.withLock { Self.isEngineAllowed(state) }
    }

    public func setUsesSystemCalls(_ usesSystemCalls: Bool) {
        lock.withLock { state.usesSystemCalls = usesSystemCalls }
    }

    /// Must run before LiveKit starts its engine for a call.
    public func callWillStart() {
        lock.withLock {
            // A channel switch re-enters here while the same system call is still active.
            if !state.isInCall {
                state.isInterrupted = false
            }
            state.isInCall = true
            state.isSystemOwned = state.usesSystemCalls
            applyLocked()
        }
    }

    public func callDidEnd() {
        lock.withLock {
            state.isInCall = false
            state.isInterrupted = false
            if state.isSystemOwned, !state.isSystemActivated {
                releaseLocked()
            }
        }
    }

    public func systemDidActivate() {
        lock.withLock {
            guard state.isInCall, state.isSystemOwned else { return }
            state.isSystemActivated = true
            applyLocked()
        }
    }

    public func systemDidDeactivate() {
        lock.withLock {
            state.isSystemActivated = false
            guard state.isSystemOwned else { return }
            if state.isInCall {
                try? backend.setEngineAllowed(false)
            } else {
                releaseLocked()
            }
        }
    }

    /// Clears CallKit ownership after `providerDidReset` when `didDeactivate` may never arrive.
    public func systemDidReset() {
        lock.withLock {
            state.isSystemActivated = false
            guard state.isSystemOwned else { return }
            releaseLocked()
        }
    }

    /// Hands the current call back to LiveKit when CallKit rejects it or never activates the session.
    public func takeOverFromSystem() {
        lock.withLock {
            guard state.isInCall, state.isSystemOwned else { return }
            state.isSystemOwned = false
            state.isSystemActivated = false
            applyLocked()
        }
    }

    /// Only for calls without CallKit. CallKit reports interruptions as hold.
    public func setInterrupted(_ isInterrupted: Bool) {
        lock.withLock {
            guard state.isInCall, !state.isSystemOwned, state.isInterrupted != isInterrupted else { return }
            state.isInterrupted = isInterrupted
            applyLocked()
        }
    }

    public func setSpeakerPreferred(_ isPreferred: Bool) {
        lock.withLock {
            guard state.isSpeakerPreferred != isPreferred else { return }
            state.isSpeakerPreferred = isPreferred
            if state.isInCall, state.isSystemOwned {
                try? backend.configureCallSession(
                    speakerPreferred: isPreferred,
                    isSessionActive: state.isSystemActivated
                )
            }
        }
    }

    private static func isEngineAllowed(_ state: State) -> Bool {
        state.isSystemOwned ? state.isSystemActivated : !state.isInterrupted
    }

    /// Restores LiveKit defaults after a system call, so audio tests outside a call keep working.
    private func releaseLocked() {
        state.isSystemOwned = false
        state.isSystemActivated = false
        backend.setAutomaticSessionConfiguration(true)
        try? backend.setEngineAllowed(true)
    }

    private func applyLocked() {
        backend.setAutomaticSessionConfiguration(!state.isSystemOwned)
        if state.isSystemOwned {
            do {
                try backend.configureCallSession(
                    speakerPreferred: state.isSpeakerPreferred,
                    isSessionActive: state.isSystemActivated
                )
            } catch {
                // A call with app-managed audio is better than a silent system call.
                state.isSystemOwned = false
                state.isSystemActivated = false
                backend.setAutomaticSessionConfiguration(true)
            }
        }
        try? backend.setEngineAllowed(Self.isEngineAllowed(state))
    }
}

#if os(iOS)
/// Touches `AudioManager.shared` only when a call starts, per Mumbo's audio lifecycle rule.
final class LiveKitCallAudioBackend: MumboCallAudioBackend {
    func setAutomaticSessionConfiguration(_ isEnabled: Bool) {
        AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = isEnabled
    }

    func configureCallSession(speakerPreferred: Bool, isSessionActive: Bool) throws {
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP, .allowAirPlay]
        if speakerPreferred {
            options.insert(.defaultToSpeaker)
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
        guard isSessionActive else { return }
        let ports = session.currentRoute.outputs.map { output -> MumboCallAudioRoutePort in
            switch output.portType {
            case .builtInSpeaker:
                return .builtInSpeaker
            case .builtInReceiver:
                return .builtInReceiver
            default:
                return .external
            }
        }
        let override = MumboCallAudioRoutePolicy.outputPortOverride(
            speakerPreferred: speakerPreferred,
            currentOutputs: ports,
            isSessionActive: true
        )
        try? session.overrideOutputAudioPort(override == .speaker ? .speaker : .none)
    }

    func setEngineAllowed(_ isAllowed: Bool) throws {
        try AudioManager.shared.setEngineAvailability(isAllowed ? .default : .none)
    }
}
#endif
