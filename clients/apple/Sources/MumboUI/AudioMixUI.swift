import MumboCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - Canonical Localization & Design Tokens (Apple-First Benchmark, ADR-0009)

/// Localization helper for downlink audio-mix UI strings.
public enum MumboAudioMixLocalization {
    public static func l10n(_ key: String) -> String {
        NSLocalizedString(
            key,
            tableName: nil,
            bundle: MumboAssets.localizationBundle,
            value: key,
            comment: ""
        )
    }

    public static func format(_ key: String, _ args: CVarArg...) -> String {
        let template = l10n(key)
        return String(format: template, locale: Locale.current, arguments: args)
    }

    /// All localization keys introduced by ADR-0009 server-mixed audio & split-out UI.
    public static let allRequiredKeys: [String] = [
        "Downlink Audio",
        "Downlink Audio Mode",
        "Server Mixed (Default)",
        "Direct Per-User",
        "Server Mix",
        "Split Track · Local FX",
        "Independent Track",
        "Split Track",
        "Return to Server Mix",
        "Switch to Server Mixed",
        "Per-User Audio Routing",
        "Split from server mix to apply local effects",
        "Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users.",
        "End-to-end encrypted channels always use Direct Per-User audio.",
        "This server does not advertise server-side audio mixing.",
        "Server mixer is currently unavailable. Falling back to Direct Per-User audio.",
        "Receives a single 48 kHz stereo server mix to reduce bandwidth and CPU. Per-user FX automatically splits that speaker out.",
        "Subscribes to each remote speaker independently. Switches live in-room without reconnecting.",
        "Disable or remove local effects to return to Server Mix.",
        "Track is in Server Mix — local effects apply once split out.",
        "Switching downlink mode…",
        "Mixed: %lld track (+%lld split)",
        "Direct: %lld tracks",
        "E2EE",
        "Mixer Unavailable",
        "Client Override",
        "Remote Users"
    ]
}

/// Canonical Apple-first design tokens for Server Mix / Split Track badges, controls, and footnotes.
/// Compliant with the Liquid Glass Scroll-Performance Red Line: badges inside rows use Tier 3 flat alpha tint
/// plus hairline borders and NEVER mount live refractive/blur shaders per row.
public enum MumboAudioMixStyle {
    public static let badgeHorizontalPadding: CGFloat = 8
    public static let badgeVerticalPadding: CGFloat = 3
    public static let badgeBorderWidth: CGFloat = 0.75
    public static let badgeIconSpacing: CGFloat = 4
    public static let badgeCornerStyle: RoundedCornerStyle = .continuous
    public static let iosMinimumTouchTargetHeight: CGFloat = 44
    /// Enforces Tier 3 Scroll-Performance Red Line (zero per-item scrolling shaders).
    public static let usesPerRowScrollingShader: Bool = false

    public static let serverMixSymbol: String = "waveform"
    public static let splitTrackSymbol: String = "slider.horizontal.3"
    public static let e2eeSymbol: String = "lock.shield.fill"
    public static let unavailableSymbol: String = "exclamationmark.triangle.fill"

    public static func serverMixFillOpacity(for colorScheme: ColorScheme) -> Double {
        colorScheme == .dark ? 0.11 : 0.08
    }

    public static func serverMixStrokeOpacity(for colorScheme: ColorScheme) -> Double {
        colorScheme == .dark ? 0.18 : 0.14
    }

    public static func splitTrackFillOpacity(for colorScheme: ColorScheme) -> Double {
        colorScheme == .dark ? 0.22 : 0.14
    }

    public static func splitTrackStrokeOpacity(for colorScheme: ColorScheme) -> Double {
        colorScheme == .dark ? 0.42 : 0.32
    }

    public static func serverMixFillColor(for colorScheme: ColorScheme) -> Color {
        (colorScheme == .dark ? Color.white : Color.primary)
            .opacity(serverMixFillOpacity(for: colorScheme))
    }

    public static func serverMixStrokeColor(for colorScheme: ColorScheme) -> Color {
        (colorScheme == .dark ? Color.white : Color.primary)
            .opacity(serverMixStrokeOpacity(for: colorScheme))
    }

    public static func splitTrackFillColor(for colorScheme: ColorScheme) -> Color {
        Color.accentColor.opacity(splitTrackFillOpacity(for: colorScheme))
    }

    public static func splitTrackStrokeColor(for colorScheme: ColorScheme) -> Color {
        Color.accentColor.opacity(splitTrackStrokeOpacity(for: colorScheme))
    }

    /// High-contrast surface tokens when a route badge is rendered inside an accent-filled selected sidebar row.
    public static let onAccentFillOpacity: Double = 0.22
    public static let onAccentStrokeOpacity: Double = 0.42
    public static let onAccentForegroundColor: Color = .white
    public static let onAccentFillColor: Color = Color.white.opacity(onAccentFillOpacity)
    public static let onAccentStrokeColor: Color = Color.white.opacity(onAccentStrokeOpacity)
}

// MARK: - Badge Model & Concrete Badge View

public enum MumboAudioMixBadgeKind: Equatable, Hashable, Sendable {
    case serverMix
    case splitTrackLocalFX

    public var titleKey: String {
        switch self {
        case .serverMix: return "Server Mix"
        case .splitTrackLocalFX: return "Split Track · Local FX"
        }
    }

    public var systemImage: String {
        switch self {
        case .serverMix: return MumboAudioMixStyle.serverMixSymbol
        case .splitTrackLocalFX: return MumboAudioMixStyle.splitTrackSymbol
        }
    }

    public var accessibilityValue: String {
        switch self {
        case .serverMix: return "Server mix"
        case .splitTrackLocalFX: return "Split track, local effects"
        }
    }

    public var isAccent: Bool {
        self == .splitTrackLocalFX
    }
}

/// Concrete Tier 3 scroll-safe capsule badge showing `Server Mix` (neutral) or `Split Track · Local FX` (accent).
public struct MumboAudioMixRouteBadge: View {
    public let kind: MumboAudioMixBadgeKind
    public let isPending: Bool
    public let isOnAccentBackground: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        kind: MumboAudioMixBadgeKind,
        isPending: Bool = false,
        isOnAccentBackground: Bool = false
    ) {
        self.kind = kind
        self.isPending = isPending
        self.isOnAccentBackground = isOnAccentBackground
    }

    private var foregroundColor: Color {
        if isOnAccentBackground {
            return MumboAudioMixStyle.onAccentForegroundColor
        }
        return kind.isAccent ? Color.accentColor : Color.secondary
    }

    private var fillColor: Color {
        if isOnAccentBackground {
            return MumboAudioMixStyle.onAccentFillColor
        }
        return kind.isAccent
            ? MumboAudioMixStyle.splitTrackFillColor(for: colorScheme)
            : MumboAudioMixStyle.serverMixFillColor(for: colorScheme)
    }

    private var strokeColor: Color {
        if isOnAccentBackground {
            return MumboAudioMixStyle.onAccentStrokeColor
        }
        return kind.isAccent
            ? MumboAudioMixStyle.splitTrackStrokeColor(for: colorScheme)
            : MumboAudioMixStyle.serverMixStrokeColor(for: colorScheme)
    }

    public var body: some View {
        HStack(spacing: MumboAudioMixStyle.badgeIconSpacing) {
            if isPending {
                ProgressView()
                    .controlSize(.mini)
                    .tint(isOnAccentBackground ? Color.white : nil)
                    .transition(.opacity)
            } else {
                Image(systemName: kind.systemImage)
                    .font(.caption2.weight(.semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .transition(.opacity)
            }
            Text(MumboAudioMixLocalization.l10n(kind.titleKey))
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .id(kind)
                .transition(.opacity)
        }
        .foregroundStyle(foregroundColor)
        .padding(.horizontal, MumboAudioMixStyle.badgeHorizontalPadding)
        .padding(.vertical, MumboAudioMixStyle.badgeVerticalPadding)
        .background(
            Capsule()
                .fill(fillColor)
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    strokeColor,
                    lineWidth: MumboAudioMixStyle.badgeBorderWidth
                )
        )
        .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: kind)
        .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: isPending)
        .animation(MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion), value: isOnAccentBackground)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(MumboAudioMixLocalization.l10n("Downlink Audio"))
        .accessibilityValue(kind.accessibilityValue)
    }
}

// MARK: - Preferences Picker ViewModel & Concrete Section

public struct MumboDownlinkAudioPickerState: Equatable, Sendable {
    public enum DisabledReason: Equatable, Hashable, Sendable {
        case e2ee
        case serverUnsupported
        case mixerUnavailable

        public var footnoteKey: String {
            switch self {
            case .e2ee:
                return "End-to-end encrypted channels always use Direct Per-User audio."
            case .serverUnsupported:
                return "This server does not advertise server-side audio mixing."
            case .mixerUnavailable:
                return "Server mixer is currently unavailable. Falling back to Direct Per-User audio."
            }
        }

        public var symbolName: String {
            switch self {
            case .e2ee: return MumboAudioMixStyle.e2eeSymbol
            case .serverUnsupported, .mixerUnavailable: return MumboAudioMixStyle.unavailableSymbol
            }
        }
    }

    public let isDisabled: Bool
    public let disabledReason: DisabledReason?
    public let effectiveSelectedMode: MumboDownlinkAudioMode
    public let footnoteKey: String
    public let isModeSwitchInFlight: Bool

    public static func resolve(
        preferredMode: MumboDownlinkAudioMode,
        status: MumboAudioMixStatus,
        isConnectedToServer: Bool,
        isInVoiceChannel: Bool,
        serverSupportsAudioMix: Bool,
        isE2EEChannel: Bool
    ) -> MumboDownlinkAudioPickerState {
        if isE2EEChannel || status.isE2EEChannel || status.reason == .e2ee {
            return MumboDownlinkAudioPickerState(
                isDisabled: true,
                disabledReason: .e2ee,
                effectiveSelectedMode: .direct,
                footnoteKey: DisabledReason.e2ee.footnoteKey,
                isModeSwitchInFlight: false
            )
        }
        if isConnectedToServer && !serverSupportsAudioMix && !status.serverSupportsAudioMix {
            return MumboDownlinkAudioPickerState(
                isDisabled: true,
                disabledReason: .serverUnsupported,
                effectiveSelectedMode: .direct,
                footnoteKey: DisabledReason.serverUnsupported.footnoteKey,
                isModeSwitchInFlight: false
            )
        }
        if isInVoiceChannel && (!status.isMixerHealthy || status.reason == .mixerUnavailable) {
            return MumboDownlinkAudioPickerState(
                isDisabled: true,
                disabledReason: .mixerUnavailable,
                effectiveSelectedMode: .direct,
                footnoteKey: DisabledReason.mixerUnavailable.footnoteKey,
                isModeSwitchInFlight: false
            )
        }

        let footnoteKey = preferredMode == .mixed
            ? "Receives a single 48 kHz stereo server mix to reduce bandwidth and CPU. Per-user FX automatically splits that speaker out."
            : "Subscribes to each remote speaker independently. Switches live in-room without reconnecting."
        return MumboDownlinkAudioPickerState(
            isDisabled: false,
            disabledReason: nil,
            effectiveSelectedMode: preferredMode,
            footnoteKey: footnoteKey,
            isModeSwitchInFlight: status.isModeSwitchInFlight
        )
    }
}

/// Concrete SwiftUI `Section` for `PreferencesView` Audio tab (ADR-0009 live in-room mode switcher).
public struct DownlinkAudioModeSection: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(store: MumboSessionStore, preferences: MumboPreferencesStore) {
        self.store = store
        self.preferences = preferences
    }

    private var activeChannelIsE2EE: Bool {
        if let activeID = store.activeChannelID,
           let channel = store.channels.first(where: { $0.id == activeID }),
           channel.isE2EEEnabled {
            return true
        }
        return store.e2eeStatus.enabled
    }

    private var pickerState: MumboDownlinkAudioPickerState {
        MumboDownlinkAudioPickerState.resolve(
            preferredMode: preferences.downlinkAudioMode,
            status: store.downlinkAudioStatus,
            isConnectedToServer: store.serverInfo != nil,
            isInVoiceChannel: store.activeChannelID != nil,
            serverSupportsAudioMix: store.serverInfo?.supportsServerAudioMix ?? false,
            isE2EEChannel: activeChannelIsE2EE
        )
    }

    public var body: some View {
        let state = pickerState
        Section(MumboAudioMixLocalization.l10n("Downlink Audio")) {
            Picker(
                MumboAudioMixLocalization.l10n("Downlink Audio Mode"),
                selection: Binding(
                    get: { state.effectiveSelectedMode },
                    set: { nextMode in
                        guard !state.isDisabled else { return }
                        store.setDownlinkAudioMode(nextMode)
                    }
                )
            ) {
                Text(MumboAudioMixLocalization.l10n("Server Mixed (Default)"))
                    .tag(MumboDownlinkAudioMode.mixed)
                Text(MumboAudioMixLocalization.l10n("Direct Per-User"))
                    .tag(MumboDownlinkAudioMode.direct)
            }
            .disabled(state.isDisabled)
            .id("downlink-audio-mode")
            .accessibilityLabel(MumboAudioMixLocalization.l10n("Downlink Audio Mode"))

            if state.isModeSwitchInFlight {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(MumboAudioMixLocalization.l10n("Switching downlink mode…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
            }

            HStack(alignment: .top, spacing: 6) {
                if let disabledReason = state.disabledReason {
                    Image(systemName: disabledReason.symbolName)
                        .font(.caption)
                        .foregroundStyle(disabledReason == .e2ee ? Color.secondary : Color.orange)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
                Text(MumboAudioMixLocalization.l10n(state.footnoteKey))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .id(state.footnoteKey)
                    .transition(.opacity)
            }
            .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: state.footnoteKey)
            .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: state.disabledReason)
        }
        .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: state.isModeSwitchInFlight)
        .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: state.effectiveSelectedMode)
    }
}

// MARK: - Per-User Split Control State & Concrete Section (Popover + Audio Plugin Mixer)

public struct MumboPerUserAudioMixControlState: Equatable, Sendable {
    public enum InteractionMode: Equatable, Sendable {
        case activeMixed(
            isSplit: Bool,
            isManualSplit: Bool,
            isAutoSplitByPlugins: Bool,
            isPending: Bool,
            scopedError: String?
        )
        case directClientOverride(
            persistedManualSplit: Bool,
            hasEnabledPlugins: Bool,
            isModeSwitchInFlight: Bool
        )
        case disabled(reason: MumboDownlinkAudioPickerState.DisabledReason)
    }

    public let interactionMode: InteractionMode
    public let badgeKind: MumboAudioMixBadgeKind
    public let isPending: Bool
    public let toggleButtonTitleKey: String
    public let toggleButtonSymbolName: String
    public let toggleActionSetsManualSplitTo: Bool
    public let isToggleDisabled: Bool
    public let tooltipKey: String?
    public let inlineNoteKey: String?
    public let scopedErrorMessage: String?
    public let showsQuickSwitchToMixed: Bool
    public let persistedChoiceIsIndependent: Bool

    public static func resolve(
        participantID: String,
        status: MumboAudioMixStatus,
        userPreferredMode: MumboDownlinkAudioMode,
        isConnectedToServer: Bool,
        serverSupportsAudioMix: Bool,
        isE2EEChannel: Bool,
        isManuallySplit: Bool,
        hasEnabledPlugins: Bool
    ) -> MumboPerUserAudioMixControlState {
        // 1. Hard-disabled states: E2EE, legacy server without server_audio_mix, or unhealthy mixer.
        if isE2EEChannel || status.isE2EEChannel || status.reason == .e2ee {
            return MumboPerUserAudioMixControlState(
                interactionMode: .disabled(reason: .e2ee),
                badgeKind: .splitTrackLocalFX,
                isPending: false,
                toggleButtonTitleKey: "Split Track",
                toggleButtonSymbolName: MumboAudioMixStyle.splitTrackSymbol,
                toggleActionSetsManualSplitTo: true,
                isToggleDisabled: true,
                tooltipKey: MumboDownlinkAudioPickerState.DisabledReason.e2ee.footnoteKey,
                inlineNoteKey: MumboDownlinkAudioPickerState.DisabledReason.e2ee.footnoteKey,
                scopedErrorMessage: nil,
                showsQuickSwitchToMixed: false,
                persistedChoiceIsIndependent: isManuallySplit || hasEnabledPlugins
            )
        }
        if isConnectedToServer && !serverSupportsAudioMix && !status.serverSupportsAudioMix {
            return MumboPerUserAudioMixControlState(
                interactionMode: .disabled(reason: .serverUnsupported),
                badgeKind: .splitTrackLocalFX,
                isPending: false,
                toggleButtonTitleKey: "Split Track",
                toggleButtonSymbolName: MumboAudioMixStyle.splitTrackSymbol,
                toggleActionSetsManualSplitTo: true,
                isToggleDisabled: true,
                tooltipKey: MumboDownlinkAudioPickerState.DisabledReason.serverUnsupported.footnoteKey,
                inlineNoteKey: MumboDownlinkAudioPickerState.DisabledReason.serverUnsupported.footnoteKey,
                scopedErrorMessage: nil,
                showsQuickSwitchToMixed: false,
                persistedChoiceIsIndependent: isManuallySplit || hasEnabledPlugins
            )
        }
        if !status.isMixerHealthy || status.reason == .mixerUnavailable {
            return MumboPerUserAudioMixControlState(
                interactionMode: .disabled(reason: .mixerUnavailable),
                badgeKind: .splitTrackLocalFX,
                isPending: false,
                toggleButtonTitleKey: "Split Track",
                toggleButtonSymbolName: MumboAudioMixStyle.splitTrackSymbol,
                toggleActionSetsManualSplitTo: true,
                isToggleDisabled: true,
                tooltipKey: MumboDownlinkAudioPickerState.DisabledReason.mixerUnavailable.footnoteKey,
                inlineNoteKey: MumboDownlinkAudioPickerState.DisabledReason.mixerUnavailable.footnoteKey,
                scopedErrorMessage: nil,
                showsQuickSwitchToMixed: false,
                persistedChoiceIsIndependent: isManuallySplit || hasEnabledPlugins
            )
        }

        // 2. Non-E2EE mixer-capable channel where user's own default mode is Direct Per-User (Amendment #4):
        //    Do NOT render a dead disabled toggle — keep persisted per-user choice editable + offer 1-click hot-switch!
        if status.mode == .direct && (status.reason == .clientOverride || userPreferredMode == .direct) {
            let independent = isManuallySplit || hasEnabledPlugins
            return MumboPerUserAudioMixControlState(
                interactionMode: .directClientOverride(
                    persistedManualSplit: isManuallySplit,
                    hasEnabledPlugins: hasEnabledPlugins,
                    isModeSwitchInFlight: status.isModeSwitchInFlight
                ),
                badgeKind: .splitTrackLocalFX,
                isPending: status.isModeSwitchInFlight,
                toggleButtonTitleKey: isManuallySplit ? "Return to Server Mix" : "Split Track",
                toggleButtonSymbolName: isManuallySplit
                    ? MumboAudioMixStyle.serverMixSymbol
                    : MumboAudioMixStyle.splitTrackSymbol,
                toggleActionSetsManualSplitTo: !isManuallySplit,
                isToggleDisabled: false,
                tooltipKey: nil,
                inlineNoteKey: "Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users.",
                scopedErrorMessage: nil,
                showsQuickSwitchToMixed: true,
                persistedChoiceIsIndependent: independent
            )
        }

        // 3. Active Mixed mode: live per-speaker split / re-fold controls.
        let isSplit = status.splitIdentities.contains(participantID)
        let isPending = status.pendingSplitIdentities.contains(participantID)
        let scopedError = status.failedSplitIdentities[participantID]
        let isAutoSplitByPlugins = hasEnabledPlugins && !isManuallySplit

        let badge: MumboAudioMixBadgeKind = isSplit ? .splitTrackLocalFX : .serverMix
        let buttonTitle: String
        let buttonSymbol: String
        let actionSetsManualSplitTo: Bool
        let toggleDisabled: Bool
        let tooltip: String?
        let note: String?

        if !isSplit && scopedError != nil && isManuallySplit {
            // Single-speaker split failed while manual split preference was set: keep badge (`Server Mix`)
            // and button (`Split Track`) consistent and allow immediate one-click retry.
            buttonTitle = "Split Track"
            buttonSymbol = MumboAudioMixStyle.splitTrackSymbol
            actionSetsManualSplitTo = true
            toggleDisabled = isPending
            tooltip = nil
            note = hasEnabledPlugins ? "Track is in Server Mix — local effects apply once split out." : nil
        } else if isManuallySplit {
            buttonTitle = "Return to Server Mix"
            buttonSymbol = MumboAudioMixStyle.serverMixSymbol
            actionSetsManualSplitTo = false
            toggleDisabled = isPending
            tooltip = hasEnabledPlugins ? "Disable or remove local effects to return to Server Mix." : nil
            note = hasEnabledPlugins ? "Split from server mix to apply local effects" : nil
        } else if isAutoSplitByPlugins {
            buttonTitle = "Return to Server Mix"
            buttonSymbol = MumboAudioMixStyle.serverMixSymbol
            actionSetsManualSplitTo = false
            toggleDisabled = true
            tooltip = "Disable or remove local effects to return to Server Mix."
            note = isSplit
                ? "Split from server mix to apply local effects"
                : "Track is in Server Mix — local effects apply once split out."
        } else {
            buttonTitle = isSplit ? "Return to Server Mix" : "Split Track"
            buttonSymbol = isSplit ? MumboAudioMixStyle.serverMixSymbol : MumboAudioMixStyle.splitTrackSymbol
            actionSetsManualSplitTo = !isSplit
            toggleDisabled = isPending
            tooltip = nil
            note = nil
        }

        return MumboPerUserAudioMixControlState(
            interactionMode: .activeMixed(
                isSplit: isSplit,
                isManualSplit: isManuallySplit,
                isAutoSplitByPlugins: isAutoSplitByPlugins,
                isPending: isPending,
                scopedError: scopedError
            ),
            badgeKind: badge,
            isPending: isPending,
            toggleButtonTitleKey: buttonTitle,
            toggleButtonSymbolName: buttonSymbol,
            toggleActionSetsManualSplitTo: actionSetsManualSplitTo,
            isToggleDisabled: toggleDisabled,
            tooltipKey: tooltip,
            inlineNoteKey: note,
            scopedErrorMessage: scopedError,
            showsQuickSwitchToMixed: false,
            persistedChoiceIsIndependent: isManuallySplit || hasEnabledPlugins
        )
    }
}

/// Concrete reusable per-user downlink audio routing control embedded in BOTH `UserAudioSettingsPopover`
/// and `AudioPluginMixerView` remote-user track headers.
public struct MumboPerUserAudioMixSection: View {
    public let state: MumboPerUserAudioMixControlState
    public let onSetManualSplit: (Bool) -> Void
    public let onSwitchToServerMixed: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        state: MumboPerUserAudioMixControlState,
        onSetManualSplit: @escaping (Bool) -> Void,
        onSwitchToServerMixed: @escaping () -> Void
    ) {
        self.state = state
        self.onSetManualSplit = onSetManualSplit
        self.onSwitchToServerMixed = onSwitchToServerMixed
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(MumboAudioMixLocalization.l10n("Downlink Audio"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                MumboAudioMixRouteBadge(kind: state.badgeKind, isPending: state.isPending)
            }

            switch state.interactionMode {
            case .activeMixed:
                Button {
                    let nextSplit = state.toggleActionSetsManualSplitTo
                    onSetManualSplit(nextSplit)
                    announceStateChange(nextSplit ? "Split track, local effects" : "Server mix")
                } label: {
                    Label(
                        MumboAudioMixLocalization.l10n(state.toggleButtonTitleKey),
                        systemImage: state.toggleButtonSymbolName
                    )
                    .frame(maxWidth: .infinity)
                    #if os(iOS)
                    .frame(minHeight: MumboAudioMixStyle.iosMinimumTouchTargetHeight)
                    #endif
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(state.isToggleDisabled)
                .help(state.tooltipKey.map(MumboAudioMixLocalization.l10n) ?? "")
                .accessibilityLabel(MumboAudioMixLocalization.l10n(state.toggleButtonTitleKey))
                .accessibilityValue(state.badgeKind.accessibilityValue)

                if let noteKey = state.inlineNoteKey {
                    Text(MumboAudioMixLocalization.l10n(noteKey))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .id(noteKey)
                        .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
                }

                if let scopedError = state.scopedErrorMessage {
                    HStack(alignment: .top, spacing: 4) {
                        Image(systemName: MumboAudioMixStyle.unavailableSymbol)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(scopedError)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .transition(MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion))
                }

            case let .directClientOverride(persistedManualSplit, hasEnabledPlugins, isModeSwitchInFlight):
                Picker(
                    MumboAudioMixLocalization.l10n("Per-User Audio Routing"),
                    selection: Binding(
                        get: { persistedManualSplit },
                        set: { nextSplit in
                            onSetManualSplit(nextSplit)
                            announceStateChange(nextSplit ? "Split track, local effects" : "Server mix")
                        }
                    )
                ) {
                    Text(MumboAudioMixLocalization.l10n("Server Mix")).tag(false)
                    Text(MumboAudioMixLocalization.l10n("Independent Track")).tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityLabel(MumboAudioMixLocalization.l10n("Per-User Audio Routing"))
                .accessibilityValue(persistedManualSplit || hasEnabledPlugins ? "Split track, local effects" : "Server mix")

                if let noteKey = state.inlineNoteKey {
                    Text(MumboAudioMixLocalization.l10n(noteKey))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    onSwitchToServerMixed()
                    announceStateChange("Server mix")
                } label: {
                    HStack(spacing: 6) {
                        if isModeSwitchInFlight {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: MumboAudioMixStyle.serverMixSymbol)
                        }
                        Text(MumboAudioMixLocalization.l10n("Switch to Server Mixed"))
                    }
                    .frame(maxWidth: .infinity)
                    #if os(iOS)
                    .frame(minHeight: MumboAudioMixStyle.iosMinimumTouchTargetHeight)
                    #endif
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isModeSwitchInFlight)
                .accessibilityLabel(MumboAudioMixLocalization.l10n("Switch to Server Mixed"))

            case let .disabled(reason):
                Button {} label: {
                    Label(
                        MumboAudioMixLocalization.l10n("Split Track"),
                        systemImage: MumboAudioMixStyle.splitTrackSymbol
                    )
                    .frame(maxWidth: .infinity)
                    #if os(iOS)
                    .frame(minHeight: MumboAudioMixStyle.iosMinimumTouchTargetHeight)
                    #endif
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(true)
                .help(MumboAudioMixLocalization.l10n(reason.footnoteKey))
                .accessibilityLabel(MumboAudioMixLocalization.l10n("Split Track"))
                .accessibilityHint(MumboAudioMixLocalization.l10n(reason.footnoteKey))

                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: reason.symbolName)
                        .font(.caption2)
                        .foregroundStyle(reason == .e2ee ? Color.secondary : Color.orange)
                        .accessibilityHidden(true)
                    Text(MumboAudioMixLocalization.l10n(reason.footnoteKey))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .transition(.opacity)
            }
        }
        .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: state.interactionMode)
        .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: state.inlineNoteKey)
        .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: state.scopedErrorMessage)
    }

    private func announceStateChange(_ announcement: String) {
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: announcement)
        #endif
    }
}

// MARK: - Connection Stats Readout Formatter & Concrete Row

public enum MumboAudioMixStatsFormatter {
    /// Formats primary stats string:
    /// - Mixed: `"Mixed: 1 track (+N split)"`
    /// - Direct: `"Direct: M tracks"`
    public static func primarySummary(for status: MumboAudioMixStatus) -> String {
        switch status.mode {
        case .mixed:
            return MumboAudioMixLocalization.format(
                "Mixed: %lld track (+%lld split)",
                Int64(max(1, status.mixedTrackCount)),
                Int64(max(0, status.splitCount))
            )
        case .direct:
            return MumboAudioMixLocalization.format(
                "Direct: %lld tracks",
                Int64(max(0, status.directTrackCount))
            )
        }
    }

    /// Optional fallback reason label displayed alongside direct-mode stats when applicable.
    public static func fallbackReasonLabel(for status: MumboAudioMixStatus) -> String? {
        guard status.mode == .direct else { return nil }
        switch status.reason {
        case .e2ee:
            return MumboAudioMixLocalization.l10n("E2EE")
        case .mixerUnavailable:
            return MumboAudioMixLocalization.l10n("Mixer Unavailable")
        case .clientOverride:
            return MumboAudioMixLocalization.l10n("Client Override")
        case .default:
            return nil
        case let .unknown(raw):
            return raw.isEmpty ? nil : raw
        }
    }
}

/// Concrete stats row for `UserStatsView` `Section("Media")`.
public struct DownlinkAudioStatsRow: View {
    public let status: MumboAudioMixStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(status: MumboAudioMixStatus) {
        self.status = status
    }

    public var body: some View {
        let primary = MumboAudioMixStatsFormatter.primarySummary(for: status)
        let reasonLabel = MumboAudioMixStatsFormatter.fallbackReasonLabel(for: status)

        LabeledContent(MumboAudioMixLocalization.l10n("Downlink Audio")) {
            VStack(alignment: .trailing, spacing: 2) {
                Text(primary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                if let reasonLabel {
                    Text(reasonLabel)
                        .font(.caption2)
                        .foregroundStyle(status.reason == .mixerUnavailable ? Color.orange : Color.secondary)
                        .transition(.opacity)
                }
            }
            .animation(MumboMotionTokens.stateCrossfade(reduceMotion: reduceMotion), value: status)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(MumboAudioMixLocalization.l10n("Downlink Audio"))
        .accessibilityValue(reasonLabel.map { "\(primary), \($0)" } ?? primary)
    }
}

// MARK: - ChannelTree Context Bundle (Keeps MumboWorkspaceView.Body < 8_192 B)

/// Lightweight immutable context passed from `ConnectedChannelSidebar` into `ChannelTreeView`
/// and `UserAudioSettingsPopover`.
public struct MumboChannelTreeAudioMixContext {
    public let status: MumboAudioMixStatus
    public let userPreferredMode: MumboDownlinkAudioMode
    public let isConnectedToServer: Bool
    public let serverSupportsAudioMix: Bool
    public let isE2EEChannel: Bool
    public let manualSplitParticipantIDs: Set<String>
    public let enabledRemotePluginIdentities: Set<String>
    public let onSetManualSplit: (String, Bool) -> Void
    public let onSwitchToServerMixed: () -> Void

    public init(
        status: MumboAudioMixStatus,
        userPreferredMode: MumboDownlinkAudioMode,
        isConnectedToServer: Bool,
        serverSupportsAudioMix: Bool,
        isE2EEChannel: Bool,
        manualSplitParticipantIDs: Set<String>,
        enabledRemotePluginIdentities: Set<String>,
        onSetManualSplit: @escaping (String, Bool) -> Void,
        onSwitchToServerMixed: @escaping () -> Void
    ) {
        self.status = status
        self.userPreferredMode = userPreferredMode
        self.isConnectedToServer = isConnectedToServer
        self.serverSupportsAudioMix = serverSupportsAudioMix
        self.isE2EEChannel = isE2EEChannel
        self.manualSplitParticipantIDs = manualSplitParticipantIDs
        self.enabledRemotePluginIdentities = enabledRemotePluginIdentities
        self.onSetManualSplit = onSetManualSplit
        self.onSwitchToServerMixed = onSwitchToServerMixed
    }

    public func controlState(for participantID: String) -> MumboPerUserAudioMixControlState {
        MumboPerUserAudioMixControlState.resolve(
            participantID: participantID,
            status: status,
            userPreferredMode: userPreferredMode,
            isConnectedToServer: isConnectedToServer,
            serverSupportsAudioMix: serverSupportsAudioMix,
            isE2EEChannel: isE2EEChannel,
            isManuallySplit: manualSplitParticipantIDs.contains(participantID),
            hasEnabledPlugins: enabledRemotePluginIdentities.contains(participantID)
        )
    }

    public func hasSameState(as other: MumboChannelTreeAudioMixContext) -> Bool {
        status == other.status
            && userPreferredMode == other.userPreferredMode
            && isConnectedToServer == other.isConnectedToServer
            && serverSupportsAudioMix == other.serverSupportsAudioMix
            && isE2EEChannel == other.isE2EEChannel
            && manualSplitParticipantIDs == other.manualSplitParticipantIDs
            && enabledRemotePluginIdentities == other.enabledRemotePluginIdentities
    }
}

/// Concrete remote-user track header card embedded at the top of `AudioPluginMixerView`'s detail pane
/// when a `MumboTrackKey.remoteUser(identity:)` track is selected.
public struct MumboRemoteTrackMixHeaderCard: View {
    public let displayName: String
    public let controlState: MumboPerUserAudioMixControlState
    public let onSetManualSplit: (Bool) -> Void
    public let onSwitchToServerMixed: () -> Void

    public init(
        displayName: String,
        controlState: MumboPerUserAudioMixControlState,
        onSetManualSplit: @escaping (Bool) -> Void,
        onSwitchToServerMixed: @escaping () -> Void
    ) {
        self.displayName = displayName
        self.controlState = controlState
        self.onSetManualSplit = onSetManualSplit
        self.onSwitchToServerMixed = onSwitchToServerMixed
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "person.wave.2.fill")
                    .foregroundStyle(Color.accentColor)
                Text(displayName)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
            }

            MumboPerUserAudioMixSection(
                state: controlState,
                onSetManualSplit: onSetManualSplit,
                onSwitchToServerMixed: onSwitchToServerMixed
            )
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
        )
    }
}
