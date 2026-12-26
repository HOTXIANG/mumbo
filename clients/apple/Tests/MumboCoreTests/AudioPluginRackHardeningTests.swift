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

        let readerStarted = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            readerStarted.signal()
            var reads = 0
            while MumboLockFreeAtomics.loadInt32(stopFlag) == 0 || reads <= 100 {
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

        XCTAssertEqual(readerStarted.wait(timeout: .now() + 2.0), .success)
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

    // MARK: - Issue #302: Pre-Fader Sidechain Ducking, Sidetone Ring Buffer, Categories & Undo

    func testSidechainEnvelopeBusAndDuckerAttenuateOver10dBAndRecoverSmoothly() {
        let bus = MumboSidechainEnvelopeBus()
        bus.publishPreFaderRMS(.nan, for: .input)
        XCTAssertEqual(bus.loadPreFaderRMS(for: .input), 0.0)
        bus.publishPreFaderRMS(2.5, for: .input)
        XCTAssertEqual(bus.loadPreFaderRMS(for: .input), 1.0)
        bus.publishPreFaderRMS(0.5, for: .input)
        XCTAssertEqual(bus.loadPreFaderRMS(for: .input), 0.5, accuracy: 0.0001)

        let config = MumboSidechainDuckingConfig.default
        let duckerM1 = MumboSidechainDucker(config: config)
        let duckerM2 = MumboSidechainDucker(config: config)

        let frames = 480
        let sampleRate = 48_000
        var left = [Float](repeating: 16_384.0, count: frames) // Int16-scaled Float32
        var right = [Float](repeating: -16_384.0, count: frames)

        func runBlock(
            ducker: MumboSidechainDucker,
            keyRMS: Float,
            l: inout [Float],
            r: inout [Float]
        ) -> Float {
            l.withUnsafeMutableBufferPointer { lBuf in
                r.withUnsafeMutableBufferPointer { rBuf in
                    var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                    return ptrs.withUnsafeMutableBufferPointer { p in
                        ducker.processNonInterleavedInPlace(
                            channels: p.baseAddress!,
                            channelCount: 2,
                            frameCount: frames,
                            sampleRateHz: sampleRate,
                            keyRMS: keyRMS
                        )
                    }
                }
            }
        }

        // 1. Quiet key -> unity gain (no ducking).
        let quietGain = runBlock(ducker: duckerM1, keyRMS: 0.0, l: &left, r: &right)
        XCTAssertEqual(quietGain, 1.0, accuracy: 0.001)
        XCTAssertEqual(left[0], 16_384.0, accuracy: 0.5)

        // 2. Active mic input (0.5 RMS) -> both masterBus1 and masterBus2 duck > 10 dB.
        var gain1: Float = 1.0
        var gain2: Float = 1.0
        for _ in 0..<5 { // 50 ms
            left = [Float](repeating: 16_384.0, count: frames)
            right = [Float](repeating: -16_384.0, count: frames)
            gain1 = runBlock(ducker: duckerM1, keyRMS: bus.loadPreFaderRMS(for: .input), l: &left, r: &right)
            bus.publishDuckGain(gain1, for: .masterBus1)

            var left2 = [Float](repeating: 16_384.0, count: frames)
            var right2 = [Float](repeating: -16_384.0, count: frames)
            gain2 = runBlock(ducker: duckerM2, keyRMS: bus.loadPreFaderRMS(for: .input), l: &left2, r: &right2)
            bus.publishDuckGain(gain2, for: .masterBus2)
        }
        let attenuationDB1 = MumboSidechainDuckingConfig.gainToDB(gain1)
        let attenuationDB2 = MumboSidechainDuckingConfig.gainToDB(gain2)
        XCTAssertLessThan(attenuationDB1, -10.0, "Expected >10 dB ducking on masterBus1, got \(attenuationDB1) dB")
        XCTAssertLessThan(attenuationDB2, -10.0, "Expected >10 dB ducking on masterBus2, got \(attenuationDB2) dB")
        XCTAssertEqual(bus.loadDuckGain(for: .masterBus1), gain1, accuracy: 0.0001)
        XCTAssertEqual(bus.loadDuckGain(for: .masterBus2), gain2, accuracy: 0.0001)
        // Output amplitude matches duck gain (Int16 scale preserved).
        XCTAssertEqual(left[frames - 1], 16_384.0 * gain1, accuracy: 2.0)

        // 3. Silence -> recovers smoothly back toward unity with bounded per-block step.
        var previousGain = gain1
        var recoveredGain = gain1
        for _ in 0..<50 { // 500 ms
            left = [Float](repeating: 16_384.0, count: frames)
            right = [Float](repeating: -16_384.0, count: frames)
            recoveredGain = runBlock(ducker: duckerM1, keyRMS: 0.0, l: &left, r: &right)
            XCTAssertGreaterThanOrEqual(recoveredGain + 0.0001, previousGain)
            previousGain = recoveredGain
        }
        XCTAssertGreaterThan(recoveredGain, 0.99)

        // 4. Disable while ducked -> smoothly releases back to 1.0 instead of hard-jumping.
        for _ in 0..<5 {
            left = [Float](repeating: 16_384.0, count: frames)
            right = [Float](repeating: -16_384.0, count: frames)
            _ = runBlock(ducker: duckerM1, keyRMS: 0.5, l: &left, r: &right)
        }
        duckerM1.setEnabled(false)
        left = [Float](repeating: 16_384.0, count: frames)
        right = [Float](repeating: -16_384.0, count: frames)
        let firstReleaseGain = runBlock(ducker: duckerM1, keyRMS: 0.5, l: &left, r: &right)
        XCTAssertLessThan(firstReleaseGain, 0.5, "Disabling while ducked must ramp smoothly")
        for _ in 0..<50 {
            left = [Float](repeating: 16_384.0, count: frames)
            right = [Float](repeating: -16_384.0, count: frames)
            _ = runBlock(ducker: duckerM1, keyRMS: 0.5, l: &left, r: &right)
        }
        XCTAssertEqual(duckerM1.currentGain, 1.0, accuracy: 0.001)

        // 5. Non-finite sample sanitization & requestReset().
        duckerM1.setEnabled(true, sendGain: 1.0)
        left = [.nan, .infinity, -.infinity, 1_000.0]
        right = [1_000.0, .nan, 1_000.0, .infinity]
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                _ = ptrs.withUnsafeMutableBufferPointer { p in
                    duckerM1.processNonInterleavedInPlace(
                        channels: p.baseAddress!,
                        channelCount: 2,
                        frameCount: 4,
                        sampleRateHz: sampleRate,
                        keyRMS: 0.5
                    )
                }
            }
        }
        XCTAssertTrue(left.allSatisfy(\.isFinite))
        XCTAssertTrue(right.allSatisfy(\.isFinite))
        duckerM1.requestReset()
        XCTAssertEqual(duckerM1.currentGain, 1.0)
    }

    func testInStreamAudioGateSidechainKeySuppression() {
        let gate = MumboInStreamAudioGate(mode: .vad)
        XCTAssertFalse(gate.isSidechainKeySuppressed)

        gate.setSelfMuted(true)
        XCTAssertTrue(gate.isSidechainKeySuppressed)
        gate.setSelfMuted(false)
        XCTAssertFalse(gate.isSidechainKeySuppressed)

        gate.setMode(.ptt)
        XCTAssertTrue(gate.isSidechainKeySuppressed)
        gate.setPTTActive(true)
        XCTAssertFalse(gate.isSidechainKeySuppressed)
        gate.setPTTActive(false)
        XCTAssertTrue(gate.isSidechainKeySuppressed)

        gate.setMode(.continuous)
        XCTAssertFalse(gate.isSidechainKeySuppressed)
        gate.setDeafened(true)
        XCTAssertTrue(gate.isSidechainKeySuppressed)
    }

    func testLockFreePCMRingBufferPreservesUplinkAndHandlesWraparound() {
        let ring = MumboLockFreePCMRingBuffer(maxChannels: 2, capacityFrames: 256)
        XCTAssertEqual(ring.capacityFrames, 256)

        // 1. Source buffer must never be mutated, non-finite sanitized.
        let origL: [Float] = [0.25, -0.5, .nan, 2.0]
        let origR: [Float] = [-0.25, 0.5, .infinity, -2.0]
        var srcL = origL
        var srcR = origR
        srcL.withUnsafeMutableBufferPointer { lBuf in
            srcR.withUnsafeMutableBufferPointer { rBuf in
                var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { p in
                    let written = ring.writeNonInterleaved(channels: p.baseAddress!, channelCount: 2, frameCount: 4)
                    XCTAssertEqual(written, 4)
                }
            }
        }
        // Check source bit-for-bit unchanged (using bitPattern for NaN).
        XCTAssertEqual(srcL.map(\.bitPattern), origL.map(\.bitPattern))
        XCTAssertEqual(srcR.map(\.bitPattern), origR.map(\.bitPattern))

        // 2. Read back with underrun tail zero-fill.
        var outL = [Float](repeating: 9.0, count: 6)
        var outR = [Float](repeating: 9.0, count: 6)
        outL.withUnsafeMutableBufferPointer { lBuf in
            outR.withUnsafeMutableBufferPointer { rBuf in
                var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { p in
                    let read = ring.readNonInterleaved(channels: p.baseAddress!, channelCount: 2, frameCount: 6)
                    XCTAssertEqual(read, 4)
                }
            }
        }
        XCTAssertEqual(outL[0], 0.25, accuracy: 0.0001)
        XCTAssertEqual(outL[1], -0.5, accuracy: 0.0001)
        XCTAssertEqual(outL[2], 0.0, accuracy: 0.0001)
        XCTAssertEqual(outL[3], 1.0, accuracy: 0.0001)
        XCTAssertEqual(outL[4], 0.0, accuracy: 0.0001)
        XCTAssertEqual(outL[5], 0.0, accuracy: 0.0001)
        XCTAssertEqual(outR[3], -1.0, accuracy: 0.0001)
        XCTAssertEqual(outR[5], 0.0, accuracy: 0.0001)

        // 3. Wraparound + overflow drops excess safely.
        var chunkL = (0..<200).map { Float($0) / 200.0 }
        var chunkR = (0..<200).map { -Float($0) / 200.0 }
        chunkL.withUnsafeMutableBufferPointer { lBuf in
            chunkR.withUnsafeMutableBufferPointer { rBuf in
                var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { p in
                    XCTAssertEqual(ring.writeNonInterleaved(channels: p.baseAddress!, channelCount: 2, frameCount: 200), 200)
                    XCTAssertEqual(ring.writeNonInterleaved(channels: p.baseAddress!, channelCount: 2, frameCount: 200), 56)
                }
            }
        }
        var drainL = [Float](repeating: 0, count: 256)
        var drainR = [Float](repeating: 0, count: 256)
        drainL.withUnsafeMutableBufferPointer { lBuf in
            drainR.withUnsafeMutableBufferPointer { rBuf in
                var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { p in
                    XCTAssertEqual(ring.readNonInterleaved(channels: p.baseAddress!, channelCount: 2, frameCount: 256), 256)
                }
            }
        }
        XCTAssertEqual(drainL[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(drainL[199], 199.0 / 200.0, accuracy: 0.0001)
        XCTAssertEqual(drainL[200], 0.0, accuracy: 0.0001)
        XCTAssertEqual(drainL[255], 55.0 / 200.0, accuracy: 0.0001)
        XCTAssertEqual(ring.availableFrames, 0)

        // 4. Consumer-only drain() discards queued frames safely without corrupting producer writes.
        chunkL.withUnsafeMutableBufferPointer { lBuf in
            chunkR.withUnsafeMutableBufferPointer { rBuf in
                var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { p in
                    XCTAssertEqual(ring.writeNonInterleaved(channels: p.baseAddress!, channelCount: 2, frameCount: 120), 120)
                }
            }
        }
        XCTAssertEqual(ring.availableFrames, 120)
        ring.drain()
        XCTAssertEqual(ring.availableFrames, 0)

        // Subsequent write/read remains aligned and bit-accurate after drain().
        var postL: [Float] = [0.1, 0.2, 0.3, 0.4]
        var postR: [Float] = [-0.1, -0.2, -0.3, -0.4]
        postL.withUnsafeMutableBufferPointer { lBuf in
            postR.withUnsafeMutableBufferPointer { rBuf in
                var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { p in
                    XCTAssertEqual(ring.writeNonInterleaved(channels: p.baseAddress!, channelCount: 2, frameCount: 4), 4)
                }
            }
        }
        var postOutL = [Float](repeating: 0, count: 4)
        var postOutR = [Float](repeating: 0, count: 4)
        postOutL.withUnsafeMutableBufferPointer { lBuf in
            postOutR.withUnsafeMutableBufferPointer { rBuf in
                var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { p in
                    XCTAssertEqual(ring.readNonInterleaved(channels: p.baseAddress!, channelCount: 2, frameCount: 4), 4)
                }
            }
        }
        XCTAssertEqual(postOutL[0], 0.1, accuracy: 0.0001)
        XCTAssertEqual(postOutL[3], 0.4, accuracy: 0.0001)
        XCTAssertEqual(postOutR[0], -0.1, accuracy: 0.0001)
        XCTAssertEqual(postOutR[3], -0.4, accuracy: 0.0001)

        // Concurrent producer write + consumer drain() stress test (zero crashes, finite output).
        let producerDone = expectation(description: "producer finished")
        let stopProducer = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        stopProducer.initialize(to: 0)
        defer {
            stopProducer.deinitialize(count: 1)
            stopProducer.deallocate()
        }
        DispatchQueue.global(qos: .userInteractive).async {
            var bufL = [Float](repeating: 0.3, count: 64)
            var bufR = [Float](repeating: -0.3, count: 64)
            bufL.withUnsafeMutableBufferPointer { lBuf in
                bufR.withUnsafeMutableBufferPointer { rBuf in
                    var ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                    ptrs.withUnsafeMutableBufferPointer { p in
                        while MumboLockFreeAtomics.loadInt32(stopProducer) == 0 {
                            ring.writeNonInterleaved(channels: p.baseAddress!, channelCount: 2, frameCount: 64)
                        }
                    }
                }
            }
            producerDone.fulfill()
        }
        for _ in 0..<200 {
            ring.drain()
        }
        MumboLockFreeAtomics.storeInt32(1, to: stopProducer)
        wait(for: [producerDone], timeout: 5.0)
        ring.drain()
        XCTAssertEqual(ring.availableFrames, 0)
    }

    func testPluginCategoryAutoAndCustomOverridesAndUnavailableSidechain() throws {
        XCTAssertEqual(MumboPluginCategoryStore.autoCategory(name: "AUNBandEQ"), .eq)
        XCTAssertEqual(MumboPluginCategoryStore.autoCategory(name: "AUDynamicsProcessor"), .dynamics)
        XCTAssertEqual(MumboPluginCategoryStore.autoCategory(name: "AUMatrixReverb"), .reverb)
        XCTAssertEqual(MumboPluginCategoryStore.autoCategory(name: "AUDelay"), .delay)
        XCTAssertEqual(MumboPluginCategoryStore.autoCategory(name: "AUPitch"), .modulation)
        XCTAssertEqual(MumboPluginCategoryStore.autoCategory(name: "AUDistortion"), .distortion)
        XCTAssertEqual(MumboPluginCategoryStore.autoCategory(name: "Stereo Gain Utility"), .utility)
        XCTAssertEqual(MumboPluginCategoryStore.autoCategory(name: "MysteryFX"), .other)
        XCTAssertEqual(MumboPluginCategoryStore.autoCategory(name: "Sample Tool"), .other)

        var store = MumboPluginCategoryStore()
        store.setOverride("Podcast Voice", for: "au:1:2:3:extra")
        XCTAssertTrue(store.isCustomOverride(for: "au:1:2:3"))
        XCTAssertEqual(store.resolvedCategory(identifier: "au:1:2:3", name: "AUNBandEQ"), "Podcast Voice")
        XCTAssertTrue(store.allAvailableCategories().contains("Podcast Voice"))

        let encoded = try JSONEncoder().encode(store)
        let decoded = try JSONDecoder().decode(MumboPluginCategoryStore.self, from: encoded)
        XCTAssertEqual(decoded, store)

        store.setOverride("   ", for: "au:1:2:3")
        XCTAssertFalse(store.isCustomOverride(for: "au:1:2:3"))
        XCTAssertEqual(store.resolvedCategory(identifier: "au:1:2:3", name: "AUNBandEQ"), "EQ & Filter")

        // Unavailable sidechain source placeholder checks.
        let inputSC = TrackSendRoute(sourceKey: "input", destinationKey: "masterBus1", mode: .sidechain)
        XCTAssertTrue(MumboTrackSendRouter.sidechainSourceStatus(for: inputSC).isAvailable)

        let remoteSC = TrackSendRoute(sourceKey: "remote:alice", destinationKey: "masterBus1", mode: .sidechain)
        let postMixStatus = MumboTrackSendRouter.sidechainSourceStatus(
            for: remoteSC,
            availableRemoteIdentities: ["alice"],
            supportsRemotePreMix: false
        )
        XCTAssertFalse(postMixStatus.isAvailable)
        XCTAssertNotNil(postMixStatus.placeholderReason)

        let offlineStatus = MumboTrackSendRouter.sidechainSourceStatus(
            for: remoteSC,
            availableRemoteIdentities: [],
            supportsRemotePreMix: true
        )
        XCTAssertFalse(offlineStatus.isAvailable)
        XCTAssertNotNil(offlineStatus.placeholderReason)

        let liveRemoteStatus = MumboTrackSendRouter.sidechainSourceStatus(
            for: remoteSC,
            availableRemoteIdentities: ["alice"],
            supportsRemotePreMix: true
        )
        XCTAssertTrue(liveRemoteStatus.isAvailable)

        // Undo history migrates legacy masterBus key.
        var history = MumboTrackChainUndoHistory()
        let p = MumboTrackPlugin(id: "u1", name: "EQ", subtitle: "Apple", identifier: "au:1:2:3")
        history.capture(trackKey: "masterBus", slotCount: 12, plugins: [p])
        XCTAssertTrue(history.canRestore(for: "masterBus1"))
        let popped = history.pop(for: "masterBus1")
        XCTAssertEqual(popped?.trackKey, "masterBus1")
        XCTAssertEqual(popped?.slotCount, 12)
        XCTAssertEqual(popped?.plugins.map(\.id), ["u1"])
        XCTAssertFalse(history.canRestore(for: "masterBus1"))
    }
}
