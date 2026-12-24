import Foundation
import XCTest
@testable import MumboCore

final class AudioTransmitControllerTests: XCTestCase {
    // MARK: - MumboVADConfiguration

    func testVADConfigurationNormalizesOutOfRangeAndNonFiniteValues() throws {
        let inverted = MumboVADConfiguration(
            lowerThreshold: 0.7,
            upperThreshold: 0.3,
            holdDurationSeconds: -2.0,
            minAttackSamples: 0
        )
        XCTAssertEqual(inverted.lowerThreshold, 0.7)
        XCTAssertEqual(inverted.upperThreshold, 0.7)
        XCTAssertEqual(inverted.holdDurationSeconds, 0.0)
        XCTAssertEqual(inverted.minAttackSamples, 1)

        let extreme = MumboVADConfiguration(
            lowerThreshold: -0.5,
            upperThreshold: 2.5,
            holdDurationSeconds: .infinity,
            minAttackSamples: -5
        )
        XCTAssertEqual(extreme.lowerThreshold, 0.0)
        XCTAssertEqual(extreme.upperThreshold, 1.0)
        XCTAssertEqual(extreme.holdDurationSeconds, 0.0)
        XCTAssertEqual(extreme.minAttackSamples, 1)

        let nonFinite = MumboVADConfiguration(
            lowerThreshold: .nan,
            upperThreshold: -.infinity,
            holdDurationSeconds: .nan,
            minAttackSamples: 3
        )
        XCTAssertEqual(nonFinite.lowerThreshold, 0.0)
        XCTAssertEqual(nonFinite.upperThreshold, 0.0)
        XCTAssertEqual(nonFinite.holdDurationSeconds, 0.0)
        XCTAssertEqual(nonFinite.minAttackSamples, 3)

        // Codable round-trip normalizes out-of-range JSON values
        let rawJSON = """
        {
          "lower_threshold": 0.9,
          "upper_threshold": 0.4,
          "hold_duration_seconds": -1.5,
          "min_attack_samples": 0
        }
        """
        let decoded = try JSONDecoder().decode(MumboVADConfiguration.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.lowerThreshold, 0.9)
        XCTAssertEqual(decoded.upperThreshold, 0.9)
        XCTAssertEqual(decoded.holdDurationSeconds, 0.0)
        XCTAssertEqual(decoded.minAttackSamples, 1)
    }

    // MARK: - MumboVADGate

    func testVADGateDualThresholdHysteresisAndAttackFrames() {
        let config = MumboVADConfiguration(
            lowerThreshold: 0.10,
            upperThreshold: 0.30,
            holdDurationSeconds: 0.20,
            minAttackSamples: 3
        )
        var gate = MumboVADGate(configuration: config)
        XCTAssertEqual(gate.state, .silent)
        XCTAssertFalse(gate.isOpen)

        // Level between lower and upper stays closed while silent
        XCTAssertFalse(gate.update(level: 0.20, deltaSeconds: 0.05))
        XCTAssertEqual(gate.state, .silent)

        // Two frames >= upper are not enough (minAttackSamples == 3)
        XCTAssertFalse(gate.update(level: 0.30, deltaSeconds: 0.05))
        XCTAssertEqual(gate.state, .attacking(consecutiveFrames: 1))
        XCTAssertFalse(gate.update(level: 0.40, deltaSeconds: 0.05))
        XCTAssertEqual(gate.state, .attacking(consecutiveFrames: 2))

        // Drop below upper resets attack counter
        XCTAssertFalse(gate.update(level: 0.25, deltaSeconds: 0.05))
        XCTAssertEqual(gate.state, .silent)

        // Three consecutive frames >= upper open the gate
        XCTAssertFalse(gate.update(level: 0.30, deltaSeconds: 0.05))
        XCTAssertFalse(gate.update(level: 0.31, deltaSeconds: 0.05))
        XCTAssertTrue(gate.update(level: 0.35, deltaSeconds: 0.05))
        XCTAssertEqual(gate.state, .speaking)
        XCTAssertTrue(gate.isOpen)

        // Stays open while strictly above lower threshold
        XCTAssertTrue(gate.update(level: 0.15, deltaSeconds: 0.05))
        XCTAssertEqual(gate.state, .speaking)

        // Drops to/below lower -> enters hold and stays open
        XCTAssertTrue(gate.update(level: 0.10, deltaSeconds: 0.05))
        if case let .hold(elapsed) = gate.state {
            XCTAssertEqual(elapsed, 0.05, accuracy: 1e-9)
        } else {
            XCTFail("Expected .hold state, got \(gate.state)")
        }
        XCTAssertTrue(gate.update(level: 0.02, deltaSeconds: 0.10))
        if case let .hold(elapsed) = gate.state {
            XCTAssertEqual(elapsed, 0.15, accuracy: 1e-9)
        } else {
            XCTFail("Expected .hold state, got \(gate.state)")
        }

        // Rising back above lower during hold returns to speaking
        XCTAssertTrue(gate.update(level: 0.12, deltaSeconds: 0.05))
        XCTAssertEqual(gate.state, .speaking)

        // Drop again and exhaust hold duration
        XCTAssertTrue(gate.update(level: 0.0, deltaSeconds: 0.10))
        XCTAssertEqual(gate.state, .hold(elapsedSeconds: 0.10))
        XCTAssertFalse(gate.update(level: 0.0, deltaSeconds: 0.10))
        XCTAssertEqual(gate.state, .silent)
        XCTAssertFalse(gate.isOpen)
    }

    func testVADGateSingleAttackSampleAndZeroHold() {
        let config = MumboVADConfiguration(
            lowerThreshold: 0.1,
            upperThreshold: 0.25,
            holdDurationSeconds: 0.0,
            minAttackSamples: 1
        )
        var gate = MumboVADGate(configuration: config)

        XCTAssertTrue(gate.update(level: 0.25, deltaSeconds: 0.02))
        XCTAssertEqual(gate.state, .speaking)
        XCTAssertFalse(gate.update(level: 0.05, deltaSeconds: 0.02))
        XCTAssertEqual(gate.state, .silent)
    }

    func testVADGateSanitizesNonFiniteAndNegativeInputsAndReset() {
        let config = MumboVADConfiguration(
            lowerThreshold: 0.10,
            upperThreshold: 0.25,
            holdDurationSeconds: 0.20,
            minAttackSamples: 1
        )
        var gate = MumboVADGate(configuration: config)

        // Non-finite and negative inputs must not open the gate
        XCTAssertFalse(gate.update(level: .nan, deltaSeconds: 0.05))
        XCTAssertFalse(gate.update(level: .infinity, deltaSeconds: 0.05))
        XCTAssertFalse(gate.update(level: -.infinity, deltaSeconds: 0.05))
        XCTAssertFalse(gate.update(level: -0.9, deltaSeconds: -1.0))
        XCTAssertEqual(gate.state, .silent)

        // Open gate cleanly
        XCTAssertTrue(gate.update(level: 0.5, deltaSeconds: 0.02))
        XCTAssertEqual(gate.state, .speaking)

        // Corrupted NaN level enters hold, negative/non-finite delta does not corrupt elapsed time
        XCTAssertTrue(gate.update(level: .nan, deltaSeconds: -0.5))
        XCTAssertEqual(gate.state, .hold(elapsedSeconds: 0.0))
        XCTAssertTrue(gate.update(level: .infinity, deltaSeconds: .nan))
        XCTAssertEqual(gate.state, .hold(elapsedSeconds: 0.0))
        XCTAssertTrue(gate.update(level: -.infinity, deltaSeconds: .infinity))
        XCTAssertEqual(gate.state, .hold(elapsedSeconds: 0.0))

        // Valid delta closes gate normally
        XCTAssertFalse(gate.update(level: 0.0, deltaSeconds: 0.25))
        XCTAssertEqual(gate.state, .silent)

        // Reset from speaking returns to silent
        XCTAssertTrue(gate.update(level: 0.9, deltaSeconds: 0.01))
        XCTAssertEqual(gate.state, .speaking)
        gate.reset()
        XCTAssertEqual(gate.state, .silent)
        XCTAssertFalse(gate.isOpen)
    }

    // MARK: - MumboPTTState

    func testPTTMultiTriggerReferenceCounting() {
        var state = MumboPTTState(
            transmitMode: .ptt,
            isMuted: true,
            isDeafened: false,
            isConnected: true
        )
        XCTAssertFalse(state.shouldTransmit)

        state.pressTrigger(.hotkey)
        XCTAssertTrue(state.shouldTransmit)
        XCTAssertEqual(state.activeTriggers, [.hotkey])

        state.pressTrigger(.floatingButton)
        XCTAssertTrue(state.shouldTransmit)
        XCTAssertEqual(state.activeTriggers, [.hotkey, .floatingButton])

        // Releasing one trigger keeps transmission active
        state.releaseTrigger(.hotkey)
        XCTAssertTrue(state.shouldTransmit)
        XCTAssertEqual(state.activeTriggers, [.floatingButton])

        // Releasing the last trigger stops transmission and mutes
        state.releaseTrigger(.floatingButton)
        XCTAssertFalse(state.shouldTransmit)
        XCTAssertTrue(state.activeTriggers.isEmpty)
        XCTAssertTrue(state.isMuted)
    }

    func testPTTDeafenAndDisconnectSafetyInvariants() {
        var state = MumboPTTState(
            transmitMode: .ptt,
            isMuted: true,
            isDeafened: false,
            isConnected: true
        )

        state.pressTrigger(.hotkey)
        state.pressTrigger(.mcpDebug)
        XCTAssertTrue(state.shouldTransmit)

        // Deafening immediately cuts transmission and clears triggers
        state.setDeafened(true)
        XCTAssertFalse(state.shouldTransmit)
        XCTAssertTrue(state.isMuted)
        XCTAssertTrue(state.activeTriggers.isEmpty)

        // Pressing while deafened is ignored
        state.pressTrigger(.hotkey)
        XCTAssertFalse(state.shouldTransmit)
        XCTAssertTrue(state.activeTriggers.isEmpty)

        // Undeafening does not unexpectedly hot-mic
        state.setDeafened(false)
        XCTAssertFalse(state.shouldTransmit)
        XCTAssertTrue(state.isMuted)

        // Press again, then disconnect clears triggers and prevents transmission
        state.pressTrigger(.floatingButton)
        XCTAssertTrue(state.shouldTransmit)
        state.handleDisconnected()
        XCTAssertFalse(state.isConnected)
        XCTAssertFalse(state.shouldTransmit)
        XCTAssertTrue(state.activeTriggers.isEmpty)

        // Pressing while disconnected is ignored
        state.pressTrigger(.hotkey)
        XCTAssertFalse(state.shouldTransmit)
        XCTAssertTrue(state.activeTriggers.isEmpty)

        // Reconnecting does not auto-transmit in PTT mode
        state.handleConnected()
        XCTAssertTrue(state.isConnected)
        XCTAssertFalse(state.shouldTransmit)
    }

    func testPTTFocusLossReleasesAllTriggersWithoutMutingVAD() {
        var ptt = MumboPTTState(
            transmitMode: .ptt,
            isMuted: true,
            isDeafened: false,
            isConnected: true
        )
        ptt.pressTrigger(.hotkey)
        ptt.pressTrigger(.floatingButton)
        XCTAssertTrue(ptt.shouldTransmit)

        ptt.handleFocusLost()
        XCTAssertFalse(ptt.shouldTransmit)
        XCTAssertTrue(ptt.activeTriggers.isEmpty)
        XCTAssertTrue(ptt.isMuted)

        var vad = MumboPTTState(
            transmitMode: .vad,
            isMuted: false,
            isDeafened: false,
            isConnected: true
        )
        XCTAssertTrue(vad.shouldTransmit)
        vad.handleFocusLost()
        XCTAssertTrue(vad.shouldTransmit)
        XCTAssertFalse(vad.isMuted)
    }

    func testSwitchingTransmitModeFromVADToPTTMutesUntilPressed() {
        var state = MumboPTTState(
            transmitMode: .vad,
            isMuted: false,
            isDeafened: false,
            isConnected: true
        )
        XCTAssertTrue(state.shouldTransmit)

        // Triggers are ignored in VAD mode
        state.pressTrigger(.hotkey)
        XCTAssertTrue(state.activeTriggers.isEmpty)

        // Switching VAD -> PTT mutes immediately until pressed
        state.setTransmitMode(.ptt)
        XCTAssertEqual(state.transmitMode, .ptt)
        XCTAssertTrue(state.isMuted)
        XCTAssertFalse(state.shouldTransmit)
        XCTAssertTrue(state.activeTriggers.isEmpty)

        // Pressing PTT opens transmission
        state.pressTrigger(.hotkey)
        XCTAssertTrue(state.shouldTransmit)

        // Switching PTT -> VAD clears active PTT triggers
        state.setTransmitMode(.vad)
        XCTAssertEqual(state.transmitMode, .vad)
        XCTAssertTrue(state.activeTriggers.isEmpty)
    }

    // MARK: - MumboHotkeyConflictValidator

    func testHotkeyValidatorAcceptsDistinctValidPTTOptions() {
        let bindings: [MumboHotkeyAction: Int] = [
            .pushToTalk: MumboPTTHotkeyOption.space.rawValue,
            .toggleMute: MumboPTTHotkeyOption.leftOption.rawValue,
            .toggleDeafen: MumboPTTHotkeyOption.rightOption.rawValue
        ]
        let allowed = Set(MumboPTTHotkeyOption.allCases.map(\.rawValue))

        XCTAssertTrue(MumboHotkeyConflictValidator.validate(bindings).isEmpty)
        XCTAssertTrue(MumboHotkeyConflictValidator.validate(bindings, allowedKeyCodes: allowed).isEmpty)
    }

    func testHotkeyValidatorFlagsDuplicatesNegativeAndUnmappedCodes() {
        let bindings: [MumboHotkeyAction: Int] = [
            .pushToTalk: MumboPTTHotkeyOption.space.rawValue,
            .toggleMute: MumboPTTHotkeyOption.space.rawValue,
            .toggleDeafen: -1
        ]
        let conflicts = MumboHotkeyConflictValidator.validate(bindings)
        XCTAssertEqual(conflicts, [
            .invalidKeyCode(action: .toggleDeafen, keyCode: -1),
            .duplicateKeyCode(
                keyCode: MumboPTTHotkeyOption.space.rawValue,
                actions: [.pushToTalk, .toggleMute]
            )
        ])

        let overflowConflict = MumboHotkeyConflictValidator.validate([
            .pushToTalk: Int(UInt16.max) + 1
        ])
        XCTAssertEqual(overflowConflict, [
            .invalidKeyCode(action: .pushToTalk, keyCode: Int(UInt16.max) + 1)
        ])

        let allowed = Set(MumboPTTHotkeyOption.allCases.map(\.rawValue))
        let unmappedConflicts = MumboHotkeyConflictValidator.validate(
            [.pushToTalk: 999],
            allowedKeyCodes: allowed
        )
        XCTAssertEqual(unmappedConflicts, [
            .unmappedKeyCode(action: .pushToTalk, keyCode: 999)
        ])
    }

    // MARK: - Generalized PTT Binding Serialization & Matching

    func testPTTBindingSerializationNormalizationAndLegacyMigration() throws {
        let keyChord = MumboPTTBinding(kind: .key, code: 9, modifiers: [.control, .shift])
        let encodedKey = try JSONEncoder().encode(keyChord)
        let decodedKey = try JSONDecoder().decode(MumboPTTBinding.self, from: encodedKey)
        XCTAssertEqual(decodedKey, keyChord)
        XCTAssertEqual(decodedKey.displayName, "⌃⇧V")
        XCTAssertTrue(decodedKey.isValid)

        let modifier = MumboPTTBinding(kind: .modifier, code: 56, modifiers: [.shift, .command])
        XCTAssertEqual(modifier.modifiers, [], "Standalone modifier bindings must strip chord modifiers")
        XCTAssertEqual(modifier.displayName, "Left Shift")
        let decodedMod = try JSONDecoder().decode(MumboPTTBinding.self, from: JSONEncoder().encode(modifier))
        XCTAssertEqual(decodedMod, modifier)

        let mouse = MumboPTTBinding(kind: .mouseButton, code: 3, modifiers: [])
        let decodedMouse = try JSONDecoder().decode(MumboPTTBinding.self, from: JSONEncoder().encode(mouse))
        XCTAssertEqual(decodedMouse, mouse)
        XCTAssertEqual(decodedMouse.displayName, "Mouse 4 (Back)")
        XCTAssertTrue(decodedMouse.isValid)

        // Unknown modifier bits are masked off safely
        let dirtyJSON = Data(#"{"kind":"key","code":49,"modifiers":4294967295}"#.utf8)
        let sanitized = try JSONDecoder().decode(MumboPTTBinding.self, from: dirtyJSON)
        XCTAssertEqual(sanitized.modifiers, .allSupported)

        // Invalid bindings
        XCTAssertFalse(MumboPTTBinding(kind: .key, code: -1).isValid)
        XCTAssertFalse(MumboPTTBinding(kind: .key, code: Int(UInt16.max) + 1).isValid)
        XCTAssertFalse(MumboPTTBinding(kind: .mouseButton, code: 0).isValid)
        XCTAssertFalse(MumboPTTBinding(kind: .mouseButton, code: 1).isValid)
        XCTAssertFalse(MumboPTTBinding(kind: .mouseButton, code: 32).isValid)

        // Legacy key code migration distinguishes modifier keys from regular keys
        XCTAssertEqual(
            MumboPTTBinding.fromLegacyKeyCode(MumboPTTHotkeyOption.rightCommand.rawValue),
            MumboPTTBinding(kind: .modifier, code: MumboPTTHotkeyOption.rightCommand.rawValue)
        )
        XCTAssertEqual(
            MumboPTTBinding.fromLegacyKeyCode(MumboPTTHotkeyOption.space.rawValue),
            MumboPTTBinding(kind: .key, code: MumboPTTHotkeyOption.space.rawValue)
        )
    }

    func testPTTBindingMatchesPressAndReleasePreventsStuckModifierChord() {
        let chord = MumboPTTBinding(kind: .key, code: 9, modifiers: [.control, .shift])
        XCTAssertFalse(chord.matchesPress(.keyDown(code: 9, modifiers: [.control])))
        XCTAssertFalse(chord.matchesPress(.keyDown(code: 9, modifiers: [.control, .shift], isAutoRepeat: true)))
        XCTAssertTrue(chord.matchesPress(.keyDown(code: 9, modifiers: [.control, .shift])))
        XCTAssertTrue(chord.matchesPress(.keyDown(code: 9, modifiers: [.control, .shift, .option])))
        // Release matches keyUp regardless of whether modifiers were released first
        XCTAssertTrue(chord.matchesRelease(.keyUp(code: 9)))
        XCTAssertFalse(chord.matchesRelease(.keyUp(code: 10)))

        let mod = MumboPTTBinding(kind: .modifier, code: 58)
        XCTAssertTrue(mod.matchesPress(.modifierChanged(code: 58, isDown: true, modifiers: [.option])))
        XCTAssertFalse(mod.matchesPress(.modifierChanged(code: 58, isDown: false, modifiers: [])))
        XCTAssertFalse(mod.matchesPress(.modifierChanged(code: 61, isDown: true, modifiers: [.option])))
        XCTAssertTrue(mod.matchesRelease(.modifierChanged(code: 58, isDown: false, modifiers: [])))

        let mouse = MumboPTTBinding(kind: .mouseButton, code: 4)
        XCTAssertTrue(mouse.matchesPress(.mouseDown(button: 4, modifiers: [])))
        XCTAssertFalse(mouse.matchesPress(.mouseDown(button: 3, modifiers: [])))
        XCTAssertTrue(mouse.matchesRelease(.mouseUp(button: 4)))
    }

    @MainActor
    func testPreferencesStorePTTBindingPersistenceMigrationAndSync() {
        let suiteName = "com.mumbo.ptt.binding.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Legacy key-only migration
        defaults.set(MumboPTTHotkeyOption.leftOption.rawValue, forKey: "mumbo.prefs.pttHotkeyCode")
        let migrated = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(migrated.pttBinding, MumboPTTBinding(kind: .modifier, code: MumboPTTHotkeyOption.leftOption.rawValue))

        // Persist generalized chord and verify legacy hotkey code stays synced
        let chord = MumboPTTBinding(kind: .key, code: 9, modifiers: [.control, .shift])
        migrated.pttBinding = chord
        XCTAssertEqual(migrated.pttHotkeyCode, 9)
        let reloadedChord = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloadedChord.pttBinding, chord)
        XCTAssertEqual(reloadedChord.pttHotkeyCode, 9)

        // Persist mouse side button without overwriting last keyboard code
        let mouse = MumboPTTBinding(kind: .mouseButton, code: 4)
        reloadedChord.pttBinding = mouse
        XCTAssertEqual(reloadedChord.pttHotkeyCode, 9)
        let reloadedMouse = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloadedMouse.pttBinding, mouse)
        XCTAssertEqual(reloadedMouse.pttHotkeyCode, 9)

        // Invalid binding normalizes back to default Space
        reloadedMouse.pttBinding = MumboPTTBinding(kind: .mouseButton, code: 0)
        XCTAssertEqual(reloadedMouse.pttBinding, .defaultSpace)

        // Corrupt JSON falls back gracefully to legacy hotkey code
        defaults.set(Data("{invalid".utf8), forKey: "mumbo.prefs.pttBinding.v1")
        defaults.set(MumboPTTHotkeyOption.tab.rawValue, forKey: "mumbo.prefs.pttHotkeyCode")
        let recovered = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(recovered.pttBinding, MumboPTTBinding(kind: .key, code: MumboPTTHotkeyOption.tab.rawValue))
    }

    // MARK: - Stuck-Key Failsafe & Generalized Conflict Validator

    func testStuckKeyFailsafeReleasesAllTriggersForEveryReason() {
        for reason in MumboPTTStuckKeyReason.allCases {
            var ptt = MumboPTTState(
                transmitMode: .ptt,
                isMuted: true,
                isDeafened: false,
                isConnected: true
            )
            ptt.pressTrigger(.hotkey)
            ptt.pressTrigger(.floatingButton)
            XCTAssertTrue(ptt.shouldTransmit, "Setup failed for \(reason)")

            ptt.triggerStuckKeyFailsafe(reason: reason)
            XCTAssertFalse(ptt.shouldTransmit, "PTT should stop for \(reason)")
            XCTAssertTrue(ptt.activeTriggers.isEmpty, "Triggers should clear for \(reason)")
            XCTAssertTrue(ptt.isMuted, "PTT should mute for \(reason)")
            XCTAssertEqual(ptt.isConnected, reason != .disconnected)
        }

        // VAD manual mute state is preserved for non-disconnect failsafes
        var vad = MumboPTTState(
            transmitMode: .vad,
            isMuted: false,
            isDeafened: false,
            isConnected: true
        )
        vad.triggerStuckKeyFailsafe(reason: .tapTimeout)
        XCTAssertTrue(vad.shouldTransmit)
        vad.triggerStuckKeyFailsafe(reason: .systemSleep)
        XCTAssertTrue(vad.shouldTransmit)
    }

    func testGeneralizedHotkeyValidatorFlagsDuplicatesInvalidAndReservedShortcuts() {
        let valid: [MumboHotkeyAction: MumboPTTBinding] = [
            .pushToTalk: MumboPTTBinding(kind: .mouseButton, code: 3),
            .toggleMute: MumboPTTBinding(kind: .key, code: 9, modifiers: [.control, .shift]),
            .toggleDeafen: MumboPTTBinding(kind: .modifier, code: 61)
        ]
        XCTAssertTrue(MumboHotkeyConflictValidator.validateBindings(valid).isEmpty)

        // Primary mouse button rejected by default
        let primaryMouse = MumboHotkeyConflictValidator.validatePTTBinding(
            MumboPTTBinding(kind: .mouseButton, code: 0)
        )
        XCTAssertEqual(primaryMouse, [
            .invalidBinding(action: .pushToTalk, binding: MumboPTTBinding(kind: .mouseButton, code: 0))
        ])

        // Reserved system shortcut (⌘Q)
        let cmdQ = MumboPTTBinding(kind: .key, code: 12, modifiers: [.command])
        let reserved = MumboHotkeyConflictValidator.validatePTTBinding(cmdQ)
        XCTAssertEqual(reserved.count, 1)
        if case let .reservedSystemBinding(action, binding, _) = reserved[0] {
            XCTAssertEqual(action, .pushToTalk)
            XCTAssertEqual(binding, cmdQ)
        } else {
            XCTFail("Expected reservedSystemBinding, got \(reserved)")
        }

        // Duplicate binding across actions
        let shared = MumboPTTBinding(kind: .mouseButton, code: 4)
        let duplicates = MumboHotkeyConflictValidator.validateBindings([
            .pushToTalk: shared,
            .toggleMute: shared
        ])
        XCTAssertEqual(duplicates, [
            .duplicateBinding(binding: shared, actions: [.pushToTalk, .toggleMute])
        ])
    }

    // MARK: - Key Recorder State Machine & Event Router

    func testKeyRecorderStateMachineHandlesKeysModifiersMouseCancelAndConflicts() {
        var recorder = MumboPTTKeyRecorderState()
        XCTAssertEqual(recorder.phase, .idle)

        // Events while idle are ignored
        XCTAssertNil(recorder.handleEvent(.keyDown(code: 9, modifiers: [])))

        // Record regular key chord (⌃⇧V)
        recorder.startRecording()
        XCTAssertEqual(recorder.phase, .recording)
        XCTAssertNil(recorder.handleEvent(.keyDown(code: 9, modifiers: [], isAutoRepeat: true)))
        XCTAssertEqual(recorder.phase, .recording)
        let chord = recorder.handleEvent(.keyDown(code: 9, modifiers: [.control, .shift]))
        XCTAssertEqual(chord, MumboPTTBinding(kind: .key, code: 9, modifiers: [.control, .shift]))
        XCTAssertEqual(recorder.phase, .idle)

        // Record standalone modifier tap (Left Shift)
        recorder.startRecording()
        XCTAssertNil(recorder.handleEvent(.modifierChanged(code: 56, isDown: true, modifiers: [.shift])))
        XCTAssertEqual(recorder.pendingModifierCode, 56)
        let mod = recorder.handleEvent(.modifierChanged(code: 56, isDown: false, modifiers: []))
        XCTAssertEqual(mod, MumboPTTBinding(kind: .modifier, code: 56))
        XCTAssertEqual(recorder.phase, .idle)

        // Modifier held + key pressed commits chord, not standalone modifier
        recorder.startRecording()
        XCTAssertNil(recorder.handleEvent(.modifierChanged(code: 59, isDown: true, modifiers: [.control])))
        let modChord = recorder.handleEvent(.keyDown(code: 49, modifiers: [.control]))
        XCTAssertEqual(modChord, MumboPTTBinding(kind: .key, code: 49, modifiers: [.control]))
        XCTAssertEqual(recorder.phase, .idle)

        // Mouse side button commits cleanly; primary mouse button stays recording with error
        recorder.startRecording()
        XCTAssertNil(recorder.handleEvent(.mouseDown(button: 0, modifiers: [])))
        XCTAssertEqual(recorder.phase, .recording)
        XCTAssertNotNil(recorder.lastError)
        let mouse = recorder.handleEvent(.mouseDown(button: 3, modifiers: []))
        XCTAssertEqual(mouse, MumboPTTBinding(kind: .mouseButton, code: 3))
        XCTAssertNil(recorder.lastError)
        XCTAssertEqual(recorder.phase, .idle)

        // Reserved system shortcut rejected and stays in recording phase
        recorder.startRecording()
        XCTAssertNil(recorder.handleEvent(.keyDown(code: 12, modifiers: [.command])))
        XCTAssertEqual(recorder.phase, .recording)
        XCTAssertEqual(recorder.lastValidationConflicts.count, 1)

        // Duplicate binding against existing action rejected
        let existing: [MumboHotkeyAction: MumboPTTBinding] = [
            .toggleMute: MumboPTTBinding(kind: .mouseButton, code: 4)
        ]
        XCTAssertNil(recorder.handleEvent(.mouseDown(button: 4, modifiers: []), existingBindings: existing))
        XCTAssertEqual(recorder.phase, .recording)

        // Escape cancels recording
        XCTAssertNil(recorder.handleEvent(.keyDown(code: MumboPTTKeyRecorderState.escapeKeyCode, modifiers: [])))
        XCTAssertEqual(recorder.phase, .idle)
    }

    func testEventRouterHandlesFocusSuppressionAlwaysReleaseAndForceRelease() {
        var router = MumboPTTEventRouter(
            binding: MumboPTTBinding(kind: .key, code: 49),
            isEnabled: true
        )

        // Regular key suppressed while text input is focused
        XCTAssertNil(router.handleEvent(.keyDown(code: 49, modifiers: []), isTextInputFocused: true))
        XCTAssertFalse(router.isPressed)

        // Normal press & auto-repeat ignored
        XCTAssertEqual(router.handleEvent(.keyDown(code: 49, modifiers: [])), true)
        XCTAssertTrue(router.isPressed)
        XCTAssertNil(router.handleEvent(.keyDown(code: 49, modifiers: [], isAutoRepeat: true)))

        // Release always fires even if text input became focused or disabled mid-hold
        router.isEnabled = false
        XCTAssertEqual(router.handleEvent(.keyUp(code: 49), isTextInputFocused: true), false)
        XCTAssertFalse(router.isPressed)

        // Force release emits true only when currently pressed
        router.isEnabled = true
        XCTAssertFalse(router.forceRelease(reason: .tapTimeout))
        XCTAssertEqual(router.handleEvent(.keyDown(code: 49, modifiers: [])), true)
        XCTAssertTrue(router.forceRelease(reason: .systemSleep))
        XCTAssertEqual(router.lastFailsafeReason, .systemSleep)
        XCTAssertFalse(router.isPressed)
        XCTAssertFalse(router.forceRelease(reason: .systemSleep))

        // Mouse side buttons still trigger even when text input is focused
        router.binding = MumboPTTBinding(kind: .mouseButton, code: 3)
        XCTAssertEqual(router.handleEvent(.mouseDown(button: 3, modifiers: []), isTextInputFocused: true), true)
        XCTAssertEqual(router.handleEvent(.mouseUp(button: 3), isTextInputFocused: true), false)
    }

    // MARK: - Continuous Mode, Silence Hold & 0–200% Soft-Limiter

    func testPTTStateContinuousModeSafetyInvariants() {
        var state = MumboPTTState(transmitMode: .continuous, isMuted: false, isDeafened: false, isConnected: false)
        XCTAssertFalse(state.shouldTransmit)

        state.handleConnected()
        XCTAssertTrue(state.shouldTransmit)

        state.setMuted(true)
        XCTAssertFalse(state.shouldTransmit)

        state.setMuted(false)
        XCTAssertTrue(state.shouldTransmit)

        state.setDeafened(true)
        XCTAssertFalse(state.shouldTransmit)
        XCTAssertTrue(state.isMuted)

        state.setDeafened(false)
        XCTAssertFalse(state.shouldTransmit) // preserves mute on undeafen

        // Switching from PTT with active trigger to Continuous clears PTT triggers
        state.setTransmitMode(.ptt)
        state.pressTrigger(.hotkey)
        XCTAssertTrue(state.shouldTransmit)
        state.setTransmitMode(.continuous)
        XCTAssertTrue(state.activeTriggers.isEmpty)
        XCTAssertTrue(state.shouldTransmit)
    }

    func testSilenceHoldBoundsAnd10msSnap() {
        XCTAssertEqual(MumboVADConfiguration.clampSilenceHoldMs(-50), 0)
        XCTAssertEqual(MumboVADConfiguration.clampSilenceHoldMs(0), 0)
        XCTAssertEqual(MumboVADConfiguration.clampSilenceHoldMs(125), 125)
        XCTAssertEqual(MumboVADConfiguration.clampSilenceHoldMs(300), 300)
        XCTAssertEqual(MumboVADConfiguration.clampSilenceHoldMs(900), 300)

        XCTAssertEqual(MumboVADConfiguration.snapSilenceHoldMs(-10), 0)
        XCTAssertEqual(MumboVADConfiguration.snapSilenceHoldMs(4), 0)
        XCTAssertEqual(MumboVADConfiguration.snapSilenceHoldMs(5), 10)
        XCTAssertEqual(MumboVADConfiguration.snapSilenceHoldMs(104), 100)
        XCTAssertEqual(MumboVADConfiguration.snapSilenceHoldMs(296), 300)
        XCTAssertEqual(MumboVADConfiguration.snapSilenceHoldMs(500), 300)
    }

    func testMicGainSoftLimiterBoundsSymmetryAndMonotonicity() {
        // Control-plane sanitization
        XCTAssertEqual(MumboMicGainLimiter.sanitizeGain(-0.5), 0.0)
        XCTAssertEqual(MumboMicGainLimiter.sanitizeGain(0.0), 0.0)
        XCTAssertEqual(MumboMicGainLimiter.sanitizeGain(1.0), 1.0)
        XCTAssertEqual(MumboMicGainLimiter.sanitizeGain(2.0), 2.0)
        XCTAssertEqual(MumboMicGainLimiter.sanitizeGain(5.0), 2.0)
        XCTAssertEqual(MumboMicGainLimiter.sanitizeGain(.nan), 1.0)
        XCTAssertEqual(MumboMicGainLimiter.sanitizeGain(.infinity), 2.0)
        XCTAssertEqual(MumboMicGainLimiter.sanitizeGain(-.infinity), 0.0)

        XCTAssertEqual(MumboMicGainLimiter.sanitizePercent(-20), 0.0)
        XCTAssertEqual(MumboMicGainLimiter.sanitizePercent(250), 200.0)
        XCTAssertEqual(MumboMicGainLimiter.sanitizePercent(.nan), 100.0)

        // Non-finite samples and gains fail safe to 0.0 on the real-time path
        XCTAssertEqual(MumboMicGainLimiter.apply(normalizedSample: .nan, gain: 1.5), 0.0)
        XCTAssertEqual(MumboMicGainLimiter.apply(normalizedSample: .infinity, gain: 1.5), 0.0)
        XCTAssertEqual(MumboMicGainLimiter.apply(normalizedSample: -.infinity, gain: 1.5), 0.0)
        XCTAssertEqual(MumboMicGainLimiter.apply(normalizedSample: 0.5, gain: .nan), 0.0)
        XCTAssertEqual(MumboMicGainLimiter.apply(normalizedSample: 0.5, gain: .infinity), 0.0)

        // 0% gain produces silence
        XCTAssertEqual(MumboMicGainLimiter.apply(normalizedSample: 0.8, gain: 0.0), 0.0)

        // Linear pass-through within knee (<= 0.9)
        XCTAssertEqual(MumboMicGainLimiter.apply(normalizedSample: 0.3, gain: 2.0), 0.6, accuracy: 1e-6)
        XCTAssertEqual(MumboMicGainLimiter.apply(normalizedSample: 0.9, gain: 1.0), 0.9, accuracy: 1e-6)
        XCTAssertEqual(MumboMicGainLimiter.apply(normalizedSample: -0.9, gain: 1.0), -0.9, accuracy: 1e-6)

        // Smooth soft limiting above knee at 200% gain: strictly bounded in [-1, 1], monotonic, odd-symmetric
        var previous: Float = -1.0
        for step in -200...200 {
            let sample = Float(step) / 100.0 // -2.0 ... +2.0
            let out = MumboMicGainLimiter.apply(normalizedSample: sample, gain: 2.0)
            let neg = MumboMicGainLimiter.apply(normalizedSample: -sample, gain: 2.0)
            XCTAssertTrue(out.isFinite)
            XCTAssertGreaterThanOrEqual(out, -1.0)
            XCTAssertLessThanOrEqual(out, 1.0)
            XCTAssertGreaterThanOrEqual(out, previous)
            XCTAssertEqual(out, -neg, accuracy: 1e-6)
            previous = out
        }

        // Extreme finite input never produces NaN/Inf or exceeds 1.0
        let huge = MumboMicGainLimiter.apply(normalizedSample: Float.greatestFiniteMagnitude, gain: 2.0)
        XCTAssertTrue(huge.isFinite)
        XCTAssertLessThanOrEqual(huge, 1.0)
    }
}
