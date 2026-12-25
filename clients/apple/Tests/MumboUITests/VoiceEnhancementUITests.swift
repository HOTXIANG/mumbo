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
}
