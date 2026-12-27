import MumboCore
import SwiftUI

// MARK: - Testable UI Status & Formatting Helpers

/// Semantic badge describing readiness of each voice enhancement tier in Settings UI.
public enum VoiceEnhancementTierBadge: Equatable, Sendable {
    case builtin
    case ready
    case notDownloaded
    case voiceprintRequired
    case bypassedHiRes
    case degradedFallback

    public var label: String {
        switch self {
        case .builtin: return "Built-in"
        case .ready: return "Ready"
        case .notDownloaded: return "Not Downloaded"
        case .voiceprintRequired: return "Voiceprint Required"
        case .bypassedHiRes: return "Bypassed (Hi-Res)"
        case .degradedFallback: return "Standard Fallback"
        }
    }

    public var systemImage: String {
        switch self {
        case .builtin: return "checkmark.seal"
        case .ready: return "checkmark.circle.fill"
        case .notDownloaded: return "arrow.down.circle"
        case .voiceprintRequired: return "person.wave.2"
        case .bypassedHiRes: return "music.note"
        case .degradedFallback: return "exclamationmark.triangle.fill"
        }
    }

    public var accessibilitySummary: String {
        switch self {
        case .builtin: return "Built-in, no download required"
        case .ready: return "Models downloaded and ready"
        case .notDownloaded: return "Requires on-demand model download"
        case .voiceprintRequired: return "Requires local voiceprint enrollment"
        case .bypassedHiRes: return "Automatically bypassed in Hi-Res Audio mode"
        case .degradedFallback: return "Temporarily degraded to Standard fallback due to CPU budget"
        }
    }
}

/// Pure presentation model for the compact AEC / residual-echo telemetry diagnostic row.
public struct VoiceEnhancementAECTelemetryPresentation: Equatable, Sendable {
    public let statusLabel: String
    public let erleLabel: String
    public let badgeLabel: String
    public let detailSummary: String
    public let systemImage: String
    public let isWarning: Bool
    public let isHardwareVerified: Bool

    public init(
        statusLabel: String,
        erleLabel: String,
        badgeLabel: String,
        detailSummary: String,
        systemImage: String,
        isWarning: Bool,
        isHardwareVerified: Bool
    ) {
        self.statusLabel = statusLabel
        self.erleLabel = erleLabel
        self.badgeLabel = badgeLabel
        self.detailSummary = detailSummary
        self.systemImage = systemImage
        self.isWarning = isWarning
        self.isHardwareVerified = isHardwareVerified
    }
}

/// Pure formatting helpers for `VoiceEnhancementSettingsSection` (offline unit-testable in `MumboUITests`).
public enum VoiceEnhancementUIFormatting {
    public static func aecTelemetryPresentation(
        for runtimeState: VoiceEnhancementRuntimeState,
        isBypassedForHiRes: Bool
    ) -> VoiceEnhancementAECTelemetryPresentation {
        let telemetry = runtimeState.aecTelemetry ?? .idle
        let badgeLabel = telemetry.hardwareDeviceVerified ? "Hardware Verified" : "Synthetic / Post-APM"

        if isBypassedForHiRes || runtimeState.isBypassedForHiRes {
            return VoiceEnhancementAECTelemetryPresentation(
                statusLabel: "AEC Bypassed (Hi-Res)",
                erleLabel: "ERLE —",
                badgeLabel: badgeLabel,
                detailSummary: "Far-end tap and residual fallback bypassed to keep Music Hi-Fi bit-identical.",
                systemImage: "music.note",
                isWarning: false,
                isHardwareVerified: telemetry.hardwareDeviceVerified
            )
        }

        if runtimeState.activeTier == .off {
            return VoiceEnhancementAECTelemetryPresentation(
                statusLabel: "AEC Bypassed (Off)",
                erleLabel: "ERLE —",
                badgeLabel: badgeLabel,
                detailSummary: "Residual software echo fallback disabled while voice enhancement tier is Off.",
                systemImage: "waveform.slash",
                isWarning: false,
                isHardwareVerified: telemetry.hardwareDeviceVerified
            )
        }

        let erleLabel = telemetry.farEndReferenceActive || telemetry.residualFallbackActive || telemetry.erleDB > 0.0
            ? String(format: "ERLE %.1f dB", telemetry.erleDB)
            : "ERLE —"
        let clipPercent = String(format: "%.2f%%", telemetry.doubleTalkClipRatio * 100.0)
        let tapSummary = telemetry.farEndReferenceActive ? "Far-end tap active" : "Far-end tap idle"

        if telemetry.howlingDetected {
            return VoiceEnhancementAECTelemetryPresentation(
                statusLabel: "Howling Detected",
                erleLabel: erleLabel,
                badgeLabel: badgeLabel,
                detailSummary: "\(tapSummary) • Clip \(clipPercent) • Reduce speaker volume or switch to headphones.",
                systemImage: "exclamationmark.triangle.fill",
                isWarning: true,
                isHardwareVerified: telemetry.hardwareDeviceVerified
            )
        }

        if telemetry.residualFallbackActive {
            return VoiceEnhancementAECTelemetryPresentation(
                statusLabel: "Residual Fallback Active",
                erleLabel: erleLabel,
                badgeLabel: badgeLabel,
                detailSummary: "\(tapSummary) • Clip \(clipPercent) • Residual software echo suppression engaged.",
                systemImage: "waveform.badge.minus",
                isWarning: true,
                isHardwareVerified: telemetry.hardwareDeviceVerified
            )
        }

        return VoiceEnhancementAECTelemetryPresentation(
            statusLabel: telemetry.farEndReferenceActive ? "Software AEC Active" : "Software AEC Standby",
            erleLabel: erleLabel,
            badgeLabel: badgeLabel,
            detailSummary: "\(tapSummary) • Clip \(clipPercent) • Default custom renderer remains gated off.",
            systemImage: telemetry.farEndReferenceActive ? "waveform.path.ecg" : "waveform",
            isWarning: false,
            isHardwareVerified: telemetry.hardwareDeviceVerified
        )
    }

    public static func tierBadge(
        for tier: VoiceEnhancementTier,
        isBypassedForHiRes: Bool,
        hasRequiredModels: Bool,
        hasLocalVoiceprint: Bool,
        runtimeState: VoiceEnhancementRuntimeState = .idle
    ) -> VoiceEnhancementTierBadge {
        if isBypassedForHiRes && tier != .off {
            return .bypassedHiRes
        }
        if runtimeState.isDegraded && runtimeState.configuredTier == tier {
            return .degradedFallback
        }
        switch tier {
        case .off, .standard:
            return .builtin
        case .studioAI:
            return hasRequiredModels ? .ready : .notDownloaded
        case .voiceLockBVC, .voiceIsolationProTSE:
            if !hasRequiredModels {
                return .notDownloaded
            }
            return hasLocalVoiceprint ? .ready : .voiceprintRequired
        }
    }

    public static func formattedByteCount(_ bytes: Int64) -> String {
        let clamped = max(Int64(0), bytes)
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: clamped)
    }

    public static func voiceprintStatusSummary(_ profile: MumboVoiceprintProfile?) -> String {
        guard let profile else {
            return "Not enrolled • Stored on this device only, never uploaded"
        }
        let duration = String(format: "%.1fs", profile.enrolledDurationSeconds)
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short
        return "Enrolled (\(duration)) • Updated \(dateFormatter.string(from: profile.enrolledAt))"
    }
}

// MARK: - SwiftUI Settings Section (Apple HIG / Liquid Glass, macOS 14+ & iOS 17+)

/// Standalone SwiftUI Settings section for 5-tier Neural 3A / BVC selection, on-demand SHA-256
/// model downloads, local voiceprint management, Hi-Res bypass banner, and `RTF > 0.5` degradation alerts.
public struct VoiceEnhancementSettingsSection: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @StateObject private var downloadManager: ModelDownloadManager
    private let voiceprintStore: any MumboVoiceprintStore
    private let externalRuntimeState: VoiceEnhancementRuntimeState?
    private let onRetryDegraded: (() -> Void)?

    @State private var enrolledVoiceprint: MumboVoiceprintProfile?
    @State private var showingEnrollmentSheet = false
    @State private var showingClearVoiceprintConfirmation = false
    @State private var showingClearModelsConfirmation = false
    @State private var pendingEnrollmentToken: MumboAudioPreserveToken?
    @State private var mirrorDraft: String = ""
    @State private var mirrorValidationError: String?
    @State private var dismissedDegradedBanner = false

    @MainActor
    public init(
        store: MumboSessionStore,
        preferences: MumboPreferencesStore,
        downloadManager: ModelDownloadManager? = nil,
        voiceprintStore: any MumboVoiceprintStore = MumboKeychainVoiceprintStore(),
        runtimeState: VoiceEnhancementRuntimeState? = nil,
        onRetryDegraded: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences
        _downloadManager = StateObject(wrappedValue: downloadManager ?? ModelDownloadManager())
        self.voiceprintStore = voiceprintStore
        self.externalRuntimeState = runtimeState
        self.onRetryDegraded = onRetryDegraded
    }

    private var isBypassedForHiRes: Bool {
        VoiceEnhancementPolicy.shouldBypassForHiRes(
            profile: store.voiceTransport.audioProcessingConfig.profile,
            hiResAudioEnabled: preferences.hiResAudioEnabled
        )
    }

    private var effectiveRuntimeState: VoiceEnhancementRuntimeState {
        if let externalRuntimeState {
            return externalRuntimeState
        }
        return VoiceEnhancementPolicy.resolveRuntimeState(
            configuredTier: preferences.voiceEnhancementTier,
            profile: store.voiceTransport.audioProcessingConfig.profile,
            hiResAudioEnabled: preferences.hiResAudioEnabled,
            voiceProcessingEnabled: preferences.voiceProcessingEnabled,
            hasRequiredModels: downloadManager.hasRequiredModels(for: preferences.voiceEnhancementTier),
            hasLocalVoiceprint: enrolledVoiceprint != nil
        )
    }

    public var body: some View {
        Section {
            if isBypassedForHiRes {
                hiResBypassBanner
            }

            if effectiveRuntimeState.isDegraded && !dismissedDegradedBanner {
                rtfDegradedBanner
            }

            tierPickerBlock

            aecTelemetryDiagnosticRow

            voiceprintManagementRow

            modelManagerCard
        } header: {
            Text("Voice AI & Background Voice Cancellation")
        } footer: {
            Text("All neural 3A and BVC models run strictly on-device with SHA-256 verification. Voiceprints remain local and are never uploaded or logged.")
        }
        .onAppear {
            mirrorDraft = preferences.voiceModelMirrorURL
            refreshLocalVoiceprint()
            downloadManager.refreshInstalledState()
        }
        .sheet(isPresented: $showingEnrollmentSheet, onDismiss: {
            pendingEnrollmentToken = nil
            refreshLocalVoiceprint()
        }) {
            VoiceprintEnrollmentSheet(
                store: store,
                voiceprintStore: voiceprintStore,
                preserveToken: pendingEnrollmentToken
            ) { profile in
                enrolledVoiceprint = profile
            }
        }
        .confirmationDialog(
            "Clear Local Voiceprint?",
            isPresented: $showingClearVoiceprintConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Local Voiceprint", role: .destructive) {
                try? voiceprintStore.clearPrimary()
                refreshLocalVoiceprint()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes your on-device voiceprint embedding from local secure storage. Voiceprints are stored on this device only and are never uploaded.")
        }
        .confirmationDialog(
            "Delete All Downloaded Voice Models?",
            isPresented: $showingClearModelsConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Model Cache", role: .destructive) {
                try? downloadManager.removeAllModels()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Frees local disk space and reverts neural tiers to the built-in Standard fallback until re-downloaded.")
        }
    }

    // MARK: - Subviews

    private var hiResBypassBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "music.note.list")
                .foregroundStyle(.indigo)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Hi-Res / Music Hi-Fi Auto-Bypass Active")
                    .font(.subheadline.weight(.semibold))
                Text("Neural 3A, BVC, and Post-VAD AGC are automatically bypassed to preserve stereo dynamic range. Your selected voice tier (\(preferences.voiceEnhancementTier.displayName)) is preserved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Hi-Res Auto-Bypass Active. Neural voice processing is bypassed while Hi-Res Audio or Music Hi-Fi mode is enabled.")
    }

    private var rtfDegradedBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Switched to Standard Fallback (RTF > 0.5)")
                        .font(.subheadline.weight(.semibold))
                    Text(effectiveRuntimeState.statusMessage ?? "On-device neural processing exceeded real-time budget. Audio continues smoothly with Standard fallback.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                Button("Retry \(preferences.voiceEnhancementTier.displayName)") {
                    InteractionFeedback.action()
                    dismissedDegradedBanner = false
                    onRetryDegraded?()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Keep Standard") {
                    InteractionFeedback.cancel()
                    preferences.voiceEnhancementTier = .standard
                    dismissedDegradedBanner = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice_ai_rtf_degraded_banner")
    }

    private var tierPickerBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Voice Enhancement Tier", selection: $preferences.voiceEnhancementTier) {
                ForEach(VoiceEnhancementTier.allCases) { tier in
                    Text(tier.displayName).tag(tier)
                }
            }
            .disabled(isBypassedForHiRes)
            .accessibilityIdentifier("voice_ai_tier_picker")

            VStack(spacing: 6) {
                ForEach(VoiceEnhancementTier.allCases) { tier in
                    tierRow(for: tier)
                }
            }
        }
    }

    private func tierRow(for tier: VoiceEnhancementTier) -> some View {
        let isSelected = preferences.voiceEnhancementTier == tier
        let badge = VoiceEnhancementUIFormatting.tierBadge(
            for: tier,
            isBypassedForHiRes: isBypassedForHiRes,
            hasRequiredModels: downloadManager.hasRequiredModels(for: tier),
            hasLocalVoiceprint: enrolledVoiceprint != nil,
            runtimeState: effectiveRuntimeState
        )

        return Button {
            guard !isBypassedForHiRes else { return }
            InteractionFeedback.action()
            preferences.voiceEnhancementTier = tier
            dismissedDegradedBanner = false
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(tier.displayName)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                        Spacer()
                        Label(badge.label, systemImage: badge.systemImage)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(badgeBackgroundColor(for: badge), in: Capsule())
                            .foregroundStyle(badgeForegroundColor(for: badge))
                    }
                    Text(tier.shortDescription)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.06), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(isBypassedForHiRes)
        .accessibilityLabel("\(tier.displayName), \(badge.accessibilitySummary)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("voice_ai_tier_row_\(tier.rawValue)")
    }

    private var aecTelemetryDiagnosticRow: some View {
        let presentation = VoiceEnhancementUIFormatting.aecTelemetryPresentation(
            for: effectiveRuntimeState,
            isBypassedForHiRes: isBypassedForHiRes
        )
        let accent: Color = presentation.isWarning
            ? .orange
            : (presentation.isHardwareVerified ? .green : .secondary)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: presentation.systemImage)
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
                Text(presentation.statusLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text(presentation.erleLabel)
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                Text(presentation.badgeLabel)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (presentation.isHardwareVerified ? Color.green : Color.secondary).opacity(0.14),
                        in: Capsule()
                    )
                    .foregroundStyle(presentation.isHardwareVerified ? Color.green : Color.secondary)
            }
            Text(presentation.detailSummary)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(presentation.isWarning ? Color.orange.opacity(0.10) : Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    presentation.isWarning ? Color.orange.opacity(0.30) : Color.primary.opacity(0.06),
                    lineWidth: 1
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(presentation.statusLabel), \(presentation.erleLabel), \(presentation.badgeLabel). \(presentation.detailSummary)")
        .accessibilityIdentifier("voice_ai_aec_telemetry_row")
    }

    private var voiceprintManagementRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: enrolledVoiceprint != nil ? "person.wave.2.fill" : "person.wave.2")
                    .foregroundStyle(enrolledVoiceprint != nil ? .green : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Local Voiceprint (BVC L2a / L2b)")
                        .font(.subheadline.weight(.medium))
                    Text(VoiceEnhancementUIFormatting.voiceprintStatusSummary(enrolledVoiceprint))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 10) {
                Button {
                    InteractionFeedback.action()
                    pendingEnrollmentToken = store.beginVADOnboardingHandoff()
                    store.releaseAudioLease(.inputSettings)
                    showingEnrollmentSheet = true
                } label: {
                    Label(
                        enrolledVoiceprint == nil ? "Enroll Voiceprint (5–10s)" : "Re-Enroll Voiceprint",
                        systemImage: "mic.badge.plus"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityIdentifier("voice_ai_enroll_voiceprint_button")

                if enrolledVoiceprint != nil {
                    Button(role: .destructive) {
                        InteractionFeedback.cancel()
                        showingClearVoiceprintConfirmation = true
                    } label: {
                        Label("Clear Local Voiceprint", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("voice_ai_clear_voiceprint_button")
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var modelManagerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("On-Demand Voice Models")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("Cache: \(VoiceEnhancementUIFormatting.formattedByteCount(downloadManager.totalDiskUsageBytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                if downloadManager.totalDiskUsageBytes > 0 {
                    Button("Clear Cache", role: .destructive) {
                        showingClearModelsConfirmation = true
                    }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                }
            }

            ForEach(downloadManager.manifest.models) { spec in
                modelRow(for: spec)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Custom Model Mirror URL (Optional HTTPS)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("https://models.example.invalid/mumbo/voice/v1/", text: $mirrorDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.URL)
                        #endif
                        .accessibilityLabel("Custom HTTPS Model Mirror URL")

                    Button("Apply") {
                        applyMirrorDraft()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if !preferences.voiceModelMirrorURL.isEmpty || !mirrorDraft.isEmpty {
                        Button("Reset") {
                            mirrorDraft = ""
                            mirrorValidationError = nil
                            preferences.voiceModelMirrorURL = ""
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
                if let mirrorValidationError {
                    Text(mirrorValidationError)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func modelRow(for spec: VoiceModelSpec) -> some View {
        let status = downloadManager.statuses[spec.id] ?? (spec.isBundledBuiltin ? .builtin : .notDownloaded)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(spec.displayName)
                        .font(.caption.weight(.semibold))
                    Text("\(VoiceEnhancementUIFormatting.formattedByteCount(spec.sizeBytes)) • \(status.displayLabel)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()

                switch status {
                case .builtin:
                    Text("Built-in")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                case .notDownloaded, .failed:
                    Button("Download") {
                        InteractionFeedback.action()
                        let customMirror = preferences.voiceModelMirrorURL.isEmpty ? nil : preferences.voiceModelMirrorURL
                        Task {
                            _ = try? await downloadManager.downloadModel(spec, customMirrorBaseURL: customMirror)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                case .downloading:
                    Button("Cancel") {
                        InteractionFeedback.cancel()
                        downloadManager.cancelDownload(modelID: spec.id)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                case .verifying:
                    ProgressView()
                        .controlSize(.small)
                case .installed:
                    Button(role: .destructive) {
                        InteractionFeedback.cancel()
                        try? downloadManager.removeModel(modelID: spec.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Delete \(spec.displayName)")
                }
            }

            if case let .downloading(progress, received, total) = status {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                Text("\(VoiceEnhancementUIFormatting.formattedByteCount(received)) / \(VoiceEnhancementUIFormatting.formattedByteCount(max(total, spec.sizeBytes)))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if case let .failed(message) = status {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Helpers

    private func refreshLocalVoiceprint() {
        enrolledVoiceprint = try? voiceprintStore.loadPrimary()
    }

    private func applyMirrorDraft() {
        let trimmed = mirrorDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            preferences.voiceModelMirrorURL = ""
            mirrorValidationError = nil
            return
        }
        if VoiceModelValidation.isValidHTTPSMirrorURL(trimmed) {
            preferences.voiceModelMirrorURL = trimmed
            mirrorValidationError = nil
        } else {
            mirrorValidationError = "Mirror URL must start with https:// and contain no embedded credentials."
        }
    }

    private func badgeBackgroundColor(for badge: VoiceEnhancementTierBadge) -> Color {
        switch badge {
        case .builtin: return Color.secondary.opacity(0.14)
        case .ready: return Color.green.opacity(0.16)
        case .notDownloaded: return Color.blue.opacity(0.14)
        case .voiceprintRequired: return Color.orange.opacity(0.16)
        case .bypassedHiRes: return Color.indigo.opacity(0.16)
        case .degradedFallback: return Color.orange.opacity(0.20)
        }
    }

    private func badgeForegroundColor(for badge: VoiceEnhancementTierBadge) -> Color {
        switch badge {
        case .builtin: return .secondary
        case .ready: return .green
        case .notDownloaded: return .blue
        case .voiceprintRequired: return .orange
        case .bypassedHiRes: return .indigo
        case .degradedFallback: return .orange
        }
    }
}
