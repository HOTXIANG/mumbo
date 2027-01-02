import Foundation
import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

@MainActor
final class AudioMixUITests: XCTestCase {
    // MARK: - Picker Disabled Matrix (E2EE x Server Capability x Mixer Health)

    func testDownlinkAudioPickerDisabledMatrix() {
        let healthyMixed = MumboAudioMixStatus(
            mode: .mixed,
            reason: .default,
            mixedTrackCount: 1,
            splitCount: 0,
            directTrackCount: 0,
            isMixerHealthy: true,
            serverSupportsAudioMix: true
        )
        let e2eeStatus = MumboAudioMixStatus(
            mode: .direct,
            reason: .e2ee,
            mixedTrackCount: 0,
            splitCount: 0,
            directTrackCount: 3,
            isMixerHealthy: false,
            serverSupportsAudioMix: true,
            isE2EEChannel: true
        )
        let unavailableStatus = MumboAudioMixStatus(
            mode: .direct,
            reason: .mixerUnavailable,
            mixedTrackCount: 0,
            splitCount: 0,
            directTrackCount: 2,
            isMixerHealthy: false,
            serverSupportsAudioMix: true
        )
        let clientOverrideStatus = MumboAudioMixStatus(
            mode: .direct,
            reason: .clientOverride,
            mixedTrackCount: 0,
            splitCount: 0,
            directTrackCount: 4,
            isMixerHealthy: true,
            serverSupportsAudioMix: true
        )

        // 1. E2EE channel -> disabled with E2EE footnote
        let s1 = MumboDownlinkAudioPickerState.resolve(
            preferredMode: .mixed,
            status: e2eeStatus,
            isConnectedToServer: true,
            isInVoiceChannel: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: true
        )
        XCTAssertTrue(s1.isDisabled)
        XCTAssertEqual(s1.disabledReason, .e2ee)
        XCTAssertEqual(s1.effectiveSelectedMode, .direct)

        // 2. Legacy server without server_audio_mix -> disabled
        let s2 = MumboDownlinkAudioPickerState.resolve(
            preferredMode: .mixed,
            status: .defaultDirect,
            isConnectedToServer: true,
            isInVoiceChannel: false,
            serverSupportsAudioMix: false,
            isE2EEChannel: false
        )
        XCTAssertTrue(s2.isDisabled)
        XCTAssertEqual(s2.disabledReason, .serverUnsupported)
        XCTAssertEqual(s2.effectiveSelectedMode, .direct)

        // 3. Mixer unavailable while in voice channel -> disabled
        let s3 = MumboDownlinkAudioPickerState.resolve(
            preferredMode: .mixed,
            status: unavailableStatus,
            isConnectedToServer: true,
            isInVoiceChannel: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: false
        )
        XCTAssertTrue(s3.isDisabled)
        XCTAssertEqual(s3.disabledReason, .mixerUnavailable)

        // 4. Healthy non-E2EE mixed channel -> enabled
        let s4 = MumboDownlinkAudioPickerState.resolve(
            preferredMode: .mixed,
            status: healthyMixed,
            isConnectedToServer: true,
            isInVoiceChannel: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: false
        )
        XCTAssertFalse(s4.isDisabled)
        XCTAssertNil(s4.disabledReason)
        XCTAssertEqual(s4.effectiveSelectedMode, .mixed)

        // 5. Healthy non-E2EE channel with client_override Direct Per-User -> enabled (live hot-switch!)
        let s5 = MumboDownlinkAudioPickerState.resolve(
            preferredMode: .direct,
            status: clientOverrideStatus,
            isConnectedToServer: true,
            isInVoiceChannel: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: false
        )
        XCTAssertFalse(s5.isDisabled)
        XCTAssertNil(s5.disabledReason)
        XCTAssertEqual(s5.effectiveSelectedMode, .direct)
    }

    // MARK: - Per-User Control State (Mixed, Non-E2EE Direct Client Override, Disabled)

    func testPerUserControlStatesCoverMixedDirectOverrideAndDisabled() {
        let mixedStatus = MumboAudioMixStatus(
            mode: .mixed,
            reason: .default,
            mixedTrackCount: 1,
            splitCount: 1,
            directTrackCount: 0,
            splitIdentities: ["bob"],
            pendingSplitIdentities: [],
            failedSplitIdentities: [:],
            isMixerHealthy: true,
            serverSupportsAudioMix: true
        )

        // Non-split user in Mixed mode -> Server Mix badge + "Split Track"
        let carolMixed = MumboPerUserAudioMixControlState.resolve(
            participantID: "carol",
            status: mixedStatus,
            userPreferredMode: .mixed,
            isConnectedToServer: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: false,
            isManuallySplit: false,
            hasEnabledPlugins: false
        )
        XCTAssertEqual(carolMixed.badgeKind, .serverMix)
        XCTAssertEqual(carolMixed.badgeKind.accessibilityValue, "Server mix")
        XCTAssertEqual(carolMixed.toggleButtonTitleKey, "Split Track")
        XCTAssertFalse(carolMixed.isToggleDisabled)
        XCTAssertFalse(carolMixed.showsQuickSwitchToMixed)

        // Manually split user in Mixed mode -> Split Track · Local FX badge + "Return to Server Mix"
        let bobSplit = MumboPerUserAudioMixControlState.resolve(
            participantID: "bob",
            status: mixedStatus,
            userPreferredMode: .mixed,
            isConnectedToServer: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: false,
            isManuallySplit: true,
            hasEnabledPlugins: false
        )
        XCTAssertEqual(bobSplit.badgeKind, .splitTrackLocalFX)
        XCTAssertEqual(bobSplit.badgeKind.accessibilityValue, "Split track, local effects")
        XCTAssertEqual(bobSplit.toggleButtonTitleKey, "Return to Server Mix")
        XCTAssertEqual(bobSplit.toggleButtonSymbolName, MumboAudioMixStyle.serverMixSymbol)
        XCTAssertFalse(bobSplit.toggleActionSetsManualSplitTo)
        XCTAssertFalse(bobSplit.isToggleDisabled)

        // Auto-FX split user (hasEnabledPlugins && !isManuallySplit) -> disabled "Return to Server Mix" MUST use serverMixSymbol ("waveform")
        let bobAutoFX = MumboPerUserAudioMixControlState.resolve(
            participantID: "bob",
            status: mixedStatus,
            userPreferredMode: .mixed,
            isConnectedToServer: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: false,
            isManuallySplit: false,
            hasEnabledPlugins: true
        )
        XCTAssertEqual(bobAutoFX.badgeKind, .splitTrackLocalFX)
        XCTAssertEqual(bobAutoFX.toggleButtonTitleKey, "Return to Server Mix")
        XCTAssertEqual(bobAutoFX.toggleButtonSymbolName, MumboAudioMixStyle.serverMixSymbol)
        XCTAssertTrue(bobAutoFX.isToggleDisabled)

        // Single-speaker split failure while manualSplit=true -> badge stays Server Mix and button offers one-click Split Track retry
        let failedSplitStatus = MumboAudioMixStatus(
            mode: .mixed,
            reason: .default,
            mixedTrackCount: 1,
            splitCount: 0,
            directTrackCount: 0,
            splitIdentities: [],
            pendingSplitIdentities: [],
            failedSplitIdentities: ["dave": "Timed out waiting for server mix split acknowledgement."],
            isMixerHealthy: true,
            serverSupportsAudioMix: true
        )
        let daveFailed = MumboPerUserAudioMixControlState.resolve(
            participantID: "dave",
            status: failedSplitStatus,
            userPreferredMode: .mixed,
            isConnectedToServer: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: false,
            isManuallySplit: true,
            hasEnabledPlugins: false
        )
        XCTAssertEqual(daveFailed.badgeKind, .serverMix)
        XCTAssertEqual(daveFailed.toggleButtonTitleKey, "Split Track")
        XCTAssertEqual(daveFailed.toggleButtonSymbolName, MumboAudioMixStyle.splitTrackSymbol)
        XCTAssertTrue(daveFailed.toggleActionSetsManualSplitTo)
        XCTAssertFalse(daveFailed.isToggleDisabled)
        XCTAssertNotNil(daveFailed.scopedErrorMessage)

        // Amendment #4: Non-E2EE mixer-capable channel with Direct Per-User client_override
        // MUST NOT be a dead disabled toggle; keeps persisted choice editable + one-click Switch to Server Mixed!
        let directOverrideStatus = MumboAudioMixStatus(
            mode: .direct,
            reason: .clientOverride,
            mixedTrackCount: 0,
            splitCount: 0,
            directTrackCount: 2,
            isMixerHealthy: true,
            serverSupportsAudioMix: true
        )
        let bobDirectOverride = MumboPerUserAudioMixControlState.resolve(
            participantID: "bob",
            status: directOverrideStatus,
            userPreferredMode: .direct,
            isConnectedToServer: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: false,
            isManuallySplit: false,
            hasEnabledPlugins: false
        )
        XCTAssertFalse(bobDirectOverride.isToggleDisabled)
        XCTAssertTrue(bobDirectOverride.showsQuickSwitchToMixed)
        XCTAssertEqual(
            bobDirectOverride.inlineNoteKey,
            "Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users."
        )
        if case .directClientOverride = bobDirectOverride.interactionMode {
            // Expected
        } else {
            XCTFail("Expected .directClientOverride interaction mode")
        }

        // E2EE channel -> disabled with E2EE tooltip
        let e2eeState = MumboPerUserAudioMixControlState.resolve(
            participantID: "bob",
            status: MumboAudioMixStatus(
                mode: .direct,
                reason: .e2ee,
                mixedTrackCount: 0,
                splitCount: 0,
                directTrackCount: 1,
                isMixerHealthy: false,
                serverSupportsAudioMix: true,
                isE2EEChannel: true
            ),
            userPreferredMode: .mixed,
            isConnectedToServer: true,
            serverSupportsAudioMix: true,
            isE2EEChannel: true,
            isManuallySplit: false,
            hasEnabledPlugins: false
        )
        XCTAssertTrue(e2eeState.isToggleDisabled)
        XCTAssertFalse(e2eeState.showsQuickSwitchToMixed)
        XCTAssertEqual(e2eeState.tooltipKey, MumboDownlinkAudioPickerState.DisabledReason.e2ee.footnoteKey)
    }

    // MARK: - Stats String Formatting

    func testStatsStringFormattingForMixedAndDirectModes() {
        let mixedStatus = MumboAudioMixStatus(
            mode: .mixed,
            reason: .default,
            mixedTrackCount: 1,
            splitCount: 2,
            directTrackCount: 0,
            splitIdentities: ["bob", "carol"],
            isMixerHealthy: true,
            serverSupportsAudioMix: true
        )
        XCTAssertEqual(MumboAudioMixStatsFormatter.primarySummary(for: mixedStatus), "Mixed: 1 track (+2 split)")
        XCTAssertNil(MumboAudioMixStatsFormatter.fallbackReasonLabel(for: mixedStatus))

        let directStatus = MumboAudioMixStatus(
            mode: .direct,
            reason: .e2ee,
            mixedTrackCount: 0,
            splitCount: 0,
            directTrackCount: 5,
            isMixerHealthy: false,
            serverSupportsAudioMix: true,
            isE2EEChannel: true
        )
        XCTAssertEqual(MumboAudioMixStatsFormatter.primarySummary(for: directStatus), "Direct: 5 tracks")
        XCTAssertEqual(MumboAudioMixStatsFormatter.fallbackReasonLabel(for: directStatus), "E2EE")

        let unavailableStatus = MumboAudioMixStatus(
            mode: .direct,
            reason: .mixerUnavailable,
            mixedTrackCount: 0,
            splitCount: 0,
            directTrackCount: 3,
            isMixerHealthy: false,
            serverSupportsAudioMix: true
        )
        XCTAssertEqual(MumboAudioMixStatsFormatter.primarySummary(for: unavailableStatus), "Direct: 3 tracks")
        XCTAssertEqual(MumboAudioMixStatsFormatter.fallbackReasonLabel(for: unavailableStatus), "Mixer Unavailable")

        let overrideStatus = MumboAudioMixStatus(
            mode: .direct,
            reason: .clientOverride,
            mixedTrackCount: 0,
            splitCount: 0,
            directTrackCount: 4,
            isMixerHealthy: true,
            serverSupportsAudioMix: true
        )
        XCTAssertEqual(MumboAudioMixStatsFormatter.fallbackReasonLabel(for: overrideStatus), "Client Override")
    }

    // MARK: - Localization Completeness (`en` and `zh-Hans`) & Design Token Contracts

    func testLocalizableXCStringsContainsAllAudioMixKeysInEnglishAndSimplifiedChinese() throws {
        let xcstringsURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MumboUITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // clients/apple
            .appendingPathComponent("Sources")
            .appendingPathComponent("MumboUI")
            .appendingPathComponent("Resources")
            .appendingPathComponent("Localizable.xcstrings")
        let data = try Data(contentsOf: xcstringsURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(root["strings"] as? [String: [String: Any]])

        for key in MumboAudioMixLocalization.allRequiredKeys {
            let entry = try XCTUnwrap(strings[key], "Missing Localizable.xcstrings key: \(key)")
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: [String: Any]], "Missing localizations for \(key)")
            let enLoc = try XCTUnwrap(localizations["en"], "Missing en localization for \(key)")
            let zhLoc = try XCTUnwrap(localizations["zh-Hans"], "Missing zh-Hans localization for \(key)")

            let enHasValue = (enLoc["stringUnit"] as? [String: Any])?["value"] is String
                || (enLoc["variations"] as? [String: Any])?["plural"] != nil
            let zhHasValue = (zhLoc["stringUnit"] as? [String: Any])?["value"] is String
                || (zhLoc["variations"] as? [String: Any])?["plural"] != nil
            XCTAssertTrue(enHasValue, "Missing en value for \(key)")
            XCTAssertTrue(zhHasValue, "Missing zh-Hans value for \(key)")
        }
    }

    func testAudioMixTokensEnforceScrollPerformanceRedLineAndIOSTouchTargets() {
        XCTAssertFalse(MumboAudioMixStyle.usesPerRowScrollingShader)
        XCTAssertGreaterThanOrEqual(MumboAudioMixStyle.iosMinimumTouchTargetHeight, 44.0)
        XCTAssertEqual(MumboAudioMixStyle.badgeBorderWidth, 0.75)
        XCTAssertGreaterThan(
            MumboAudioMixStyle.splitTrackFillOpacity(for: .dark),
            MumboAudioMixStyle.splitTrackFillOpacity(for: .light)
        )
        XCTAssertEqual(MumboAudioMixStyle.onAccentFillOpacity, 0.22)
        XCTAssertEqual(MumboAudioMixStyle.onAccentStrokeOpacity, 0.42)

        let selectedBadge = MumboAudioMixRouteBadge(
            kind: .splitTrackLocalFX,
            isPending: false,
            isOnAccentBackground: true
        )
        XCTAssertTrue(selectedBadge.isOnAccentBackground)
        XCTAssertEqual(selectedBadge.kind, .splitTrackLocalFX)
    }

    // MARK: - AudioPluginRackManager Remote Plugin Observer

    func testRackManagerNotifiesEnabledRemotePluginIdentitiesAndRespectsBypassAndSafeMode() async throws {
        let suite = "com.mumbo.rack-observer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let rack = AudioPluginRackManager(userDefaults: defaults)
        var observedSets: [Set<String>] = []
        rack.onEnabledRemotePluginIdentitiesChange = { observedSets.append($0) }

        // Fixed track plugins do NOT report remote user identities.
        rack.pluginChainByTrack[MumboTrackKey.input.rawKey] = [
            MumboTrackPlugin(id: "p-in", name: "EQ", subtitle: "Test", identifier: "au:1:2:3", bypassed: false)
        ]
        XCTAssertEqual(rack.enabledRemotePluginIdentities, [])

        // Bypassed remote plugin does NOT trigger split.
        let bobKey = MumboTrackKey.remoteUser(identity: "bob").rawKey
        rack.pluginChainByTrack[bobKey] = [
            MumboTrackPlugin(id: "p-bob-1", name: "De-Esser", subtitle: "Test", identifier: "au:1:2:4", bypassed: true)
        ]
        XCTAssertEqual(rack.enabledRemotePluginIdentities, [])

        // Enabling plugin triggers auto-split identity notification.
        rack.toggleBypass(pluginID: "p-bob-1", on: bobKey)
        XCTAssertEqual(rack.enabledRemotePluginIdentities, ["bob"])
        XCTAssertEqual(observedSets.last, ["bob"])

        // Bypassing plugin removes identity -> auto re-fold.
        rack.toggleBypass(pluginID: "p-bob-1", on: bobKey)
        XCTAssertEqual(rack.enabledRemotePluginIdentities, [])
        XCTAssertEqual(observedSets.last, [])

        // Safe mode suppresses enabled remote plugin identities.
        rack.toggleBypass(pluginID: "p-bob-1", on: bobKey)
        XCTAssertEqual(rack.enabledRemotePluginIdentities, ["bob"])
        await rack.initializeOnStartup(useSafeMode: true)
        XCTAssertEqual(rack.enabledRemotePluginIdentities, [])
    }
}
