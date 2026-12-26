import MumboCore
import SwiftUI

/// First-run and re-launchable VAD Onboarding Wizard modeled after NeoMumble's
/// `VADOnboardingSplashView` (`docs/ui-reference/neomumble/screenshots/iphone-vad-onboarding-dark.png`).
///
/// Audio lifecycle safety:
/// - Never runs automatically on cold Welcome screen; only acquires `.vadOnboarding` while presented.
/// - Consumes an optional `5s` preserve token from `AudioSettingsView` / `PreferencesView`
///   for seamless local monitor handoff without stop/start glitching.
/// - Always releases `.vadOnboarding` and cancels any unconsumed preserve token on dismiss.
public struct VADOnboardingView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    public let preserveToken: MumboAudioPreserveToken?
    public let onComplete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var didConsumeToken = false
    @State private var didFinishOnboarding = false
    @State private var isViewVisible = false
    @State private var permissionErrorMessage: String?

    public init(
        store: MumboSessionStore,
        preferences: MumboPreferencesStore? = nil,
        preserveToken: MumboAudioPreserveToken? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        self.store = store
        self.preferences = preferences ?? store.preferences
        self.preserveToken = preserveToken
        self.onComplete = onComplete
    }

    private var silenceHoldBinding: Binding<Double> {
        Binding(
            get: { Double(preferences.vadSilenceHoldMs) },
            set: { preferences.vadSilenceHoldMs = MumboVADConfiguration.snapSilenceHoldMs(Int($0.rounded())) }
        )
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                headerSection

                if let permissionErrorMessage {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(permissionErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 14) {
                    VADOnboardingLiveMeterRow(
                        audioTelemetry: store.audioTelemetry,
                        lower: preferences.vadLowerThreshold,
                        upper: preferences.vadUpperThreshold
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Silence Below")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: preferences.vadLowerThreshold)) (\(Int((preferences.vadLowerThreshold * 100).rounded()))%)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $preferences.vadLowerThreshold, in: 0.0...0.95)
                            .tint(.indigo)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Speech Above")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: preferences.vadUpperThreshold)) (\(Int((preferences.vadUpperThreshold * 100).rounded()))%)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $preferences.vadUpperThreshold, in: 0.05...1.0)
                            .tint(.indigo)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Silence Hold")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(preferences.vadSilenceHoldMs) ms")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: silenceHoldBinding,
                            in: Double(MumboVADConfiguration.silenceHoldRangeMs.lowerBound)...Double(MumboVADConfiguration.silenceHoldRangeMs.upperBound),
                            step: Double(MumboVADConfiguration.silenceHoldStepMs)
                        )
                        .tint(.indigo)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Input Mic Gain")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(Int(preferences.inputMicGainPercent.rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: $preferences.inputMicGainPercent,
                            in: MumboMicGainLimiter.minPercent...MumboMicGainLimiter.maxPercent,
                            step: 5
                        )
                        .tint(.indigo)
                        if preferences.inputMicGainPercent > 100.0 {
                            Text("Soft limiter engaged above 90% peak to prevent clipping and distortion.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text("Silence Below: input under this level is treated as silence. Speech Above: input over this level opens your mic. Silence Hold: keeps transmitting for this duration after speech drops below Silence Below.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(18)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                )

                HStack(spacing: 12) {
                    Button("Skip") {
                        finishOnboarding()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        InteractionFeedback.action()
                        finishOnboarding()
                    } label: {
                        Text("Continue")
                            .font(.headline)
                            .frame(minWidth: 140)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                    .controlSize(.large)
                }
                .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .mumboScrollEdgeEffect(edges: [.top, .bottom], style: .soft)
        .background(Color.secondarySystemBackground)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 540)
        #endif
        .onAppear {
            isViewVisible = true
            activateLeaseIfNeeded()
        }
        .onDisappear {
            isViewVisible = false
            store.exitVADOnboarding(unconsumedToken: didConsumeToken ? nil : preserveToken)
            didConsumeToken = false
        }
    }

    private var headerSection: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.badge.mic")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.indigo)
                .accessibilityHidden(true)

            Text("Voice Activity Setup")
                .font(.system(.title2, design: .rounded, weight: .bold))
                .foregroundStyle(.primary)

            Text("Tune your voice activity threshold, silence hold, and input gain for clear automatic mic detection.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private func activateLeaseIfNeeded() {
        switch store.microphonePermissionStatus {
        case .granted:
            do {
                try store.enterVADOnboarding(preserveToken: preserveToken)
                didConsumeToken = (preserveToken != nil)
                permissionErrorMessage = nil
            } catch {
                didConsumeToken = false
                permissionErrorMessage = error.localizedDescription
            }
        case .denied:
            didConsumeToken = false
            permissionErrorMessage = "Microphone access is denied. Enable Microphone permission in System Settings → Privacy & Security → Microphone to tune live voice activity."
        case .restricted:
            didConsumeToken = false
            permissionErrorMessage = "Microphone access is restricted by system policy. You can still adjust thresholds manually and continue."
        case .undetermined:
            permissionErrorMessage = nil
            Task { @MainActor in
                do {
                    try await store.enterVADOnboardingWithPermissionCheck(preserveToken: preserveToken)
                    if !isViewVisible {
                        store.exitVADOnboarding(unconsumedToken: nil)
                        return
                    }
                    didConsumeToken = (preserveToken != nil)
                    permissionErrorMessage = nil
                } catch MumboAudioSessionError.microphonePermissionDenied {
                    didConsumeToken = false
                    if isViewVisible {
                        permissionErrorMessage = "Microphone access was denied. Enable Microphone permission in System Settings → Privacy & Security → Microphone to tune live voice activity."
                    }
                } catch MumboAudioSessionError.microphonePermissionRestricted {
                    didConsumeToken = false
                    if isViewVisible {
                        permissionErrorMessage = "Microphone access is restricted by system policy. You can still adjust thresholds manually and continue."
                    }
                } catch {
                    didConsumeToken = false
                    if isViewVisible {
                        permissionErrorMessage = error.localizedDescription
                    }
                }
            }
        }
    }

    private func finishOnboarding() {
        guard !didFinishOnboarding else { return }
        didFinishOnboarding = true
        preferences.hasCompletedVADOnboarding = true
        onComplete?()
        dismiss()
    }
}

private struct VADOnboardingLiveMeterRow: View {
    @ObservedObject var audioTelemetry: MumboAudioTelemetryStore
    let lower: Double
    let upper: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Live Input Level")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: audioTelemetry.localAudioLevel, showInfinityAtFloor: true)) (\(Int((Double(audioTelemetry.localAudioLevel) * 100).rounded()))%)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            AudioBarView(
                level: audioTelemetry.localAudioLevel,
                lower: lower,
                upper: upper,
                height: 24
            )
        }
    }
}
