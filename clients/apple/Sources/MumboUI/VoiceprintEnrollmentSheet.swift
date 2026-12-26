import Combine
import MumboCore
import SwiftUI

// MARK: - Voiceprint Enrollment State Machine (5–10s Effective Speech, Zero Raw Audio Disk Writes)

/// Lifecycle phases for on-device local voiceprint enrollment.
public enum VoiceprintEnrollmentPhase: Equatable, Sendable {
    case intro
    case recording
    case processing
    case completed(MumboVoiceprintProfile)
    case failed(String)
}

/// Offline-testable state machine managing 5–10 second effective speech capture, SNR checks,
/// transient in-memory PCM buffering (zero disk writes), and local embedding persistence.
@MainActor
public final class VoiceprintEnrollmentController: ObservableObject {
    public static let minValidSpeechSeconds: Double = MumboVoiceprintProfile.minEnrolledDurationSeconds
    public static let maxValidSpeechSeconds: Double = MumboVoiceprintProfile.maxEnrolledDurationSeconds
    public static let durationEpsilon: Double = 1e-6
    public static let defaultSpeechLevelThreshold: Float = 0.08
    public static let defaultMaxAmbientNoiseFloor: Float = 0.28

    @Published public private(set) var phase: VoiceprintEnrollmentPhase = .intro
    @Published public private(set) var accumulatedSpeechSeconds: Double = 0.0
    @Published public private(set) var liveLevel: Float = 0.0
    @Published public private(set) var isSpeechActive: Bool = false
    @Published public private(set) var snrWarningMessage: String?

    public let speechLevelThreshold: Float
    public let maxAmbientNoiseFloor: Float

    /// Strictly in-memory transient sample buffer; zeroed and cleared on completion or cancel.
    private var temporarySamples: [Float] = []

    public init(
        speechLevelThreshold: Float = defaultSpeechLevelThreshold,
        maxAmbientNoiseFloor: Float = defaultMaxAmbientNoiseFloor
    ) {
        self.speechLevelThreshold = speechLevelThreshold
        self.maxAmbientNoiseFloor = maxAmbientNoiseFloor
    }

    public var progress: Double {
        min(1.0, max(0.0, accumulatedSpeechSeconds / Self.maxValidSpeechSeconds))
    }

    public var canCompleteEarly: Bool {
        accumulatedSpeechSeconds + Self.durationEpsilon >= Self.minValidSpeechSeconds
    }

    public var hasBufferedSamples: Bool {
        !temporarySamples.isEmpty
    }

    public func startRecording() {
        clearTemporaryBuffer()
        accumulatedSpeechSeconds = 0.0
        liveLevel = 0.0
        isSpeechActive = false
        snrWarningMessage = nil
        phase = .recording
    }

    /// Ingests one live microphone level sample during `.recording`.
    /// Returns `true` when `maxValidSpeechSeconds` (10.0s) is reached and enrollment should auto-finalize.
    @discardableResult
    public func ingestSample(
        normalizedLevel: Float,
        deltaSeconds: Double,
        ambientNoiseFloor: Float = 0.0,
        pcmChunk: [Float] = []
    ) -> Bool {
        guard case .recording = phase else { return false }
        let safeLevel = normalizedLevel.isFinite ? max(0.0, min(1.0, normalizedLevel)) : 0.0
        let safeDelta = deltaSeconds.isFinite ? max(0.0, min(1.0, deltaSeconds)) : 0.0
        let safeNoise = ambientNoiseFloor.isFinite ? max(0.0, min(1.0, ambientNoiseFloor)) : 0.0

        liveLevel = safeLevel

        if safeNoise > maxAmbientNoiseFloor {
            snrWarningMessage = "Background noise is too high. Move closer to your microphone or quiet the room."
            isSpeechActive = false
            return false
        }

        snrWarningMessage = nil
        if safeLevel >= speechLevelThreshold {
            isSpeechActive = true
            let nextAccumulated = accumulatedSpeechSeconds + safeDelta
            if nextAccumulated + Self.durationEpsilon >= Self.maxValidSpeechSeconds {
                accumulatedSpeechSeconds = Self.maxValidSpeechSeconds
            } else {
                accumulatedSpeechSeconds = nextAccumulated
            }
            if !pcmChunk.isEmpty {
                // Cap in-memory buffer to prevent unbounded growth (max ~16,384 feature floats).
                if temporarySamples.count < 16_384 {
                    temporarySamples.append(contentsOf: pcmChunk.prefix(16_384 - temporarySamples.count))
                }
            } else if temporarySamples.count < 16_384 {
                temporarySamples.append(safeLevel)
            }
        } else {
            isSpeechActive = false
        }

        return accumulatedSpeechSeconds + Self.durationEpsilon >= Self.maxValidSpeechSeconds
    }

    /// Computes local embedding from transient RAM buffer, persists to `voiceprintStore`,
    /// and zeroes/releases all raw samples immediately.
    @discardableResult
    public func completeEnrollment(
        using voiceprintStore: any MumboVoiceprintStore,
        profileID: String = MumboVoiceprintProfile.defaultProfileID
    ) -> MumboVoiceprintProfile? {
        guard accumulatedSpeechSeconds + Self.durationEpsilon >= Self.minValidSpeechSeconds else {
            phase = .failed("Please speak clearly for at least \(Int(Self.minValidSpeechSeconds)) seconds before finishing.")
            clearTemporaryBuffer()
            return nil
        }

        phase = .processing
        let embedding = MumboVoiceprintProfile.computeLocalEmbedding(fromNormalizedPCMFrames: temporarySamples)
        clearTemporaryBuffer()

        let hasNonZeroEnergy = embedding.contains { abs($0) > 1e-6 }
        guard hasNonZeroEnergy else {
            phase = .failed("Could not extract a clear voiceprint. Please check your microphone and try again.")
            return nil
        }

        let profile = MumboVoiceprintProfile(
            profileID: profileID,
            embedding: embedding,
            enrolledDurationSeconds: accumulatedSpeechSeconds
        )

        do {
            try voiceprintStore.save(profile)
            phase = .completed(profile)
            return profile
        } catch {
            phase = .failed(error.localizedDescription)
            return nil
        }
    }

    public func fail(message: String) {
        clearTemporaryBuffer()
        isSpeechActive = false
        liveLevel = 0.0
        phase = .failed(message)
    }

    /// Cancels enrollment and immediately wipes all transient in-memory PCM samples.
    public func cancel() {
        clearTemporaryBuffer()
        accumulatedSpeechSeconds = 0.0
        liveLevel = 0.0
        isSpeechActive = false
        snrWarningMessage = nil
        phase = .intro
    }

    private func clearTemporaryBuffer() {
        if !temporarySamples.isEmpty {
            for i in temporarySamples.indices {
                temporarySamples[i] = 0.0
            }
            temporarySamples.removeAll(keepingCapacity: false)
        }
    }
}

// MARK: - SwiftUI Enrollment Sheet (macOS 14+ & iOS 17+, Light & Dark, VoiceOver)

/// Guided 5–10 second local voiceprint enrollment sheet modeled after `VADOnboardingView`'s
/// strict audio-lease lifecycle safety (acquires microphone only while visible, releases on dismiss,
/// never writes raw audio to disk, and never uploads embeddings).
public struct VoiceprintEnrollmentSheet: View {
    @ObservedObject var store: MumboSessionStore
    private let voiceprintStore: any MumboVoiceprintStore
    public let preserveToken: MumboAudioPreserveToken?
    public let onEnrolled: ((MumboVoiceprintProfile) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = VoiceprintEnrollmentController()
    @State private var didConsumeToken = false
    @State private var isSheetVisible = false
    @State private var permissionErrorMessage: String?

    private static let guidedPrompt =
        "“Mumbo keeps my voice clear and private on this device, filtering background chatter while preserving natural speech.”"

    @MainActor
    public init(
        store: MumboSessionStore,
        voiceprintStore: any MumboVoiceprintStore = MumboKeychainVoiceprintStore(),
        preserveToken: MumboAudioPreserveToken? = nil,
        onEnrolled: ((MumboVoiceprintProfile) -> Void)? = nil
    ) {
        self.store = store
        self.voiceprintStore = voiceprintStore
        self.preserveToken = preserveToken
        self.onEnrolled = onEnrolled
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                headerSection
                privacyCard

                if let permissionErrorMessage {
                    errorBanner(permissionErrorMessage)
                }

                contentForPhase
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
            isSheetVisible = true
            activateLeaseIfNeeded()
        }
        .onDisappear {
            isSheetVisible = false
            controller.cancel()
            store.exitVADOnboarding(unconsumedToken: didConsumeToken ? nil : preserveToken)
            didConsumeToken = false
        }
        .task(id: controller.phase) {
            guard case .recording = controller.phase else { return }
            while !Task.isCancelled && isSheetVisible {
                try? await Task.sleep(nanoseconds: 50_000_000) // 20 Hz polling
                if Task.isCancelled || !isSheetVisible { break }
                let reachedMax = controller.ingestSample(
                    normalizedLevel: store.audioTelemetry.localAudioLevel,
                    deltaSeconds: 0.05
                )
                if reachedMax {
                    if let profile = controller.completeEnrollment(using: voiceprintStore) {
                        onEnrolled?(profile)
                    }
                    break
                }
            }
        }
    }

    // MARK: - Sections

    private var headerSection: some View {
        VStack(spacing: 8) {
            Image(systemName: "person.wave.2.fill")
                .font(.system(size: 38, weight: .semibold))
                .foregroundStyle(.indigo)
                .accessibilityHidden(true)

            Text("Local Voiceprint Enrollment")
                .font(.system(.title2, design: .rounded, weight: .bold))

            Text("Read the short phrase below for 5–10 seconds so Mumbo can lock onto your voice and suppress nearby speakers.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private var privacyCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Device-Only Biometric Privacy")
                    .font(.caption.weight(.semibold))
                Text("Your voiceprint vector is stored locally in Apple Keychain (ThisDeviceOnly, excluded from iCloud Backup). Raw audio is never saved to disk or uploaded.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var contentForPhase: some View {
        switch controller.phase {
        case .intro:
            VStack(spacing: 14) {
                liveMeterCard

                HStack(spacing: 12) {
                    Button("Cancel") {
                        InteractionFeedback.cancel()
                        controller.cancel()
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        InteractionFeedback.action()
                        controller.startRecording()
                    } label: {
                        Text("Start Enrollment")
                            .font(.headline)
                            .frame(minWidth: 160)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                    .controlSize(.large)
                    .disabled(permissionErrorMessage != nil)
                    .accessibilityIdentifier("voiceprint_start_button")
                }
            }

        case .recording:
            VStack(spacing: 16) {
                progressRing

                Text(Self.guidedPrompt)
                    .font(.body.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(14)
                    .frame(maxWidth: .infinity)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                liveMeterCard

                if let snrWarning = controller.snrWarningMessage {
                    errorBanner(snrWarning)
                }

                HStack(spacing: 12) {
                    Button("Cancel") {
                        InteractionFeedback.cancel()
                        controller.cancel()
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        InteractionFeedback.action()
                        if let profile = controller.completeEnrollment(using: voiceprintStore) {
                            onEnrolled?(profile)
                        }
                    } label: {
                        Text(controller.canCompleteEarly ? "Finish Now" : "Keep Speaking…")
                            .font(.headline)
                            .frame(minWidth: 150)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                    .controlSize(.large)
                    .disabled(!controller.canCompleteEarly)
                    .accessibilityIdentifier("voiceprint_finish_button")
                }
            }

        case .processing:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Computing local voiceprint embedding…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 24)

        case let .completed(profile):
            VStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)

                Text("Voiceprint Saved Locally")
                    .font(.headline)

                Text("Captured \(String(format: "%.1f", profile.enrolledDurationSeconds))s of clean speech. Raw recording discarded from memory.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button("Done") {
                    InteractionFeedback.action()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .clipShape(Capsule())
                .controlSize(.large)
                .accessibilityIdentifier("voiceprint_done_button")
            }
            .padding(.vertical, 12)

        case let .failed(message):
            VStack(spacing: 14) {
                errorBanner(message)

                HStack(spacing: 12) {
                    Button("Cancel") {
                        InteractionFeedback.cancel()
                        controller.cancel()
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button("Try Again") {
                        InteractionFeedback.action()
                        controller.startRecording()
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                    .controlSize(.large)
                }
            }
        }
    }

    private var progressRing: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.10), lineWidth: 10)
            Circle()
                .trim(from: 0, to: controller.progress)
                .stroke(
                    controller.canCompleteEarly ? Color.green : Color.indigo,
                    style: StrokeStyle(lineWidth: 10, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.12), value: controller.progress)

            VStack(spacing: 2) {
                Text(String(format: "%.1fs", controller.accumulatedSpeechSeconds))
                    .font(.title2.monospacedDigit().weight(.bold))
                Text(controller.canCompleteEarly ? "Ready (max 10s)" : "Min 5.0s")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 116, height: 116)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Voiceprint capture progress")
        .accessibilityValue("\(String(format: "%.1f", controller.accumulatedSpeechSeconds)) of 10 seconds")
    }

    private var liveMeterCard: some View {
        VoiceprintLiveMeterCard(
            audioTelemetry: store.audioTelemetry,
            isSpeechActive: controller.isSpeechActive,
            speechLevelThreshold: controller.speechLevelThreshold
        )
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Lease Lifecycle (Mirrors VADOnboardingView)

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
            permissionErrorMessage = "Microphone access is denied. Enable Microphone permission in System Settings to enroll your local voiceprint."
        case .restricted:
            didConsumeToken = false
            permissionErrorMessage = "Microphone access is restricted by system policy."
        case .undetermined:
            permissionErrorMessage = nil
            Task { @MainActor in
                do {
                    try await store.enterVADOnboardingWithPermissionCheck(preserveToken: preserveToken)
                    if !isSheetVisible {
                        store.exitVADOnboarding(unconsumedToken: nil)
                        return
                    }
                    didConsumeToken = (preserveToken != nil)
                    permissionErrorMessage = nil
                } catch MumboAudioSessionError.microphonePermissionDenied {
                    didConsumeToken = false
                    if isSheetVisible {
                        permissionErrorMessage = "Microphone access was denied. Enable Microphone permission in System Settings to enroll your local voiceprint."
                    }
                } catch {
                    didConsumeToken = false
                    if isSheetVisible {
                        permissionErrorMessage = error.localizedDescription
                    }
                }
            }
        }
    }
}

private struct VoiceprintLiveMeterCard: View {
    @ObservedObject var audioTelemetry: MumboAudioTelemetryStore
    let isSpeechActive: Bool
    let speechLevelThreshold: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Microphone Level")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(isSpeechActive ? "Speech Detected" : "Listening…")
                    .font(.caption2)
                    .foregroundStyle(isSpeechActive ? .green : .secondary)
            }
            AudioBarView(
                level: audioTelemetry.localAudioLevel,
                lower: speechLevelThreshold,
                upper: max(speechLevelThreshold + 0.12, 0.25),
                height: 20
            )
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }
}
