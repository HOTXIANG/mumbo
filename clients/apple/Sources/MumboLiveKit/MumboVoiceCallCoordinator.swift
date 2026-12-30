import Foundation

/// Parses the `MumboCallKitEnabled` Info.plist flag.
public enum MumboCallKitFlagParser {
    public static func isEnabled(_ value: Any?) -> Bool {
        if let flag = value as? Bool {
            return flag
        }
        return (value as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased() == "YES"
    }
}

/// The parts of a voice session that the system call screen shows.
public struct MumboVoiceCallSnapshot: Equatable, Sendable {
    public static let idle = MumboVoiceCallSnapshot(isInCall: false, isConnected: false, channelName: "", isMuted: false)

    /// True from joining until leaving, including reconnects and channel switches.
    public var isInCall: Bool
    public var isConnected: Bool
    public var channelName: String
    public var isMuted: Bool

    public init(isInCall: Bool, isConnected: Bool, channelName: String, isMuted: Bool) {
        self.isInCall = isInCall
        self.isConnected = isConnected
        self.channelName = channelName
        self.isMuted = isMuted
    }
}

/// Requests made to the system call service. `MumboCallKitService` implements it with CallKit.
@MainActor
public protocol MumboSystemCallService: AnyObject {
    var delegate: (any MumboSystemCallServiceDelegate)? { get set }
    func startCall(id: UUID, name: String) async throws
    func reportConnected(id: UUID)
    func updateName(id: UUID, name: String)
    func setMuted(id: UUID, isMuted: Bool)
    func setOnHold(id: UUID, isOnHold: Bool)
    func endCall(id: UUID)
    func reportFailed(id: UUID)
}

/// Actions taken on the system call screen, and audio changes made by the system.
@MainActor
public protocol MumboSystemCallServiceDelegate: AnyObject {
    func systemCallDidRequestEnd(id: UUID) async
    /// Returns whether the app now has the requested mute state.
    func systemCallDidRequestMute(id: UUID, isMuted: Bool) async -> Bool
    func systemCallDidChangeHold(id: UUID, isOnHold: Bool)
    func systemCallAudioDidActivate()
    func systemCallAudioDidDeactivate()
    /// Every call of another app or the phone has ended.
    func systemCallOtherCallsDidEnd()
    func systemCallServiceDidReset() async
}

/// Keeps one system call in step with the Mumbo voice session. Without a system call service, it
/// only handles audio interruptions, and background audio keeps the voice session running.
@MainActor
public final class MumboVoiceCallCoordinator {
    public struct Actions {
        public var endCall: @MainActor () async -> Void
        /// Returns whether the app now has the requested mute state.
        public var setMuted: @MainActor (Bool) async -> Bool
        public var showStatus: @MainActor (String) -> Void

        public init(
            endCall: @escaping @MainActor () async -> Void,
            setMuted: @escaping @MainActor (Bool) async -> Bool,
            showStatus: @escaping @MainActor (String) -> Void
        ) {
            self.endCall = endCall
            self.setMuted = setMuted
            self.showStatus = showStatus
        }
    }

    private struct SystemCall {
        let id: UUID
        var name: String
        var isStarted = false
        var isConnected = false
        var isMuted = false
        var isOnHold = false
        /// The user ended the call on the system screen and Mumbo is still leaving the channel.
        var isEnding = false
    }

    private let audioSession: MumboCallAudioSession
    private let service: (any MumboSystemCallService)?
    private let actions: Actions
    private let activationTimeout: Duration
    private var snapshot = MumboVoiceCallSnapshot.idle
    private var call: SystemCall?
    /// The system refused the current session, so it continues with background audio only.
    private var isSystemCallUnavailable = false
    private var isInterrupted = false
    private var activationTask: Task<Void, Never>?

    public init(
        audioSession: MumboCallAudioSession,
        service: (any MumboSystemCallService)?,
        actions: Actions,
        activationTimeout: Duration = .seconds(5)
    ) {
        self.audioSession = audioSession
        self.service = service
        self.actions = actions
        self.activationTimeout = activationTimeout
        audioSession.setUsesSystemCalls(service != nil)
        service?.delegate = self
    }

    public func update(_ next: MumboVoiceCallSnapshot) {
        guard next != snapshot else { return }
        snapshot = next
        guard next.isInCall else {
            finishCall()
            return
        }
        if call == nil {
            startCallIfPossible()
        } else {
            syncCall()
        }
    }

    // MARK: - System call

    private func startCallIfPossible() {
        guard let service, !isSystemCallUnavailable else { return }
        let id = UUID()
        let name = snapshot.channelName
        call = SystemCall(id: id, name: name)
        Task { [weak self] in
            do {
                try await service.startCall(id: id, name: name)
                self?.callDidStart(id: id)
            } catch {
                self?.callDidFailToStart(id: id)
            }
        }
    }

    private func callDidStart(id: UUID) {
        guard call?.id == id else {
            // Left the channel before the system accepted the call.
            service?.endCall(id: id)
            return
        }
        call?.isStarted = true
        syncCall()
        let timeout = activationTimeout
        activationTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self, let call = self.call, call.id == id, !call.isOnHold else { return }
            // iOS sometimes accepts a call but never activates its audio session.
            if !self.audioSession.isAudioRunning {
                self.takeOverAudio()
            }
        }
    }

    /// Runs the rest of this voice session, including channel switches, with app-managed audio.
    private func takeOverAudio() {
        audioSession.setUsesSystemCalls(false)
        audioSession.takeOverFromSystem()
    }

    private func callDidFailToStart(id: UUID) {
        guard call?.id == id else { return }
        call = nil
        isSystemCallUnavailable = true
        takeOverAudio()
    }

    private func syncCall() {
        guard let service, var current = call, current.isStarted, !current.isEnding else { return }
        if snapshot.isConnected, !current.isConnected {
            current.isConnected = true
            service.reportConnected(id: current.id)
        }
        // The name is briefly empty while switching channels.
        if !snapshot.channelName.isEmpty, snapshot.channelName != current.name {
            current.name = snapshot.channelName
            service.updateName(id: current.id, name: current.name)
        }
        let isMuteChanged = snapshot.isMuted != current.isMuted
        current.isMuted = snapshot.isMuted
        call = current
        if isMuteChanged {
            service.setMuted(id: current.id, isMuted: current.isMuted)
        }
    }

    private func finishCall() {
        activationTask?.cancel()
        activationTask = nil
        isSystemCallUnavailable = false
        isInterrupted = false
        audioSession.setUsesSystemCalls(service != nil)
        guard let ended = call else { return }
        call = nil
        guard ended.isStarted, !ended.isEnding else { return }
        if ended.isConnected {
            service?.endCall(id: ended.id)
        } else {
            service?.reportFailed(id: ended.id)
        }
    }

    // MARK: - Interruptions without a system call

    public func audioInterruptionDidBegin() {
        guard snapshot.isInCall, !audioSession.isSystemOwned, !isInterrupted else { return }
        isInterrupted = true
        audioSession.setInterrupted(true)
        actions.showStatus("Voice is paused by another app or call")
    }

    public func audioInterruptionDidEnd(shouldResume: Bool) {
        if shouldResume {
            resumeAfterInterruption()
        }
    }

    /// iOS does not always report the end of an interruption, so returning to the app also resumes voice.
    public func appDidBecomeActive() {
        resumeAfterInterruption()
    }

    private func resumeAfterInterruption() {
        guard isInterrupted else { return }
        isInterrupted = false
        audioSession.setInterrupted(false)
        actions.showStatus("Voice resumed")
    }
}

extension MumboVoiceCallCoordinator: MumboSystemCallServiceDelegate {
    public func systemCallDidRequestEnd(id: UUID) async {
        guard call?.id == id, call?.isEnding == false else { return }
        call?.isEnding = true
        await actions.endCall()
    }

    public func systemCallDidRequestMute(id: UUID, isMuted: Bool) async -> Bool {
        guard call?.id == id else { return false }
        // Requests made by `syncCall` come back here with the state the app already has.
        guard snapshot.isMuted != isMuted else { return true }
        let previous = call?.isMuted ?? false
        // Set first, so the app's own mute change is not sent back to the system.
        call?.isMuted = isMuted
        let isApplied = await actions.setMuted(isMuted)
        if !isApplied, call?.id == id {
            call?.isMuted = previous
        }
        return isApplied
    }

    public func systemCallDidChangeHold(id: UUID, isOnHold: Bool) {
        guard call?.id == id, call?.isOnHold != isOnHold else { return }
        call?.isOnHold = isOnHold
        actions.showStatus(isOnHold ? "Voice is on hold during another call" : "Voice resumed")
    }

    public func systemCallAudioDidActivate() {
        activationTask?.cancel()
        activationTask = nil
        audioSession.systemDidActivate()
    }

    public func systemCallAudioDidDeactivate() {
        audioSession.systemDidDeactivate()
    }

    public func systemCallOtherCallsDidEnd() {
        guard let call, call.isOnHold else { return }
        service?.setOnHold(id: call.id, isOnHold: false)
    }

    public func systemCallServiceDidReset() async {
        activationTask?.cancel()
        activationTask = nil
        audioSession.systemDidReset()
        guard call != nil else { return }
        call?.isEnding = true
        await actions.endCall()
    }
}
