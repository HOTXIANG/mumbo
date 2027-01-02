import Foundation
import XCTest
@testable import MumboCore

// MARK: - Deterministic Offline Test Doubles

private final class FakeAudioMixClock: MumboAudioMixClock, @unchecked Sendable {
    var now: TimeInterval = 0.0
}

@MainActor
private final class FakeTimerToken: MumboAudioMixTimerToken {
    var isCancelled = false
    func cancel() { isCancelled = true }
}

@MainActor
private final class FakeAudioMixScheduler: MumboAudioMixScheduler {
    struct Entry {
        let id: Int
        let fireAt: TimeInterval
        let token: FakeTimerToken
        let action: @MainActor () -> Void
    }

    private let clock: FakeAudioMixClock
    private var nextID = 0
    private var entries: [Entry] = []

    init(clock: FakeAudioMixClock) {
        self.clock = clock
    }

    @discardableResult
    func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> any MumboAudioMixTimerToken {
        nextID += 1
        let token = FakeTimerToken()
        entries.append(Entry(id: nextID, fireAt: clock.now + delay, token: token, action: action))
        return token
    }

    func advance(by seconds: TimeInterval) async {
        let target = clock.now + seconds
        while true {
            entries.removeAll { $0.token.isCancelled }
            guard let nextIdx = entries.indices.min(by: {
                if entries[$0].fireAt != entries[$1].fireAt {
                    return entries[$0].fireAt < entries[$1].fireAt
                }
                return entries[$0].id < entries[$1].id
            }) else {
                break
            }
            let next = entries[nextIdx]
            guard next.fireAt <= target + 1e-9 else { break }
            entries.remove(at: nextIdx)
            clock.now = next.fireAt
            if !next.token.isCancelled {
                next.action()
                await drainMainActorTasks()
            }
        }
        clock.now = target
        await drainMainActorTasks()
    }

    func drainMainActorTasks() async {
        for _ in 0..<8 {
            await Task.yield()
        }
    }
}

@MainActor
private final class RecordingAudioMixDriver: MumboAudioMixTransportDriver {
    var events: [String] = []
    var routings: [MumboDownlinkAudioRouting] = []
    var deferFoldUnsubscribe = false
    private var pendingFoldCompletions: [String: [@MainActor () -> Void]] = [:]

    func applyDownlinkAudioRouting(_ routing: MumboDownlinkAudioRouting) {
        routings.append(routing)
        let subRaw = routing.subscribedRawIdentities.sorted().joined(separator: ",")
        let foldMuted = routing.locallyMutedForFoldIdentities.sorted().joined(separator: ",")
        events.append("route(mode=\(routing.mode.rawValue),subMix=\(routing.subscribeMixTrack),muteMix=\(routing.muteMixTrackPlayout),raw=[\(subRaw)],foldMute=[\(foldMuted)])")
    }

    func prepareLocalFoldUnsubscribe(identity: String, completion: @escaping @MainActor () -> Void) {
        events.append("foldUnsubscribe(\(identity))")
        if deferFoldUnsubscribe {
            pendingFoldCompletions[identity, default: []].append(completion)
        } else {
            completion()
        }
    }

    func finishFoldUnsubscribe(for identity: String) {
        let callbacks = pendingFoldCompletions.removeValue(forKey: identity) ?? []
        for cb in callbacks {
            cb()
        }
    }
}

@MainActor
private final class RecordingAudioMixServerSync: MumboAudioMixServerSync {
    struct PutRecord {
        let channelID: String
        let update: MumboAudioMixPreferencesUpdate
    }

    var putRecords: [PutRecord] = []
    var fetchCount: Int = 0
    var deleteCount: Int = 0
    var events: [String] = []

    var autoAck = true
    var currentRevision: Int64 = 0
    var currentAppliedRevision: Int64 = 0
    /// Optional monotonic revision jump to verify ADR-0009 §5 non-contiguous revision handling.
    var revisionIncrement: Int64 = 7
    var nextPutError: Error?
    var returnNilEndpointUnavailable = false
    var forcedReason: MumboAudioMixReason?
    var lastMode: MumboDownlinkAudioMode = .mixed
    var lastSpeakers: [String: MumboAudioMixSpeakerPreference] = [:]

    private func makeResponse(channelID: String) -> MumboAudioMixPreferences {
        let reason = forcedReason ?? (lastMode == .mixed ? .default : .clientOverride)
        let mode: MumboDownlinkAudioMode = (reason == .e2ee || reason == .mixerUnavailable) ? .direct : lastMode
        let syncState: MumboAudioMixSyncState = {
            if reason == .e2ee || reason == .mixerUnavailable { return .unavailable }
            if reason == .clientOverride { return .applied }
            return currentAppliedRevision >= currentRevision ? .applied : .pending
        }()
        return MumboAudioMixPreferences(
            channelID: channelID,
            roomName: "mumbo-\(channelID)",
            listenerIdentity: "alice",
            mode: mode,
            reason: reason,
            preferredMode: lastMode,
            mixerIdentity: MumboAudioMixInfo.defaultMixerIdentity,
            mixTrackName: "mumbo-mix:alice",
            speakers: lastSpeakers,
            revision: currentRevision,
            appliedRevision: currentAppliedRevision,
            syncState: syncState
        )
    }

    func fetchPreferences(channelID: String) async throws -> MumboAudioMixPreferences? {
        fetchCount += 1
        events.append("GET(\(channelID))")
        if returnNilEndpointUnavailable { return nil }
        return makeResponse(channelID: channelID)
    }

    func putPreferences(channelID: String, update: MumboAudioMixPreferencesUpdate) async throws -> MumboAudioMixPreferences? {
        putRecords.append(PutRecord(channelID: channelID, update: update))
        let splitList = (update.speakers ?? [:]).filter(\.value.split).keys.sorted().joined(separator: ",")
        events.append("PUT(mode=\(update.mode?.rawValue ?? "nil"),splits=[\(splitList)])")
        if let err = nextPutError {
            nextPutError = nil
            throw err
        }
        if returnNilEndpointUnavailable { return nil }
        if let mode = update.mode {
            lastMode = mode
        }
        if let speakers = update.speakers {
            lastSpeakers = speakers
        }
        currentRevision += revisionIncrement
        if autoAck {
            currentAppliedRevision = currentRevision
        }
        return makeResponse(channelID: channelID)
    }

    func deletePreferences(channelID: String) async throws -> MumboAudioMixPreferences? {
        deleteCount += 1
        events.append("DELETE(\(channelID))")
        if returnNilEndpointUnavailable { return nil }
        lastMode = .mixed
        lastSpeakers = [:]
        currentRevision += revisionIncrement
        if autoAck {
            currentAppliedRevision = currentRevision
        }
        return makeResponse(channelID: channelID)
    }
}

// MARK: - AudioMixCoordinatorTests

@MainActor
final class AudioMixCoordinatorTests: XCTestCase {
    private func makeHarness(
        autoAck: Bool = true
    ) -> (MumboAudioMixCoordinator, FakeAudioMixClock, FakeAudioMixScheduler, RecordingAudioMixServerSync, RecordingAudioMixDriver) {
        let clock = FakeAudioMixClock()
        let scheduler = FakeAudioMixScheduler(clock: clock)
        let sync = RecordingAudioMixServerSync()
        sync.autoAck = autoAck
        let driver = RecordingAudioMixDriver()
        let coordinator = MumboAudioMixCoordinator(
            clock: clock,
            scheduler: scheduler,
            serverSync: sync,
            transportDriver: driver
        )
        return (coordinator, clock, scheduler, sync, driver)
    }

    private func mixedTokenInfo(identity: String = "alice") -> MumboAudioMixInfo {
        MumboAudioMixInfo(
            mode: .mixed,
            reason: .default,
            mixerIdentity: "mumbo-mixer",
            mixTrackName: "mumbo-mix:\(identity)",
            sampleRateHz: 48_000,
            channels: 2
        )
    }

    // MARK: - 1. Auto-Split on Enabled Plugin & Auto Re-Fold

    func testAutoSplitOnFirstEnabledPluginAndAutoRefoldUnlessManualSplit() async {
        let (coord, _, scheduler, sync, driver) = makeHarness(autoAck: true)
        var autoSplitNotified: [String] = []
        coord.onAutoSplitForPlugins = { autoSplitNotified.append($0) }

        _ = coord.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: mixedTokenInfo(),
            isE2EE: false,
            serverSupportsAudioMix: true,
            userPreferredMode: .mixed,
            persistedManualSplits: [],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob", "carol"]
        )
        coord.hydrateAfterChannelJoin(remoteIdentities: ["bob", "carol"])
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coord.currentStatus.mode, .mixed)
        XCTAssertEqual(coord.routing(for: "bob"), .server)
        XCTAssertEqual(coord.splitIdentities, [])

        // Enable a plugin on bob -> auto-splits bob!
        coord.setEnabledPluginIdentities(["bob"])
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(autoSplitNotified, ["bob"])
        XCTAssertEqual(coord.splitIdentities, ["bob"])
        XCTAssertEqual(coord.routing(for: "bob"), .localTrack)
        XCTAssertEqual(coord.routing(for: "carol"), .server)
        XCTAssertEqual(coord.currentStatus.splitCount, 1)
        XCTAssertEqual(sync.lastSpeakers["bob"]?.split, true)

        // Removing/bypassing the last plugin auto-folds bob back into Server Mix.
        coord.setEnabledPluginIdentities([])
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coord.splitIdentities, [])
        XCTAssertEqual(coord.routing(for: "bob"), .server)
        XCTAssertEqual(coord.speakerPhase(for: "bob"), .mixed)
        XCTAssertNil(sync.lastSpeakers["bob"])

        // When manual split IS on, removing all plugins MUST NOT auto-fold bob!
        coord.setManualSplit(identity: "bob", split: true)
        await scheduler.drainMainActorTasks()
        coord.setEnabledPluginIdentities(["bob"])
        await scheduler.drainMainActorTasks()
        coord.setEnabledPluginIdentities([])
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coord.splitIdentities, ["bob"])
        XCTAssertEqual(coord.routing(for: "bob"), .localTrack)
        XCTAssertFalse(driver.events.isEmpty)
    }

    // MARK: - 2. Anti-Double-Audio Ordering Invariants (Split & Fold + Non-Contiguous Revisions)

    func testAntiDoubleAudioOrderingForSplitAndFold() async {
        let (coord, _, scheduler, sync, driver) = makeHarness(autoAck: false)
        driver.deferFoldUnsubscribe = true

        _ = coord.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: mixedTokenInfo(),
            isE2EE: false,
            serverSupportsAudioMix: true,
            userPreferredMode: .mixed,
            persistedManualSplits: [],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob"]
        )
        coord.hydrateAfterChannelJoin(remoteIdentities: ["bob"])
        await scheduler.drainMainActorTasks()
        driver.events.removeAll()
        sync.events.removeAll()

        // SPLIT: PUT { split: true } sent; server has NOT acked yet (revision=7, applied=0).
        coord.setManualSplit(identity: "bob", split: true)
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coord.speakerPhase(for: "bob"), .splitRequested)
        // INVARIANT: Raw track MUST NOT be subscribed before server ACK!
        XCTAssertFalse(coord.currentRouting.subscribedRawIdentities.contains("bob"))
        XCTAssertEqual(coord.routing(for: "bob"), .server)
        XCTAssertEqual(sync.putRecords.count, 1)
        XCTAssertEqual(sync.putRecords[0].update.speakers?["bob"]?.split, true)

        // Advance one ack poll while applied_revision is still lagging (5 < 7) -> STILL unsubscribed!
        sync.currentAppliedRevision = 5
        await scheduler.advance(by: 0.050)
        XCTAssertEqual(coord.speakerPhase(for: "bob"), .splitRequested)
        XCTAssertFalse(coord.currentRouting.subscribedRawIdentities.contains("bob"))

        // Server acknowledges with a monotonic non-contiguous revision (revision=14, applied=14 >= 7) -> NOW subscribe raw track!
        sync.currentRevision = 14
        sync.currentAppliedRevision = 14
        await scheduler.advance(by: 0.050)
        XCTAssertEqual(coord.speakerPhase(for: "bob"), .rawSubscribing)
        XCTAssertTrue(coord.currentRouting.subscribedRawIdentities.contains("bob"))
        XCTAssertEqual(coord.routing(for: "bob"), .localTrack)

        coord.handleTransportEvent(.rawTrackSubscribed(identity: "bob"))
        XCTAssertEqual(coord.speakerPhase(for: "bob"), .split)

        // FOLD: MUST mute local playout & unsubscribe raw track BEFORE sending PUT { split: false }!
        let putCountBeforeFold = sync.putRecords.count
        coord.setManualSplit(identity: "bob", split: false)
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coord.speakerPhase(for: "bob"), .foldRequested)
        XCTAssertTrue(coord.currentRouting.locallyMutedForFoldIdentities.contains("bob"))
        XCTAssertFalse(coord.currentRouting.subscribedRawIdentities.contains("bob"))
        // INVARIANT: PUT { split: false } MUST NOT be sent while raw track unsubscribe is still pending!
        XCTAssertEqual(sync.putRecords.count, putCountBeforeFold)

        // Complete raw track unsubscribe -> NOW PUT { split: false } is sent!
        driver.finishFoldUnsubscribe(for: "bob")
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(sync.putRecords.count, putCountBeforeFold + 1)
        XCTAssertNil(sync.putRecords.last?.update.speakers?["bob"])
        XCTAssertEqual(coord.speakerPhase(for: "bob"), .foldSyncing)

        sync.currentAppliedRevision = sync.currentRevision
        await scheduler.advance(by: 0.050)
        XCTAssertEqual(coord.speakerPhase(for: "bob"), .mixed)
        XCTAssertFalse(coord.currentRouting.locallyMutedForFoldIdentities.contains("bob"))
    }

    // MARK: - 3. ~50 ms Trailing Debounce Coalescing for Server Volume/Mute Sync

    func testVolumeDebounceCoalescesRapidSliderDrags() async {
        let (coord, _, scheduler, sync, _) = makeHarness(autoAck: true)

        _ = coord.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: mixedTokenInfo(),
            isE2EE: false,
            serverSupportsAudioMix: true,
            userPreferredMode: .mixed,
            persistedManualSplits: [],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob"]
        )
        coord.hydrateAfterChannelJoin(remoteIdentities: ["bob"])
        await scheduler.drainMainActorTasks()
        XCTAssertEqual(sync.putRecords.count, 0)

        // Simulate 5 rapid slider drags spaced 10 ms apart (t = 0, 10, 20, 30, 40 ms).
        coord.setSpeakerVolume(identity: "bob", volume: 1.2)
        await scheduler.advance(by: 0.010)
        coord.setSpeakerVolume(identity: "bob", volume: 1.5)
        await scheduler.advance(by: 0.010)
        coord.setSpeakerVolume(identity: "bob", volume: 1.8)
        await scheduler.advance(by: 0.010)
        coord.setSpeakerVolume(identity: "bob", volume: 2.1)
        await scheduler.advance(by: 0.010)
        coord.setSpeakerVolume(identity: "bob", volume: 2.4)

        // 40 ms after last drag -> STILL zero PUTs!
        await scheduler.advance(by: 0.040)
        XCTAssertEqual(sync.putRecords.count, 0)

        // 10 ms later (50 ms trailing debounce reached) -> exactly 1 PUT with final value 2.4!
        await scheduler.advance(by: 0.010)
        XCTAssertEqual(sync.putRecords.count, 1)
        XCTAssertEqual(sync.putRecords[0].update.speakers?["bob"]?.volume ?? -1, 2.4, accuracy: 1e-6)
        XCTAssertEqual(sync.putRecords[0].update.speakers?["bob"]?.split, false)
    }

    // MARK: - 4. Live In-Room Hot-Switching (`mixed <-> direct`, Zero Reconnect, Amendment #2)

    func testLiveInRoomHotSwitchMixedToDirectAndBackPreservingSplits() async {
        let (coord, _, scheduler, sync, _) = makeHarness(autoAck: false)

        _ = coord.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: mixedTokenInfo(),
            isE2EE: false,
            serverSupportsAudioMix: true,
            userPreferredMode: .mixed,
            persistedManualSplits: ["bob"],
            persistedAudioPreferences: ["carol": ParticipantAudioPreference(volume: 1.6, isLocallyMuted: false)],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob", "carol"]
        )
        coord.hydrateAfterChannelJoin(remoteIdentities: ["bob", "carol"])
        await scheduler.drainMainActorTasks()
        sync.currentAppliedRevision = sync.currentRevision
        await scheduler.advance(by: 0.050)
        XCTAssertEqual(coord.splitIdentities, ["bob"])

        // 1) mixed -> direct: immediately unsubscribes mix track, routes all locally, pushes PUT { mode: "direct", speakers }.
        coord.requestModeSwitch(to: .direct)
        await scheduler.drainMainActorTasks()

        // Simulate LiveKit firing TrackUnsubscribed for the local unsubscribe of mumbo-mix:alice;
        // mixTrackName MUST remain intact so a rapid switch back to Mixed still requests subscribeMixTrack!
        coord.handleTransportEvent(.mixTrackUnsubscribed(trackName: "mumbo-mix:alice"))

        XCTAssertEqual(coord.currentStatus.mode, .direct)
        XCTAssertEqual(coord.currentStatus.reason, .clientOverride)
        XCTAssertEqual(coord.currentStatus.mixTrackName, "mumbo-mix:alice")
        XCTAssertFalse(coord.currentRouting.subscribeMixTrack)
        XCTAssertEqual(coord.routing(for: "bob"), .localTrack)
        XCTAssertEqual(coord.routing(for: "carol"), .localTrack)
        XCTAssertEqual(sync.putRecords.last?.update.mode, .direct)
        XCTAssertEqual(sync.putRecords.last?.update.speakers?["bob"]?.split, true)

        // 2) direct -> mixed: pushes PUT { mode: "mixed", speakers } preserving bob's split,
        //    keeps raw tracks subscribed & holds mix playout muted until BOTH applied_revision >= rev AND mixTrackSubscribed!
        coord.requestModeSwitch(to: .mixed)
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coord.currentRoomTransition, .switchingToMixed)
        XCTAssertEqual(coord.currentStatus.mode, .direct) // raw tracks remain active (zero dropped audio!)
        XCTAssertTrue(coord.currentRouting.subscribeMixTrack)
        XCTAssertEqual(coord.currentRouting.mixTrackName, "mumbo-mix:alice")
        XCTAssertTrue(coord.currentRouting.muteMixTrackPlayout) // prevents double audio while transitioning!
        XCTAssertEqual(sync.putRecords.last?.update.mode, .mixed)
        XCTAssertEqual(sync.putRecords.last?.update.speakers?["bob"]?.split, true)
        XCTAssertEqual(sync.putRecords.last?.update.speakers?["carol"]?.volume ?? -1, 1.6, accuracy: 1e-6)

        // Mix track subscribes BEFORE server ack -> STILL stays in direct with mix muted!
        coord.handleTransportEvent(.mixTrackSubscribed(trackName: "mumbo-mix:alice"))
        XCTAssertEqual(coord.currentRoomTransition, .switchingToMixed)
        XCTAssertEqual(coord.currentStatus.mode, .direct)
        XCTAssertTrue(coord.currentRouting.muteMixTrackPlayout)

        // Server acks -> atomic switch-over to mixed, mix unmuted, bob kept split, carol folded into mix!
        sync.currentAppliedRevision = sync.currentRevision
        await scheduler.advance(by: 0.050)

        XCTAssertEqual(coord.currentRoomTransition, .idle)
        XCTAssertEqual(coord.currentStatus.mode, .mixed)
        XCTAssertEqual(coord.currentStatus.reason, .default)
        XCTAssertTrue(coord.currentRouting.subscribeMixTrack)
        XCTAssertFalse(coord.currentRouting.muteMixTrackPlayout)
        XCTAssertEqual(coord.currentRouting.subscribedRawIdentities, ["bob"])
        XCTAssertEqual(coord.routing(for: "bob"), .localTrack)
        XCTAssertEqual(coord.routing(for: "carol"), .server)
    }

    func testLiveHotSwitchDirectToMixed3SecondGraceTimeoutStaysCleanlyInDirect() async {
        let (coord, _, scheduler, sync, _) = makeHarness(autoAck: false)

        let directOverrideToken = MumboAudioMixInfo(
            mode: .direct,
            reason: .clientOverride,
            mixerIdentity: "mumbo-mixer",
            mixTrackName: "mumbo-mix:alice"
        )
        _ = coord.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: directOverrideToken,
            isE2EE: false,
            serverSupportsAudioMix: true,
            userPreferredMode: .direct,
            persistedManualSplits: [],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob", "carol"]
        )
        XCTAssertEqual(coord.currentStatus.mode, .direct)
        XCTAssertTrue(coord.canHotSwitchToMixed)

        // Start direct -> mixed, ack arrives, but mix track NEVER subscribes within 3.0s grace timeout.
        coord.requestModeSwitch(to: .mixed)
        await scheduler.drainMainActorTasks()
        sync.currentAppliedRevision = sync.currentRevision
        await scheduler.advance(by: 0.050)
        XCTAssertEqual(coord.currentRoomTransition, .switchingToMixed)
        XCTAssertEqual(coord.currentStatus.mode, .direct)

        await scheduler.advance(by: 3.0)
        XCTAssertEqual(coord.currentRoomTransition, .idle)
        XCTAssertEqual(coord.currentStatus.mode, .direct)
        XCTAssertEqual(coord.currentStatus.reason, .clientOverride)
        XCTAssertFalse(coord.currentRouting.subscribeMixTrack)
        XCTAssertFalse(coord.currentRouting.muteMixTrackPlayout)
    }

    // MARK: - 5. Per-(Server, RemoteUser) Split Hydration on Join & Late Join (Amendment #3)

    func testPersistedManualSplitHydratesOnJoinAndOnLateRemoteParticipantJoin() async {
        let (coord, _, scheduler, sync, _) = makeHarness(autoAck: false)

        // Both "bob" (present at join) and "dave" (joins later) are persisted manual splits on this server.
        _ = coord.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: mixedTokenInfo(),
            isE2EE: false,
            serverSupportsAudioMix: true,
            userPreferredMode: .mixed,
            persistedManualSplits: ["bob", "dave"],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob"]
        )
        // Before ack, bob is NOT subscribed yet (anti-double-audio).
        XCTAssertEqual(coord.currentRouting.subscribedRawIdentities, [])

        coord.hydrateAfterChannelJoin(remoteIdentities: ["bob"])
        await scheduler.drainMainActorTasks()
        XCTAssertEqual(sync.putRecords.count, 1)
        XCTAssertEqual(sync.putRecords[0].update.speakers?["bob"]?.split, true)

        sync.currentAppliedRevision = sync.currentRevision
        await scheduler.advance(by: 0.050)
        XCTAssertEqual(coord.splitIdentities, ["bob"])

        // Later, "dave" joins the channel -> automatically executes anti-double-audio split handshake for dave!
        coord.handleRemoteParticipantJoined("dave")
        await scheduler.drainMainActorTasks()
        XCTAssertEqual(coord.speakerPhase(for: "dave"), .splitRequested)
        XCTAssertFalse(coord.currentRouting.subscribedRawIdentities.contains("dave"))
        XCTAssertEqual(sync.putRecords.last?.update.speakers?["dave"]?.split, true)

        sync.currentAppliedRevision = sync.currentRevision
        await scheduler.advance(by: 0.050)
        XCTAssertEqual(coord.splitIdentities, ["bob", "dave"])
        XCTAssertEqual(coord.routing(for: "dave"), .localTrack)
    }

    // MARK: - 6. Scoped Single-Speaker Failure Isolation (Amendment #5)

    func testSingleSpeakerAckTimeoutAndAPIFailureStayStrictlyIsolatedToThatSpeaker() async {
        let (coord, _, scheduler, sync, _) = makeHarness(autoAck: true)
        var scopedFailures: [(String, String)] = []
        coord.onScopedSpeakerFailure = { scopedFailures.append(($0, $1)) }

        _ = coord.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: mixedTokenInfo(),
            isE2EE: false,
            serverSupportsAudioMix: true,
            userPreferredMode: .mixed,
            persistedManualSplits: [],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob", "carol", "erin"]
        )
        coord.hydrateAfterChannelJoin(remoteIdentities: ["bob", "carol", "erin"])
        await scheduler.drainMainActorTasks()

        // Carol splits cleanly first.
        coord.setManualSplit(identity: "carol", split: true)
        await scheduler.drainMainActorTasks()
        XCTAssertEqual(coord.splitIdentities, ["carol"])

        // Now disable ack so ONLY Bob's split times out after 3.0s.
        sync.autoAck = false
        coord.setManualSplit(identity: "bob", split: true)
        await scheduler.drainMainActorTasks()
        XCTAssertEqual(coord.speakerPhase(for: "bob"), .splitRequested)

        await scheduler.advance(by: 3.1)

        // INVARIANT: Bob reverted to `.mixed` (raw NEVER subscribed -> zero double audio),
        // Carol STILL `.split`, Erin STILL `.mixed`, room STILL `.mixed` (NEVER dragged to `.direct`)!
        XCTAssertEqual(coord.currentStatus.mode, .mixed)
        XCTAssertEqual(coord.speakerPhase(for: "bob"), .mixed)
        XCTAssertFalse(coord.currentRouting.subscribedRawIdentities.contains("bob"))
        XCTAssertEqual(coord.splitIdentities, ["carol"])
        XCTAssertEqual(coord.routing(for: "carol"), .localTrack)
        XCTAssertEqual(coord.routing(for: "erin"), .server)
        XCTAssertNotNil(coord.currentStatus.failedSplitIdentities["bob"])
        XCTAssertEqual(scopedFailures.first?.0, "bob")

        // Also test single-speaker 429 rate_limited API failure -> strictly scoped to Erin!
        sync.autoAck = true
        sync.nextPutError = MumboAPIError.httpError(statusCode: 429, code: "rate_limited", message: "slow down")
        coord.setManualSplit(identity: "erin", split: true)
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coord.currentStatus.mode, .mixed)
        XCTAssertEqual(coord.speakerPhase(for: "erin"), .mixed)
        XCTAssertEqual(coord.splitIdentities, ["carol"])
        XCTAssertNotNil(coord.currentStatus.failedSplitIdentities["erin"])
    }

    // MARK: - 7. Room-Wide Fallbacks (E2EE, mixer_unavailable, mixer left, missing audio_mix)

    func testRoomWideFallbacksToDirect() async {
        // E2EE channel token
        let (coordE2EE, _, _, _, _) = makeHarness()
        _ = coordE2EE.configureForChannelJoin(
            channelID: "lobby-e2ee",
            listenerIdentity: "alice",
            audioMix: MumboAudioMixInfo(mode: .direct, reason: .e2ee, mixTrackName: "mumbo-mix:alice"),
            isE2EE: true,
            serverSupportsAudioMix: true,
            userPreferredMode: .mixed,
            persistedManualSplits: [],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob"]
        )
        XCTAssertEqual(coordE2EE.currentStatus.mode, .direct)
        XCTAssertEqual(coordE2EE.currentStatus.reason, .e2ee)
        XCTAssertFalse(coordE2EE.currentRouting.subscribeMixTrack)
        XCTAssertEqual(coordE2EE.currentStatus.directTrackCount, 1)

        // Missing audio_mix (legacy server)
        let (coordLegacy, _, _, _, _) = makeHarness()
        _ = coordLegacy.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: nil,
            isE2EE: false,
            serverSupportsAudioMix: false,
            userPreferredMode: .mixed,
            persistedManualSplits: [],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob", "carol"]
        )
        XCTAssertEqual(coordLegacy.currentStatus.mode, .direct)
        XCTAssertEqual(coordLegacy.currentStatus.reason, .mixerUnavailable)
        XCTAssertEqual(coordLegacy.currentStatus.directTrackCount, 2)

        // mumbo-mixer participant leaving live in Mixed mode -> falls back to direct
        let (coordMixerLeft, _, scheduler, _, _) = makeHarness()
        _ = coordMixerLeft.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: mixedTokenInfo(),
            isE2EE: false,
            serverSupportsAudioMix: true,
            userPreferredMode: .mixed,
            persistedManualSplits: [],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob", "carol"]
        )
        XCTAssertEqual(coordMixerLeft.currentStatus.mode, .mixed)
        coordMixerLeft.handleTransportEvent(.mixerParticipantLeft(identity: "mumbo-mixer"))
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coordMixerLeft.currentStatus.mode, .direct)
        XCTAssertEqual(coordMixerLeft.currentStatus.reason, .mixerUnavailable)
        XCTAssertFalse(coordMixerLeft.currentStatus.isMixerHealthy)
        XCTAssertFalse(coordMixerLeft.currentRouting.subscribeMixTrack)
        XCTAssertEqual(coordMixerLeft.routing(for: "bob"), .localTrack)
        XCTAssertEqual(coordMixerLeft.routing(for: "carol"), .localTrack)
    }

    // MARK: - 8. Multi-Speaker Independent Transitions

    func testMultipleSpeakersSplitAndFoldIndependently() async {
        let (coord, _, scheduler, _, _) = makeHarness(autoAck: true)

        _ = coord.configureForChannelJoin(
            channelID: "studio-a",
            listenerIdentity: "alice",
            audioMix: mixedTokenInfo(),
            isE2EE: false,
            serverSupportsAudioMix: true,
            userPreferredMode: .mixed,
            persistedManualSplits: [],
            persistedAudioPreferences: [:],
            enabledPluginIdentities: [],
            initialRemoteIdentities: ["bob", "carol", "dave"]
        )
        coord.hydrateAfterChannelJoin(remoteIdentities: ["bob", "carol", "dave"])
        await scheduler.drainMainActorTasks()

        coord.setManualSplit(identity: "bob", split: true)
        coord.setEnabledPluginIdentities(["carol"])
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coord.splitIdentities, ["bob", "carol"])
        XCTAssertEqual(coord.currentStatus.splitCount, 2)
        XCTAssertEqual(coord.routing(for: "bob"), .localTrack)
        XCTAssertEqual(coord.routing(for: "carol"), .localTrack)
        XCTAssertEqual(coord.routing(for: "dave"), .server)

        // Fold bob only -> carol stays split, dave stays server.
        coord.setManualSplit(identity: "bob", split: false)
        await scheduler.drainMainActorTasks()

        XCTAssertEqual(coord.splitIdentities, ["carol"])
        XCTAssertEqual(coord.currentStatus.splitCount, 1)
        XCTAssertEqual(coord.routing(for: "bob"), .server)
        XCTAssertEqual(coord.routing(for: "carol"), .localTrack)
        XCTAssertEqual(coord.routing(for: "dave"), .server)
    }
}
