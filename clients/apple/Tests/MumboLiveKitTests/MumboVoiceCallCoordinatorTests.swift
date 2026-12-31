import XCTest
@testable import MumboLiveKit

@MainActor
final class MumboVoiceCallCoordinatorTests: XCTestCase {
    private final class FakeBackend: MumboCallAudioBackend, @unchecked Sendable {
        var isAutomatic = true
        var isEngineAllowed = true
        var configureCalls: [(speakerPreferred: Bool, isSessionActive: Bool)] = []
        var configureCount: Int { configureCalls.count }
        var failsConfiguration = false

        func setAutomaticSessionConfiguration(_ isEnabled: Bool) { isAutomatic = isEnabled }

        func configureCallSession(speakerPreferred: Bool, isSessionActive: Bool) throws {
            if failsConfiguration { throw CocoaError(.featureUnsupported) }
            configureCalls.append((speakerPreferred: speakerPreferred, isSessionActive: isSessionActive))
        }

        func setEngineAllowed(_ isAllowed: Bool) throws { isEngineAllowed = isAllowed }
    }

    private final class FakeService: MumboSystemCallService {
        enum Event: Equatable {
            case start(String)
            case connected
            case name(String)
            case muted(Bool)
            case hold(Bool)
            case end
            case failed
        }

        weak var delegate: (any MumboSystemCallServiceDelegate)?
        var events: [Event] = []
        var lastID: UUID?
        var rejectsStart = false

        func startCall(id: UUID, name: String) async throws {
            lastID = id
            events.append(.start(name))
            if rejectsStart { throw CocoaError(.featureUnsupported) }
        }

        func reportConnected(id: UUID) { events.append(.connected) }
        func updateName(id: UUID, name: String) { events.append(.name(name)) }
        func setMuted(id: UUID, isMuted: Bool) { events.append(.muted(isMuted)) }
        func setOnHold(id: UUID, isOnHold: Bool) { events.append(.hold(isOnHold)) }
        func endCall(id: UUID) { events.append(.end) }
        func reportFailed(id: UUID) { events.append(.failed) }
    }

    private final class App {
        var endCount = 0
        var muteRequests: [Bool] = []
        var acceptsMute = true
        var statuses: [String] = []
    }

    private let backend = FakeBackend()
    private let service = FakeService()
    private let app = App()

    private func makeCoordinator(
        usesSystemCalls: Bool = true,
        activationTimeout: Duration = .seconds(60)
    ) -> (coordinator: MumboVoiceCallCoordinator, audio: MumboCallAudioSession) {
        let audio = MumboCallAudioSession(backend: backend)
        let app = app
        let coordinator = MumboVoiceCallCoordinator(
            audioSession: audio,
            service: usesSystemCalls ? service : nil,
            actions: .init(
                endCall: { app.endCount += 1 },
                setMuted: { isMuted in
                    app.muteRequests.append(isMuted)
                    return app.acceptsMute
                },
                showStatus: { app.statuses.append($0) }
            ),
            activationTimeout: activationTimeout
        )
        return (coordinator, audio)
    }

    private func snapshot(
        connected: Bool = true,
        name: String = "Lobby",
        muted: Bool = false
    ) -> MumboVoiceCallSnapshot {
        MumboVoiceCallSnapshot(isInCall: true, isConnected: connected, channelName: name, isMuted: muted)
    }

    private func waitUntil(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for \(description)", file: file, line: line)
    }

    /// Joins and lets the system activate audio, as CallKit does.
    private func join(_ coordinator: MumboVoiceCallCoordinator, _ audio: MumboCallAudioSession) async {
        audio.callWillStart()
        coordinator.update(snapshot(connected: false))
        coordinator.update(snapshot())
        await waitUntil("connected call") { service.events.contains(.connected) }
        coordinator.systemCallAudioDidActivate()
    }

    func testJoinAndLeaveMapToOneSystemCall() async {
        let (coordinator, audio) = makeCoordinator()
        audio.callWillStart()
        XCTAssertFalse(backend.isAutomatic)
        XCTAssertFalse(backend.isEngineAllowed, "The engine must wait for the system to activate audio")

        coordinator.update(snapshot(connected: false))
        coordinator.update(snapshot())
        await waitUntil("connected call") { service.events.contains(.connected) }
        coordinator.systemCallAudioDidActivate()
        XCTAssertTrue(backend.isEngineAllowed)

        audio.callDidEnd()
        coordinator.update(.idle)
        XCTAssertEqual(service.events, [.start("Lobby"), .connected, .end])
        XCTAssertTrue(audio.isSystemOwned, "The system still has to deactivate the session")

        coordinator.systemCallAudioDidDeactivate()
        XCTAssertFalse(audio.isSystemOwned)
        XCTAssertTrue(backend.isAutomatic)
        XCTAssertEqual(app.endCount, 0)
    }

    func testFailedJoinReportsFailure() async {
        let (coordinator, _) = makeCoordinator()
        coordinator.update(snapshot(connected: false, muted: true))
        await waitUntil("started call") { service.events.contains(.muted(true)) }
        coordinator.update(.idle)
        XCTAssertEqual(service.events, [.start("Lobby"), .muted(true), .failed])
    }

    func testLeavingBeforeTheSystemAcceptsTheCallEndsIt() async {
        let (coordinator, _) = makeCoordinator()
        coordinator.update(snapshot(connected: false))
        coordinator.update(.idle)
        await waitUntil("ended call") { service.events.contains(.end) }
        XCTAssertEqual(service.events, [.start("Lobby"), .end])
    }

    func testChannelSwitchKeepsTheCallAndItsActiveAudio() async {
        let (coordinator, audio) = makeCoordinator()
        await join(coordinator, audio)

        audio.callDidEnd()
        audio.callWillStart()
        XCTAssertTrue(backend.isEngineAllowed, "The system does not activate audio twice for one call")
        coordinator.update(snapshot(connected: false, name: ""))
        coordinator.update(snapshot(name: "Design"))
        XCTAssertEqual(service.events, [.start("Lobby"), .connected, .name("Design")])
    }

    func testEndFromSystemScreenLeavesChannelOnce() async throws {
        let (coordinator, audio) = makeCoordinator()
        await join(coordinator, audio)

        let id = try XCTUnwrap(service.lastID)
        await coordinator.systemCallDidRequestEnd(id: id)
        await coordinator.systemCallDidRequestEnd(id: id)
        await coordinator.systemCallDidRequestEnd(id: UUID())
        coordinator.update(.idle)
        XCTAssertEqual(app.endCount, 1)
        XCTAssertFalse(service.events.contains(.end))
    }

    func testMuteSyncsBothWaysWithoutEcho() async throws {
        let (coordinator, audio) = makeCoordinator()
        await join(coordinator, audio)
        let id = try XCTUnwrap(service.lastID)

        // App to system. CallKit performs the request, which must not toggle the app again.
        coordinator.update(snapshot(muted: true))
        XCTAssertEqual(service.events.last, .muted(true))
        let echoed = await coordinator.systemCallDidRequestMute(id: id, isMuted: true)
        XCTAssertTrue(echoed)
        XCTAssertEqual(app.muteRequests, [])

        // System to app. The app's change must not be sent back.
        let eventCount = service.events.count
        let applied = await coordinator.systemCallDidRequestMute(id: id, isMuted: false)
        XCTAssertTrue(applied)
        coordinator.update(snapshot(muted: false))
        XCTAssertEqual(app.muteRequests, [false])
        XCTAssertEqual(service.events.count, eventCount)
    }

    func testRejectedUnmuteIsReportedToTheSystem() async throws {
        let (coordinator, audio) = makeCoordinator()
        await join(coordinator, audio)
        coordinator.update(snapshot(muted: true))
        app.acceptsMute = false
        let id = try XCTUnwrap(service.lastID)
        let applied = await coordinator.systemCallDidRequestMute(id: id, isMuted: false)
        XCTAssertFalse(applied)
    }

    func testPhoneCallHoldsAndResumesVoice() async throws {
        let (coordinator, audio) = makeCoordinator()
        await join(coordinator, audio)
        let id = try XCTUnwrap(service.lastID)

        coordinator.systemCallDidChangeHold(id: id, isOnHold: true)
        coordinator.systemCallAudioDidDeactivate()
        XCTAssertFalse(backend.isEngineAllowed)
        XCTAssertFalse(audio.isAudioRunning)
        XCTAssertEqual(app.statuses.count, 1)

        coordinator.systemCallOtherCallsDidEnd()
        XCTAssertEqual(service.events.last, .hold(false))
        coordinator.systemCallDidChangeHold(id: id, isOnHold: false)
        coordinator.systemCallAudioDidActivate()
        XCTAssertTrue(backend.isEngineAllowed)
        XCTAssertEqual(app.statuses.count, 2)
    }

    func testRejectedSystemCallFallsBackToAppAudio() async {
        service.rejectsStart = true
        let (coordinator, audio) = makeCoordinator()
        audio.callWillStart()
        coordinator.update(snapshot())
        await waitUntil("fallback") { backend.isEngineAllowed }
        XCTAssertTrue(backend.isAutomatic)

        // A channel switch in the same session must not wait for the system again.
        audio.callWillStart()
        coordinator.update(snapshot(name: "Design"))
        XCTAssertTrue(backend.isEngineAllowed)
        XCTAssertEqual(service.events, [.start("Lobby")])

        // The next session tries the system again.
        audio.callDidEnd()
        coordinator.update(.idle)
        audio.callWillStart()
        XCTAssertFalse(backend.isEngineAllowed)
    }

    func testMissingActivationFallsBackToAppAudio() async {
        let (coordinator, audio) = makeCoordinator(activationTimeout: .milliseconds(20))
        audio.callWillStart()
        coordinator.update(snapshot())
        await waitUntil("fallback") { backend.isEngineAllowed }
        XCTAssertTrue(backend.isAutomatic)
        XCTAssertFalse(audio.isSystemOwned)
    }

    func testSessionConfigurationFailureUsesAppAudio() {
        backend.failsConfiguration = true
        let (_, audio) = makeCoordinator()
        audio.callWillStart()
        XCTAssertFalse(audio.isSystemOwned)
        XCTAssertTrue(backend.isAutomatic)
        XCTAssertTrue(backend.isEngineAllowed)
    }

    func testConfigurationFailureDuringActivationClearsActivatedFlagForNextCall() {
        let (coordinator, audio) = makeCoordinator()
        audio.callWillStart()
        XCTAssertTrue(audio.isSystemOwned)
        XCTAssertFalse(audio.isAudioRunning)

        backend.failsConfiguration = true
        coordinator.systemCallAudioDidActivate()
        XCTAssertFalse(audio.isSystemOwned)
        XCTAssertTrue(backend.isAutomatic)
        XCTAssertTrue(backend.isEngineAllowed)

        audio.callDidEnd()
        coordinator.update(.idle)
        backend.failsConfiguration = false

        audio.callWillStart()
        XCTAssertTrue(audio.isSystemOwned)
        XCTAssertFalse(audio.isAudioRunning)
        XCTAssertFalse(backend.isEngineAllowed)
    }

    func testWithoutCallKitInterruptionPausesAndResumes() {
        let (coordinator, audio) = makeCoordinator(usesSystemCalls: false)
        audio.callWillStart()
        coordinator.update(snapshot())
        XCTAssertTrue(backend.isAutomatic)
        XCTAssertTrue(backend.isEngineAllowed)
        XCTAssertEqual(service.events, [])

        coordinator.audioInterruptionDidBegin()
        XCTAssertFalse(backend.isEngineAllowed)
        coordinator.audioInterruptionDidEnd(shouldResume: true)
        XCTAssertTrue(backend.isEngineAllowed)

        // Without a resume hint, voice waits until the user returns to the app.
        coordinator.audioInterruptionDidBegin()
        coordinator.audioInterruptionDidEnd(shouldResume: false)
        XCTAssertFalse(backend.isEngineAllowed)
        coordinator.appDidBecomeActive()
        XCTAssertTrue(backend.isEngineAllowed)
        XCTAssertEqual(app.statuses.count, 4)
    }

    func testSpeakerPreferenceReconfiguresOnlySystemCalls() async {
        let (coordinator, audio) = makeCoordinator()
        audio.setSpeakerPreferred(false)
        XCTAssertEqual(backend.configureCount, 0)
        await join(coordinator, audio)
        XCTAssertEqual(backend.configureCount, 2)
        XCTAssertEqual(backend.configureCalls[0].speakerPreferred, false)
        XCTAssertEqual(backend.configureCalls[0].isSessionActive, false)
        XCTAssertEqual(backend.configureCalls[1].speakerPreferred, false)
        XCTAssertEqual(backend.configureCalls[1].isSessionActive, true)
        audio.setSpeakerPreferred(true)
        XCTAssertEqual(backend.configureCount, 3)
        XCTAssertEqual(backend.configureCalls[2].speakerPreferred, true)
        XCTAssertEqual(backend.configureCalls[2].isSessionActive, true)
    }

    func testProviderDidResetWithoutDeactivateClearsOwnershipAndResetsNextCall() async {
        let (coordinator, audio) = makeCoordinator()
        await join(coordinator, audio)
        XCTAssertTrue(audio.isSystemOwned)
        XCTAssertTrue(audio.isAudioRunning)
        XCTAssertFalse(backend.isAutomatic)

        // CallKit resets the provider without guaranteeing provider(_:didDeactivate:).
        await coordinator.systemCallServiceDidReset()
        XCTAssertEqual(app.endCount, 1)
        XCTAssertFalse(audio.isSystemOwned)
        XCTAssertTrue(backend.isAutomatic)
        XCTAssertTrue(backend.isEngineAllowed)

        audio.callDidEnd()
        coordinator.update(.idle)
        XCTAssertFalse(audio.isSystemOwned)

        // Next call must wait for CallKit activation instead of reusing a stale flag.
        audio.callWillStart()
        XCTAssertTrue(audio.isSystemOwned)
        XCTAssertFalse(audio.isAudioRunning)
        XCTAssertFalse(backend.isEngineAllowed)

        coordinator.update(snapshot(name: "Design"))
        await waitUntil("second connected call") { service.events.filter { $0 == .connected }.count == 2 }
        coordinator.systemCallAudioDidActivate()
        XCTAssertTrue(audio.isAudioRunning)
        XCTAssertTrue(backend.isEngineAllowed)
    }

    func testProviderDidResetWhileIdleAfterCallEndReleasesDanglingOwnership() async {
        let (coordinator, audio) = makeCoordinator()
        await join(coordinator, audio)
        audio.callDidEnd()
        coordinator.update(.idle)
        XCTAssertTrue(audio.isSystemOwned)

        // `didDeactivate` never arrives; reset fires with `call == nil`.
        await coordinator.systemCallServiceDidReset()
        XCTAssertEqual(app.endCount, 0)
        XCTAssertFalse(audio.isSystemOwned)
        XCTAssertTrue(backend.isAutomatic)
        XCTAssertTrue(backend.isEngineAllowed)

        audio.callWillStart()
        XCTAssertFalse(audio.isAudioRunning)
        XCTAssertFalse(backend.isEngineAllowed)
    }

    func testLateSystemDidActivateIsIgnoredWhenIdleOrNonSystemOwned() async {
        let (coordinator, audio) = makeCoordinator()
        await join(coordinator, audio)
        audio.callDidEnd()
        coordinator.update(.idle)
        coordinator.systemCallAudioDidDeactivate()
        XCTAssertFalse(audio.isSystemOwned)

        // Late activation while completely idle must be ignored.
        coordinator.systemCallAudioDidActivate()
        audio.callWillStart()
        XCTAssertFalse(audio.isAudioRunning)
        XCTAssertFalse(backend.isEngineAllowed)

        // Late activation after fallback to app-managed audio must also be ignored.
        audio.takeOverFromSystem()
        XCTAssertFalse(audio.isSystemOwned)
        coordinator.systemCallAudioDidActivate()
        audio.callDidEnd()
        coordinator.update(.idle)

        audio.callWillStart()
        XCTAssertTrue(audio.isSystemOwned)
        XCTAssertFalse(audio.isAudioRunning)
        XCTAssertFalse(backend.isEngineAllowed)
    }

    func testTakeOverFromSystemClearsActivatedFlagForNextCall() async {
        let (coordinator, audio) = makeCoordinator()
        await join(coordinator, audio)
        XCTAssertTrue(audio.isSystemOwned)
        XCTAssertTrue(audio.isAudioRunning)

        audio.takeOverFromSystem()
        XCTAssertFalse(audio.isSystemOwned)
        XCTAssertTrue(backend.isAutomatic)
        XCTAssertTrue(backend.isEngineAllowed)

        audio.callDidEnd()
        coordinator.update(.idle)
        audio.callWillStart()
        XCTAssertTrue(audio.isSystemOwned)
        XCTAssertFalse(audio.isAudioRunning)
        XCTAssertFalse(backend.isEngineAllowed)
    }

    func testOutputPortOverridePolicy() {
        for ports: [MumboCallAudioRoutePort] in [[.builtInReceiver], [.builtInSpeaker], [], [.external]] {
            XCTAssertEqual(
                MumboCallAudioRoutePolicy.outputPortOverride(
                    speakerPreferred: true,
                    currentOutputs: ports,
                    isSessionActive: false
                ),
                .none
            )
            XCTAssertEqual(
                MumboCallAudioRoutePolicy.outputPortOverride(
                    speakerPreferred: false,
                    currentOutputs: ports,
                    isSessionActive: false
                ),
                .none
            )
        }
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(speakerPreferred: true, currentOutputs: [.builtInReceiver]),
            .speaker
        )
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(speakerPreferred: false, currentOutputs: [.builtInSpeaker]),
            .none
        )
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(speakerPreferred: true, currentOutputs: [.builtInSpeaker]),
            .speaker
        )
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(speakerPreferred: false, currentOutputs: [.builtInReceiver]),
            .none
        )
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(
                speakerPreferred: true,
                currentOutputs: [],
                isSessionActive: true
            ),
            .none
        )
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(
                speakerPreferred: false,
                currentOutputs: [],
                isSessionActive: true
            ),
            .none
        )
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(speakerPreferred: true, currentOutputs: [.external]),
            .none
        )
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(speakerPreferred: false, currentOutputs: [.external]),
            .none
        )
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(
                speakerPreferred: true,
                currentOutputs: [.builtInSpeaker, .external]
            ),
            .none
        )
        XCTAssertEqual(
            MumboCallAudioRoutePolicy.outputPortOverride(
                speakerPreferred: true,
                currentOutputs: [.external, .builtInReceiver]
            ),
            .none
        )
    }

    func testCallKitFlagParser() {
        XCTAssertTrue(MumboCallKitFlagParser.isEnabled(true))
        XCTAssertFalse(MumboCallKitFlagParser.isEnabled(false))
        XCTAssertTrue(MumboCallKitFlagParser.isEnabled("YES"))
        XCTAssertTrue(MumboCallKitFlagParser.isEnabled("yes"))
        XCTAssertTrue(MumboCallKitFlagParser.isEnabled(" YES "))
        XCTAssertFalse(MumboCallKitFlagParser.isEnabled("NO"))
        XCTAssertFalse(MumboCallKitFlagParser.isEnabled("true"))
        XCTAssertFalse(MumboCallKitFlagParser.isEnabled("TRUE"))
        XCTAssertFalse(MumboCallKitFlagParser.isEnabled("1"))
        XCTAssertFalse(MumboCallKitFlagParser.isEnabled(1))
        XCTAssertFalse(MumboCallKitFlagParser.isEnabled(0))
        XCTAssertFalse(MumboCallKitFlagParser.isEnabled(""))
        XCTAssertFalse(MumboCallKitFlagParser.isEnabled(nil))
    }
}
