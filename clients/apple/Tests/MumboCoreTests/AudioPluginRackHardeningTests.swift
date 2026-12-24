import Foundation
@testable import MumboCore
import XCTest

final class AudioPluginRackHardeningTests: XCTestCase {
    private var suiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.mumbo.rackHardening.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)!
        testDefaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        testDefaults.removePersistentDomain(forName: suiteName)
        testDefaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - 4 Fixed Tracks & Legacy Migration

    func testFourFixedTracksAndLegacyMasterBusMigration() throws {
        XCTAssertEqual(
            MumboTrackKey.fixedTracks,
            [.input, .sidetone, .masterBus1, .masterBus2]
        )
        XCTAssertEqual(MumboTrackKey.input.shortBadge, "IN")
        XCTAssertEqual(MumboTrackKey.sidetone.shortBadge, "MON")
        XCTAssertEqual(MumboTrackKey.masterBus1.shortBadge, "M1")
        XCTAssertEqual(MumboTrackKey.masterBus2.shortBadge, "M2")

        // Legacy alias and rawKey migration.
        XCTAssertEqual(MumboTrackKey.masterBus, .masterBus1)
        XCTAssertEqual(MumboTrackKey.masterBus.rawKey, "masterBus1")
        XCTAssertEqual(MumboTrackKey(rawKey: "masterBus"), .masterBus1)
        XCTAssertEqual(MumboTrackKey(rawKey: "masterBus1"), .masterBus1)
        XCTAssertEqual(MumboTrackKey(rawKey: "masterBus2"), .masterBus2)
        XCTAssertEqual(MumboTrackKey(rawKey: "sidetone"), .sidetone)
        XCTAssertNil(MumboTrackKey(rawKey: "remote:"))

        // Legacy preset JSON without `mix` and with `sourceTrackKey: "masterBus"`.
        let legacyJSON = """
        {
          "version": 1,
          "exportedAt": "2026-01-01T00:00:00Z",
          "name": "Legacy Master",
          "sourceTrackKey": "masterBus",
          "sourceTrackTitle": "Master Bus (Output)",
          "slotCount": 4,
          "plugins": [
            {
              "name": "EQ",
              "subtitle": "Apple · Effect",
              "source": "audioUnit",
              "identifier": "au:1:2:3",
              "bypassed": false,
              "stageGain": 1.25,
              "autoLoad": true,
              "savedParameterValues": {"1": 0.5}
            }
          ]
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MumboTrackChainPresetFile.self, from: legacyJSON)
        XCTAssertEqual(decoded.sourceTrackKey, "masterBus1")
        XCTAssertEqual(decoded.sourceTrackTitle, "Master Bus 1")
        XCTAssertEqual(decoded.plugins.count, 1)
        XCTAssertEqual(decoded.plugins[0].mix, 1.0, accuracy: 0.0001)
        XCTAssertEqual(decoded.plugins[0].stageGain, 1.25, accuracy: 0.0001)

        // Lossless chain map migration (both legacy & new present, deduplicated by plugin id).
        let pShared = MumboTrackPlugin(id: "shared", name: "Shared", subtitle: "s", identifier: "au:1:1:1")
        let pLegacy = MumboTrackPlugin(id: "legacy-only", name: "Legacy", subtitle: "l", identifier: "au:1:2:1")
        let pNew = MumboTrackPlugin(id: "new-only", name: "New", subtitle: "n", identifier: "au:1:3:1")
        let migrated = MumboAudioRackConfigMigrator.migrateTrackChains([
            "masterBus": [pShared, pLegacy],
            "masterBus1": [pNew, pShared]
        ])
        XCTAssertNil(migrated["masterBus"])
        XCTAssertEqual(migrated["masterBus1"]?.map(\.id), ["new-only", "shared", "legacy-only"])

        let migratedSlots = MumboAudioRackConfigMigrator.migrateSlotCounts([
            "masterBus": 12,
            "masterBus1": 8,
            "sidetone": 999
        ])
        XCTAssertNil(migratedSlots["masterBus"])
        XCTAssertEqual(migratedSlots["masterBus1"], 12)
        XCTAssertEqual(migratedSlots["sidetone"], MumboAudioRackConfig.maxInsertSlots)
    }

    func testPluginSanitizationAndMixMatching() {
        let plugin = MumboTrackPlugin(
            id: "p1",
            name: "Comp",
            subtitle: "Test",
            identifier: "au:1:2:3",
            stageGain: .nan,
            mix: .infinity
        )
        XCTAssertEqual(plugin.stageGain, 1.0)
        XCTAssertEqual(plugin.mix, 1.0)

        let clamped = MumboTrackPlugin(
            id: "p2",
            name: "Comp",
            subtitle: "Test",
            identifier: "au:1:2:3",
            stageGain: -5.0,
            mix: 2.5
        )
        XCTAssertEqual(clamped.stageGain, 0.0)
        XCTAssertEqual(clamped.mix, 1.0)

        let preset = MumboAudioPluginChainPreset(name: "MixTest", slotCount: 8, plugins: [clamped])
        var modified = preset.makePlugins()
        XCTAssertTrue(preset.matches(modified))
        modified[0].mix = 0.4
        XCTAssertFalse(preset.matches(modified))
    }

    // MARK: - TrackSendRoute Validation, DFS Cycle Prevention & Anti-Comb-Filter

    func testSendRouteConstraintsAndDFSCycleDetection() {
        // Valid input -> sidetone (.audio), input -> masterBus1 (.audio / .sidechain).
        XCTAssertTrue(MumboTrackSendRouter.canAddRoute(
            source: "input",
            destination: "sidetone",
            mode: .audio,
            existingRoutes: []
        ))
        XCTAssertTrue(MumboTrackSendRouter.canAddRoute(
            source: "input",
            destination: "masterBus1",
            mode: .audio,
            existingRoutes: []
        ))
        XCTAssertTrue(MumboTrackSendRouter.canAddRoute(
            source: "input",
            destination: "masterBus2",
            mode: .sidechain,
            existingRoutes: []
        ))

        // Sidetone rejects sidechain mode and non-input sources.
        let badMode = MumboTrackSendRouter.validateRoute(
            TrackSendRoute(sourceKey: "input", destinationKey: "sidetone", mode: .sidechain),
            existingRoutes: []
        )
        XCTAssertEqual(badMode, .failure(.invalidSidetoneMode))

        let badSource = MumboTrackSendRouter.validateRoute(
            TrackSendRoute(sourceKey: "remote:alice", destinationKey: "sidetone", mode: .audio),
            existingRoutes: []
        )
        XCTAssertEqual(badSource, .failure(.invalidSidetoneSource("remote:alice")))

        // Terminal buses (sidetone, masterBus1, masterBus2) cannot emit sends.
        for bus in [MumboTrackKey.sidetone, .masterBus1, .masterBus2] {
            let res = MumboTrackSendRouter.validateRoute(
                TrackSendRoute(sourceKey: bus.rawKey, destinationKey: "input", mode: .audio),
                existingRoutes: []
            )
            XCTAssertEqual(res, .failure(.sourceCannotSend(bus.rawKey)))
        }

        // Self-loop rejected.
        XCTAssertTrue(MumboTrackSendRouter.wouldCreateSendCycle(
            from: "input",
            to: "input",
            existingRoutes: []
        ))
        let selfLoop = MumboTrackSendRouter.validateRoute(
            TrackSendRoute(sourceKey: "input", destinationKey: "input", mode: .audio),
            existingRoutes: []
        )
        XCTAssertEqual(selfLoop, .failure(.selfSendNotAllowed("input")))

        // Indirect 3-node DFS cycle: remote:a -> remote:b -> remote:c, then remote:c -> remote:a rejected.
        let chain = [
            TrackSendRoute(sourceKey: "remote:a", destinationKey: "remote:b", mode: .audio),
            TrackSendRoute(sourceKey: "remote:b", destinationKey: "remote:c", mode: .audio)
        ]
        XCTAssertTrue(MumboTrackSendRouter.wouldCreateSendCycle(
            from: "remote:c",
            to: "remote:a",
            existingRoutes: chain
        ))
        XCTAssertFalse(MumboTrackSendRouter.wouldCreateSendCycle(
            from: "remote:a",
            to: "remote:c",
            existingRoutes: chain
        ))
        let cycleResult = MumboTrackSendRouter.validateRoute(
            TrackSendRoute(sourceKey: "remote:c", destinationKey: "remote:a", mode: .audio),
            existingRoutes: chain
        )
        XCTAssertEqual(cycleResult, .failure(.wouldCreateCycle(source: "remote:c", destination: "remote:a")))

        // Legacy "masterBus" inside route JSON migrates to "masterBus1".
        let legacyRoute = TrackSendRoute(sourceKey: "input", destinationKey: "masterBus", mode: .audio, gain: .nan)
        XCTAssertEqual(legacyRoute.destinationKey, "masterBus1")
        XCTAssertEqual(legacyRoute.gain, 1.0)
    }

    func testMasterBusNeverMixesUpstreamAudioSends() {
        let routes = [
            TrackSendRoute(sourceKey: "input", destinationKey: "sidetone", mode: .audio, gain: 0.8),
            TrackSendRoute(sourceKey: "input", destinationKey: "masterBus1", mode: .audio, gain: 1.0),
            TrackSendRoute(sourceKey: "input", destinationKey: "masterBus1", mode: .sidechain, gain: 0.6),
            TrackSendRoute(sourceKey: "input", destinationKey: "masterBus2", mode: .audio, gain: 0.9)
        ]

        // Anti-comb-filter invariant: Master Buses MUST return empty mixable audio sends.
        XCTAssertTrue(MumboTrackSendRouter.effectiveMixableAudioSends(for: "masterBus1", routes: routes).isEmpty)
        XCTAssertTrue(MumboTrackSendRouter.effectiveMixableAudioSends(for: "masterBus", routes: routes).isEmpty)
        XCTAssertTrue(MumboTrackSendRouter.effectiveMixableAudioSends(for: "masterBus2", routes: routes).isEmpty)

        // Sidechain sends remain queryable separately (do not double-mix audible signal).
        let sc = MumboTrackSendRouter.effectiveSidechainSends(for: "masterBus1", routes: routes)
        XCTAssertEqual(sc.count, 1)
        XCTAssertEqual(sc[0].sourceKey, "input")
        XCTAssertEqual(sc[0].mode, .sidechain)

        // Sidetone accepts input .audio send only.
        let sidetoneSends = MumboTrackSendRouter.effectiveMixableAudioSends(for: "sidetone", routes: routes)
        XCTAssertEqual(sidetoneSends.count, 1)
        XCTAssertEqual(sidetoneSends[0].sourceKey, "input")
        XCTAssertEqual(sidetoneSends[0].gain, 0.8, accuracy: 0.0001)

        // sanitizedRoutes strips invalid/cycle-forming entries safely.
        let dirty = [
            TrackSendRoute(sourceKey: "masterBus1", destinationKey: "input", mode: .audio),
            TrackSendRoute(sourceKey: "input", destinationKey: "sidetone", mode: .sidechain),
            TrackSendRoute(sourceKey: "remote:a", destinationKey: "remote:b", mode: .audio),
            TrackSendRoute(sourceKey: "remote:b", destinationKey: "remote:a", mode: .audio),
            TrackSendRoute(sourceKey: "input", destinationKey: "sidetone", mode: .audio)
        ]
        let clean = MumboTrackSendRouter.sanitizedRoutes(dirty)
        XCTAssertEqual(clean.count, 2)
        XCTAssertEqual(clean.map(\.id), ["remote:a->remote:b:audio", "input->sidetone:audio"])
    }

    // MARK: - Safe Mode Recovery Store

    func testSafeModeRecoveryMigratesKeysAndHandlesCorruptDefaults() {
        let store = MumboSafeModeRecoveryStore(
            userDefaults: testDefaults,
            pendingKey: "test.hardening.pending",
            lifecycleKey: "test.hardening.lifecycle"
        )

        store.beginVerification(for: ["masterBus", "input", "masterBus1"])
        store.recordLifecycleState(.inactive)
        let ctx = store.evaluateStartupRecovery()
        XCTAssertTrue(ctx.shouldOfferSafeMode)
        XCTAssertEqual(ctx.pendingTrackKeys, ["input", "masterBus1"])

        // Background exit must NOT trigger false Safe Mode.
        store.recordLifecycleState(.background)
        XCTAssertFalse(store.evaluateStartupRecovery().shouldOfferSafeMode)

        // Corrupt non-array value must never crash.
        testDefaults.set(12345, forKey: "test.hardening.pending")
        testDefaults.set("corrupt_state", forKey: "test.hardening.lifecycle")
        XCTAssertFalse(store.evaluateStartupRecovery().shouldOfferSafeMode)
    }

    // MARK: - Lock-Free Snapshot & Hazard Pointer Reclamation

    private final class DummySnapshot {
        let value: Int
        let onDeinit: () -> Void
        init(value: Int, onDeinit: @escaping () -> Void) {
            self.value = value
            self.onDeinit = onDeinit
        }
        deinit { onDeinit() }
    }

    func testLockFreeSnapshotHazardPointerDefersReclamationAndStressesConcurrently() {
        var deinitCount = 0
        let countLock = NSLock()
        let incDeinit: () -> Void = {
            countLock.lock()
            deinitCount += 1
            countLock.unlock()
        }

        let slot = MumboLockFreeSnapshotSlot<DummySnapshot>(initial: DummySnapshot(value: 1, onDeinit: incDeinit))

        // Hold snapshot 1 inside a hazard slot while publishing snapshot 2.
        slot.withCurrentSnapshot { held in
            XCTAssertEqual(held?.value, 1)
            slot.publish(DummySnapshot(value: 2, onDeinit: incDeinit))
            // Snapshot 1 MUST stay alive while reader holds hazard pointer!
            XCTAssertEqual(slot.reclaimRetired(), 0)
            XCTAssertEqual(slot.retiredCount, 1)
            XCTAssertEqual(held?.value, 1)
        }

        // Once reader exits hazard slot, control thread reclaims snapshot 1 immediately.
        XCTAssertEqual(slot.reclaimRetired(), 1)
        XCTAssertEqual(slot.retiredCount, 0)
        countLock.lock()
        XCTAssertEqual(deinitCount, 1)
        countLock.unlock()

        // Concurrent reader/writer stress test (zero crashes, zero use-after-free).
        let readerDone = expectation(description: "reader finished")
        let stopFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        stopFlag.initialize(to: 0)
        defer {
            stopFlag.deinitialize(count: 1)
            stopFlag.deallocate()
        }

        DispatchQueue.global(qos: .userInteractive).async {
            var reads = 0
            while MumboLockFreeAtomics.loadInt32(stopFlag) == 0 {
                slot.withCurrentSnapshot { snap in
                    if let snap {
                        XCTAssertGreaterThanOrEqual(snap.value, 1)
                    }
                }
                reads += 1
            }
            XCTAssertGreaterThan(reads, 100)
            readerDone.fulfill()
        }

        for i in 3...500 {
            slot.publish(DummySnapshot(value: i, onDeinit: {}))
        }
        MumboLockFreeAtomics.storeInt32(1, to: stopFlag)
        wait(for: [readerDone], timeout: 5.0)
        _ = slot.reclaimRetired()
        XCTAssertEqual(slot.currentSnapshot()?.value, 500)
    }

    func testLockFreeAtomicsAndMeterStorageSanitizeNonFiniteValues() {
        let meter = MumboAtomicMeterStorage(sampleRateHz: 48_000, bufferFrames: 256)
        meter.updateFromAudioThread(rms: .nan, peak: .infinity, frameCount: 512, activePlugins: 2)
        let snap = meter.snapshot()
        XCTAssertEqual(snap.rms, 0.0)
        XCTAssertEqual(snap.peak, 0.0)
        XCTAssertEqual(snap.bufferFrames, 512)
        XCTAssertEqual(snap.activePlugins, 2)
        XCTAssertEqual(snap.sampleRateHz, 48_000)
    }

    // MARK: - DSP Buffer Safety: NaN/Inf, Zero-Length, Interleaved/Non-Interleaved, Mono↔Stereo

    func testDSPHelpersSanitizeNaNInfAndZeroLengthBuffers() {
        XCTAssertEqual(MumboAudioDSPHelpers.sanitizeUnitSample(.nan), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.sanitizeUnitSample(.infinity), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.sanitizeUnitSample(-.infinity), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.sanitizeUnitSample(2.0), 1.0)
        XCTAssertEqual(MumboAudioDSPHelpers.sanitizeUnitSample(-2.0), -1.0)

        XCTAssertEqual(
            MumboAudioDSPHelpers.blendDryWet(dry: 0.5, wet: .nan, stageGain: 1.0, mix: 0.5),
            0.25,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            MumboAudioDSPHelpers.blendDryWet(dry: 0.5, wet: 1.0, stageGain: 1.0, mix: 0.5),
            0.75,
            accuracy: 0.0001
        )

        // Zero-length buffer calls must not crash.
        var dummy: Float = 0
        withUnsafeMutablePointer(to: &dummy) { ptr in
            var ptrArr = [ptr]
            ptrArr.withUnsafeMutableBufferPointer { buf in
                let base = buf.baseAddress!
                let levels = MumboAudioDSPHelpers.computeLevelsNonInterleaved(
                    from: base,
                    channelCount: 1,
                    frameOffset: 0,
                    frameCount: 0,
                    scale: MumboAudioDSPHelpers.int16ToUnit
                )
                XCTAssertEqual(levels.rms, 0.0)
                XCTAssertEqual(levels.peak, 0.0)
            }
            let iLevels = MumboAudioDSPHelpers.computeLevelsInterleaved(
                from: ptr,
                channelCount: 2,
                frameOffset: 0,
                frameCount: 0,
                scale: MumboAudioDSPHelpers.int16ToUnit
            )
            XCTAssertEqual(iLevels.rms, 0.0)
            XCTAssertEqual(iLevels.peak, 0.0)
        }
    }

    func testMonoStereoAndInterleavedMappingNeverOverwritesChannels() {
        let frames = 4
        var stereoL: [Float] = [16_384, .nan, -16_384, 32_767]
        var stereoR: [Float] = [-16_384, .infinity, 16_384, -32_768]
        var workL = [Float](repeating: 0, count: frames)
        var workR = [Float](repeating: 0, count: frames)

        // Normalize stereo -> stereo with NaN/Inf sanitized.
        stereoL.withUnsafeMutableBufferPointer { sL in
            stereoR.withUnsafeMutableBufferPointer { sR in
                workL.withUnsafeMutableBufferPointer { dL in
                    workR.withUnsafeMutableBufferPointer { dR in
                        var srcPtrs = [sL.baseAddress!, sR.baseAddress!]
                        var dstPtrs = [dL.baseAddress!, dR.baseAddress!]
                        srcPtrs.withUnsafeMutableBufferPointer { sp in
                            dstPtrs.withUnsafeMutableBufferPointer { dp in
                                MumboAudioDSPHelpers.normalizeNonInterleaved(
                                    source: sp.baseAddress!,
                                    sourceChannels: 2,
                                    destination: dp.baseAddress!,
                                    destinationChannels: 2,
                                    frameOffset: 0,
                                    frameCount: frames
                                )
                                XCTAssertTrue(MumboAudioDSPHelpers.hasNonFiniteSample(dp.baseAddress![0], count: frames) == false)
                                XCTAssertTrue(MumboAudioDSPHelpers.hasNonFiniteSample(dp.baseAddress![1], count: frames) == false)
                                XCTAssertEqual(dp.baseAddress![0][0], 0.5, accuracy: 0.001)
                                XCTAssertEqual(dp.baseAddress![1][0], -0.5, accuracy: 0.001)
                                XCTAssertEqual(dp.baseAddress![0][1], 0.0, accuracy: 0.001)
                                XCTAssertEqual(dp.baseAddress![1][1], 0.0, accuracy: 0.001)

                                // Downmix stereo -> mono into workL without corrupting workR source before reading.
                                MumboAudioDSPHelpers.normalizeNonInterleaved(
                                    source: sp.baseAddress!,
                                    sourceChannels: 2,
                                    destination: dp.baseAddress!,
                                    destinationChannels: 1,
                                    frameOffset: 0,
                                    frameCount: frames
                                )
                                XCTAssertEqual(dp.baseAddress![0][0], 0.0, accuracy: 0.001)
                            }
                        }
                    }
                }
            }
        }

        // Interleaved stereo round-trip preserving distinct L/R channels.
        var interleaved: [Float] = [16_384, -8_192, .nan, .infinity, -16_384, 8_192, 0, 32_767]
        interleaved.withUnsafeMutableBufferPointer { iBuf in
            workL.withUnsafeMutableBufferPointer { dL in
                workR.withUnsafeMutableBufferPointer { dR in
                    var dstPtrs = [dL.baseAddress!, dR.baseAddress!]
                    dstPtrs.withUnsafeMutableBufferPointer { dp in
                        MumboAudioDSPHelpers.deinterleaveAndNormalize(
                            interleaved: iBuf.baseAddress!,
                            sourceChannels: 2,
                            destination: dp.baseAddress!,
                            destinationChannels: 2,
                            frameOffset: 0,
                            frameCount: frames
                        )
                        XCTAssertEqual(dp.baseAddress![0][0], 0.5, accuracy: 0.001)
                        XCTAssertEqual(dp.baseAddress![1][0], -0.25, accuracy: 0.001)
                        XCTAssertEqual(dp.baseAddress![0][1], 0.0, accuracy: 0.001)
                        XCTAssertEqual(dp.baseAddress![1][1], 0.0, accuracy: 0.001)

                        let levels = MumboAudioDSPHelpers.denormalizeAndInterleave(
                            source: dp.baseAddress!,
                            sourceChannels: 2,
                            interleaved: iBuf.baseAddress!,
                            destinationChannels: 2,
                            frameOffset: 0,
                            frameCount: frames
                        )
                        XCTAssertTrue(levels.rms.isFinite)
                        XCTAssertTrue(levels.peak.isFinite)
                        XCTAssertEqual(iBuf[0], 16_383.5, accuracy: 1.0)
                        XCTAssertEqual(iBuf[1], -8_191.75, accuracy: 1.0)
                        XCTAssertEqual(iBuf[2], 0.0, accuracy: 0.001)
                        XCTAssertEqual(iBuf[3], 0.0, accuracy: 0.001)
                    }
                }
            }
        }
    }
}
