import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

@MainActor
final class VoiceEnhancementUITests: XCTestCase {
    func testTierStatusBadgesReflectModelsVoiceprintHiResAndDegradation() {
        XCTAssertEqual(
            VoiceEnhancementUIFormatting.tierBadge(
                for: .standard,
                isBypassedForHiRes: false,
                hasRequiredModels: false,
                hasLocalVoiceprint: false
            ),
            .builtin
        )

        XCTAssertEqual(
            VoiceEnhancementUIFormatting.tierBadge(
                for: .studioAI,
                isBypassedForHiRes: false,
                hasRequiredModels: false,
                hasLocalVoiceprint: false
            ),
            .notDownloaded
        )

        XCTAssertEqual(
            VoiceEnhancementUIFormatting.tierBadge(
                for: .voiceLockBVC,
                isBypassedForHiRes: false,
                hasRequiredModels: true,
                hasLocalVoiceprint: false
            ),
            .voiceprintRequired
        )

        XCTAssertEqual(
            VoiceEnhancementUIFormatting.tierBadge(
                for: .voiceLockBVC,
                isBypassedForHiRes: false,
                hasRequiredModels: true,
                hasLocalVoiceprint: true
            ),
            .ready
        )

        XCTAssertEqual(
            VoiceEnhancementUIFormatting.tierBadge(
                for: .voiceIsolationProTSE,
                isBypassedForHiRes: true,
                hasRequiredModels: true,
                hasLocalVoiceprint: true
            ),
            .bypassedHiRes
        )

        let degraded = VoiceEnhancementRuntimeState(
            configuredTier: .studioAI,
            activeTier: .standard,
            fallbackReason: .rtfBudgetExceeded,
            rtfEstimate: 0.72,
            isBypassedForHiRes: false,
            activeFallbackTier: .standard
        )
        XCTAssertEqual(
            VoiceEnhancementUIFormatting.tierBadge(
                for: .studioAI,
                isBypassedForHiRes: false,
                hasRequiredModels: true,
                hasLocalVoiceprint: false,
                runtimeState: degraded
            ),
            .degradedFallback
        )
    }

    func testVoiceprintEnrollmentStateMachine5To10SecondsAndCancelWipesRAM() {
        let controller = VoiceprintEnrollmentController()
        let vpStore = MumboInMemoryVoiceprintStore()

        XCTAssertEqual(controller.phase, .intro)
        controller.startRecording()
        XCTAssertEqual(controller.phase, .recording)

        // Silence does not advance accumulatedSpeechSeconds.
        for _ in 0..<20 {
            XCTAssertFalse(controller.ingestSample(normalizedLevel: 0.01, deltaSeconds: 0.1))
        }
        XCTAssertEqual(controller.accumulatedSpeechSeconds, 0.0, accuracy: 1e-6)
        XCTAssertFalse(controller.canCompleteEarly)

        // High ambient noise shows SNR warning and pauses accumulation.
        XCTAssertFalse(controller.ingestSample(normalizedLevel: 0.4, deltaSeconds: 0.5, ambientNoiseFloor: 0.45))
        XCTAssertNotNil(controller.snrWarningMessage)
        XCTAssertEqual(controller.accumulatedSpeechSeconds, 0.0, accuracy: 1e-6)

        // Accumulate 5.0 seconds of clean speech -> eligible to finish early.
        for _ in 0..<50 {
            XCTAssertFalse(controller.ingestSample(normalizedLevel: 0.35, deltaSeconds: 0.1, ambientNoiseFloor: 0.05))
        }
        XCTAssertNil(controller.snrWarningMessage)
        XCTAssertTrue(controller.canCompleteEarly)
        XCTAssertTrue(controller.hasBufferedSamples)
        XCTAssertEqual(controller.accumulatedSpeechSeconds, 5.0, accuracy: 1e-4)

        // Completing saves voiceprint locally and immediately wipes transient RAM buffer.
        let saved = controller.completeEnrollment(using: vpStore)
        XCTAssertNotNil(saved)
        XCTAssertTrue(vpStore.hasPrimaryVoiceprint())
        XCTAssertFalse(controller.hasBufferedSamples)
        if case .completed = controller.phase {
            // Expected
        } else {
            XCTFail("Expected .completed phase, got \(controller.phase)")
        }

        // Start again and verify 10.0s auto-completion signal + cancel wipes RAM buffer.
        controller.startRecording()
        var reachedMax = false
        for _ in 0..<100 {
            if controller.ingestSample(normalizedLevel: 0.4, deltaSeconds: 0.1) {
                reachedMax = true
                break
            }
        }
        XCTAssertTrue(reachedMax)
        XCTAssertEqual(controller.accumulatedSpeechSeconds, 10.0, accuracy: 1e-4)

        controller.cancel()
        XCTAssertEqual(controller.phase, .intro)
        XCTAssertFalse(controller.hasBufferedSamples)
        XCTAssertEqual(controller.accumulatedSpeechSeconds, 0.0, accuracy: 1e-6)
    }

    func testEnrollmentSheetAndSettingsSectionWireAudioLeaseCleanly() throws {
        let suiteName = "com.mumbo.ui-voice-ai.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            preferences: prefs
        )
        let vpStore = MumboInMemoryVoiceprintStore()

        // Simulate handoff from .inputSettings to voiceprint enrollment sheet and verify clean release.
        try store.acquireAudioLease(.inputSettings)
        let token = store.beginVADOnboardingHandoff()
        store.releaseAudioLease(.inputSettings)
        try store.enterVADOnboarding(preserveToken: token)
        XCTAssertEqual(store.audioSessionCoordinator.currentMode, .localMonitor)

        // Exiting enrollment releases the lease back to .idleAmbient.
        store.exitVADOnboarding(unconsumedToken: nil)
        XCTAssertEqual(store.audioSessionCoordinator.currentMode, .idleAmbient)

        // Verify views instantiate cleanly without runtime traps.
        _ = VoiceEnhancementSettingsSection(
            store: store,
            preferences: prefs,
            voiceprintStore: vpStore
        )
        _ = VoiceprintEnrollmentSheet(
            store: store,
            voiceprintStore: vpStore
        )
    }

    func testAECTelemetryPresentationCoversActiveFallbackHowlingAndBypassStates() {
        let hiResState = VoiceEnhancementRuntimeState(
            configuredTier: .studioAI,
            activeTier: .off,
            fallbackReason: .hiResOrMusicBypass,
            isBypassedForHiRes: true
        )
        let hiResPresentation = VoiceEnhancementUIFormatting.aecTelemetryPresentation(
            for: hiResState,
            isBypassedForHiRes: true
        )
        XCTAssertEqual(hiResPresentation.statusLabel, "AEC Bypassed (Hi-Res)")
        XCTAssertEqual(hiResPresentation.badgeLabel, "Synthetic / Post-APM")
        XCTAssertFalse(hiResPresentation.isWarning)
        XCTAssertFalse(hiResPresentation.isHardwareVerified)

        let activeState = VoiceEnhancementRuntimeState(
            configuredTier: .standard,
            activeTier: .standard,
            fallbackReason: .none,
            aecTelemetry: VoiceEnhancementAECTelemetry(
                erleDB: 19.4,
                doubleTalkClipRatio: 0.002,
                howlingDetected: false,
                residualFallbackActive: false,
                farEndReferenceActive: true,
                hardwareDeviceVerified: false
            )
        )
        let activePresentation = VoiceEnhancementUIFormatting.aecTelemetryPresentation(
            for: activeState,
            isBypassedForHiRes: false
        )
        XCTAssertEqual(activePresentation.statusLabel, "Software AEC Active")
        XCTAssertEqual(activePresentation.erleLabel, "ERLE 19.4 dB")
        XCTAssertEqual(activePresentation.badgeLabel, "Synthetic / Post-APM")
        XCTAssertFalse(activePresentation.isWarning)

        let fallbackState = VoiceEnhancementRuntimeState(
            configuredTier: .standard,
            activeTier: .standard,
            fallbackReason: .residualEchoFallback,
            aecTelemetry: VoiceEnhancementAECTelemetry(
                erleDB: 21.8,
                doubleTalkClipRatio: 0.004,
                howlingDetected: false,
                residualFallbackActive: true,
                farEndReferenceActive: true,
                hardwareDeviceVerified: false
            )
        )
        let fallbackPresentation = VoiceEnhancementUIFormatting.aecTelemetryPresentation(
            for: fallbackState,
            isBypassedForHiRes: false
        )
        XCTAssertEqual(fallbackPresentation.statusLabel, "Residual Fallback Active")
        XCTAssertEqual(fallbackPresentation.erleLabel, "ERLE 21.8 dB")
        XCTAssertEqual(fallbackPresentation.badgeLabel, "Synthetic / Post-APM")
        XCTAssertTrue(fallbackPresentation.isWarning)

        let howlingState = VoiceEnhancementRuntimeState(
            configuredTier: .standard,
            activeTier: .standard,
            fallbackReason: .residualEchoFallback,
            aecTelemetry: VoiceEnhancementAECTelemetry(
                erleDB: 4.2,
                doubleTalkClipRatio: 0.02,
                howlingDetected: true,
                residualFallbackActive: true,
                farEndReferenceActive: true,
                hardwareDeviceVerified: false
            )
        )
        let howlingPresentation = VoiceEnhancementUIFormatting.aecTelemetryPresentation(
            for: howlingState,
            isBypassedForHiRes: false
        )
        XCTAssertEqual(howlingPresentation.statusLabel, "Howling Detected")
        XCTAssertTrue(howlingPresentation.isWarning)
        XCTAssertFalse(howlingPresentation.isHardwareVerified)

        let verifiedState = VoiceEnhancementRuntimeState(
            configuredTier: .standard,
            activeTier: .standard,
            fallbackReason: .none,
            aecTelemetry: VoiceEnhancementAECTelemetry(
                erleDB: 24.0,
                doubleTalkClipRatio: 0.001,
                howlingDetected: false,
                residualFallbackActive: false,
                farEndReferenceActive: true,
                hardwareDeviceVerified: true
            )
        )
        let verifiedPresentation = VoiceEnhancementUIFormatting.aecTelemetryPresentation(
            for: verifiedState,
            isBypassedForHiRes: false
        )
        XCTAssertEqual(verifiedPresentation.badgeLabel, "Hardware Verified")
        XCTAssertTrue(verifiedPresentation.isHardwareVerified)
    }
}
