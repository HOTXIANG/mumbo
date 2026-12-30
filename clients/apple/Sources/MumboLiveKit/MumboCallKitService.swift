#if os(iOS)
import AVFAudio
import CallKit
import Combine
import Foundation
import MumboCore
import UIKit

/// CallKit implementation of `MumboSystemCallService`. Mumbo has no incoming calls, so every call
/// is an outgoing one that starts when the user joins a voice channel.
@MainActor
public final class MumboCallKitService: NSObject, MumboSystemCallService {
    public weak var delegate: (any MumboSystemCallServiceDelegate)?

    private let provider: CXProvider
    private let callController = CXCallController()
    private let callObserver = CXCallObserver()
    private var ownCallIDs: Set<UUID> = []

    public override init() {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        configuration.includesCallsInRecents = false
        provider = CXProvider(configuration: configuration)
        super.init()
        // A nil queue delivers every callback on the main queue.
        provider.setDelegate(self, queue: nil)
        callObserver.setDelegate(self, queue: nil)
    }

    deinit {
        provider.invalidate()
    }

    public func startCall(id: UUID, name: String) async throws {
        ownCallIDs.insert(id)
        let action = CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: name))
        action.isVideo = false
        do {
            try await callController.request(CXTransaction(action: action))
        } catch {
            ownCallIDs.remove(id)
            throw error
        }
        updateName(id: id, name: name)
    }

    public func reportConnected(id: UUID) {
        provider.reportOutgoingCall(with: id, connectedAt: nil)
    }

    public func updateName(id: UUID, name: String) {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: name)
        update.localizedCallerName = name
        update.hasVideo = false
        update.supportsHolding = true
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        provider.reportCall(with: id, updated: update)
    }

    public func setMuted(id: UUID, isMuted: Bool) {
        request(CXSetMutedCallAction(call: id, muted: isMuted))
    }

    public func setOnHold(id: UUID, isOnHold: Bool) {
        request(CXSetHeldCallAction(call: id, onHold: isOnHold))
    }

    public func endCall(id: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.callController.request(CXTransaction(action: CXEndCallAction(call: id)))
            } catch {
                // Never leave a finished call on the system screen.
                self.provider.reportCall(with: id, endedAt: nil, reason: .remoteEnded)
            }
        }
    }

    public func reportFailed(id: UUID) {
        provider.reportCall(with: id, endedAt: nil, reason: .failed)
    }

    private func request(_ action: CXCallAction) {
        callController.request(CXTransaction(action: action)) { error in
            guard let error else { return }
            let nsError = error as NSError
            MumboDiagnosticsLogBuffer.shared.log(
                level: .warning,
                category: .audio,
                message: "CallKit rejected a request",
                metadata: ["domain": nsError.domain, "code": "\(nsError.code)"]
            )
        }
    }
}

extension MumboCallKitService: CXProviderDelegate {
    nonisolated public func providerDidReset(_ provider: CXProvider) {
        Task { @MainActor in
            ownCallIDs.removeAll()
            await delegate?.systemCallServiceDidReset()
        }
    }

    nonisolated public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        // The channel join is already running. `reportConnected` follows when it succeeds.
        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: nil)
        action.fulfill()
    }

    nonisolated public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        let id = action.callUUID
        Task { @MainActor in
            await delegate?.systemCallDidRequestEnd(id: id)
        }
        // Leaving the channel waits for the network, which can outlast the CallKit action timeout.
        action.fulfill()
    }

    nonisolated public func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        Task { @MainActor in
            let isApplied = await delegate?.systemCallDidRequestMute(
                id: action.callUUID,
                isMuted: action.isMuted
            ) ?? false
            if isApplied {
                action.fulfill()
            } else {
                action.fail()
            }
        }
    }

    nonisolated public func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        Task { @MainActor in
            delegate?.systemCallDidChangeHold(id: action.callUUID, isOnHold: action.isOnHold)
            action.fulfill()
        }
    }

    nonisolated public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        Task { @MainActor in
            delegate?.systemCallAudioDidActivate()
        }
    }

    nonisolated public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        Task { @MainActor in
            delegate?.systemCallAudioDidDeactivate()
        }
    }
}

extension MumboCallKitService: CXCallObserverDelegate {
    nonisolated public func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let changedID = call.uuid
        let hasEnded = call.hasEnded
        let activeIDs = callObserver.calls.filter { !$0.hasEnded }.map(\.uuid)
        Task { @MainActor in
            guard hasEnded else { return }
            if ownCallIDs.remove(changedID) == nil, ownCallIDs.isSuperset(of: activeIDs) {
                delegate?.systemCallOtherCallsDidEnd()
            }
        }
    }
}

/// Connects the call coordinator to the session store and to system audio notifications.
@MainActor
public final class MumboVoiceCallController {
    /// Set by the `MUMBO_CALLKIT_ENABLED` build setting. China mainland App Store builds must turn it off.
    nonisolated public static var isCallKitEnabledInBundle: Bool {
        MumboCallKitFlagParser.isEnabled(Bundle.main.object(forInfoDictionaryKey: "MumboCallKitEnabled"))
    }

    private let coordinator: MumboVoiceCallCoordinator
    private var cancellables: Set<AnyCancellable> = []

    public init(
        store: MumboSessionStore,
        transport: LiveKitVoiceTransport,
        isCallKitEnabled: Bool = MumboVoiceCallController.isCallKitEnabledInBundle
    ) {
        let coordinator = MumboVoiceCallCoordinator(
            audioSession: transport.callAudioSession,
            service: isCallKitEnabled ? MumboCallKitService() : nil,
            actions: .init(
                endCall: { [weak store] in
                    await store?.leaveChannel()
                },
                setMuted: { [weak store] isMuted in
                    guard let store else { return false }
                    // Push-to-talk owns the microphone, so the system button cannot open it.
                    guard store.transmitMode != .ptt else { return !isMuted }
                    if store.isMuted != isMuted {
                        await store.toggleMute()
                    }
                    return store.isMuted == isMuted
                },
                showStatus: { [weak store] message in
                    store?.showToast(message, type: .info)
                }
            )
        )
        self.coordinator = coordinator

        // `objectWillChange` fires before the change, so read the new state on the next main-queue turn.
        store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak store] _ in
                guard let store else { return }
                coordinator.update(Self.snapshot(of: store))
            }
            .store(in: &cancellables)
        store.channelSwitchStore.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak store] _ in
                guard let store else { return }
                coordinator.update(Self.snapshot(of: store))
            }
            .store(in: &cancellables)

        let center = NotificationCenter.default
        center.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { notification in
                guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                    return
                }
                switch type {
                case .began:
                    coordinator.audioInterruptionDidBegin()
                case .ended:
                    let rawOptions = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                    coordinator.audioInterruptionDidEnd(shouldResume: options.contains(.shouldResume))
                @unknown default:
                    break
                }
            }
            .store(in: &cancellables)
        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                coordinator.appDidBecomeActive()
            }
            .store(in: &cancellables)
    }

    private static func snapshot(of store: MumboSessionStore) -> MumboVoiceCallSnapshot {
        let channelName = store.channels.first(where: { $0.id == store.activeChannelID })?.name
            ?? store.channelSwitchTransition.targetChannelName
            ?? ""
        return MumboVoiceCallSnapshot(
            isInCall: store.mediaPlaneState != .disconnected || store.channelSwitchTransition.isSwitching,
            isConnected: store.isVoiceActive,
            channelName: channelName,
            // Push-to-talk mutes between presses. Showing that would flicker on the call screen.
            isMuted: store.transmitMode == .ptt ? false : store.isMuted
        )
    }
}
#endif
