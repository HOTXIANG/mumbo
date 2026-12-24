import Foundation
import MumboCore
import SwiftUI

/// Sheet exposing redacted SFrame E2EE status, key configuration, rotation, ratcheting,
/// and 409 fail-closed policy conflict errors.
/// Secret input stays strictly transient in local view state and is cleared on submit/dismiss.
public struct E2EESettingsSheet: View {
    @ObservedObject var store: MumboSessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedMode: E2EEMode = .sframeSharedKey
    @State private var rawKeyEncoding: RawKeyEncoding = .hex
    @State private var keyIndex: Int32 = 0
    @State private var secretInput: String = ""
    @State private var localValidationError: String?
    @State private var isWorking: Bool = false

    private enum RawKeyEncoding: String, CaseIterable, Identifiable {
        case hex = "Hex"
        case base64 = "Base64"
        var id: String { rawValue }
    }

    public init(store: MumboSessionStore) {
        self.store = store
    }

    private var statusColor: Color {
        switch store.e2eeStatus.state {
        case .active: return .green
        case .keyMismatch: return .orange
        case .error: return .red
        case .disabled: return .secondary
        }
    }

    private var statusLabel: String {
        switch store.e2eeStatus.state {
        case .active: return "Active (Encrypted)"
        case .keyMismatch: return "Key Mismatch / Missing Key"
        case .error: return "Error"
        case .disabled: return "Disabled"
        }
    }

    private var activeChannelRequiresE2EE: Bool {
        store.activeChannel()?.isE2EEEnabled == true
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Current Status") {
                    LabeledContent("State") {
                        Label(statusLabel, systemImage: store.e2eeStatus.state == .active ? "lock.shield.fill" : "lock.open")
                            .foregroundStyle(statusColor)
                            .font(.subheadline.weight(.semibold))
                    }
                    LabeledContent("Enabled", value: store.e2eeStatus.enabled ? "Yes" : "No")
                    LabeledContent("Mode", value: store.e2eeStatus.mode.rawValue)
                    LabeledContent("KDF", value: store.e2eeStatus.kdf.rawValue.uppercased())
                    LabeledContent("Key Index", value: "\(store.e2eeStatus.keyIndex)")
                    LabeledContent("Epoch", value: "\(store.e2eeStatus.epoch)")
                    if let epochID = store.e2eeStatus.epochID, !epochID.isEmpty {
                        LabeledContent("Epoch ID") {
                            Text(epochID)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                    if let fingerprint = store.e2eeStatus.forwardSecrecyFingerprint, !fingerprint.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Forward-Secrecy Verification Fingerprint", systemImage: "checkmark.shield")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(fingerprint)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                    if let reason = store.e2eeStatus.lastRotationReason {
                        LabeledContent("Last Rotation", value: reason.rawValue)
                    }
                    if store.e2eeStatus.peerCount > 0 {
                        LabeledContent("Verified Ephemeral Peers", value: "\(store.e2eeStatus.peerCount)")
                    }

                    if activeChannelRequiresE2EE {
                        Label("This channel requires SFrame E2EE by server policy.", systemImage: "shield.lefthalf.filled")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let error = store.e2eeStatus.error, !error.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(
                                store.e2eeStatus.errorCode.map { "Policy / E2EE Error (\($0))" } ?? "E2EE Error",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }

                if store.e2eeStatus.state == .keyMismatch {
                    Section("Key Mismatch Recovery") {
                        Label(
                            "Active frames could not be decrypted with the current epoch key. Rotate to a fresh ephemeral epoch key to recover without persisting raw keys to disk.",
                            systemImage: "exclamationmark.shield.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)

                        HStack {
                            Button {
                                recoverMismatch()
                            } label: {
                                Label("Recover / Rotate Epoch Key", systemImage: "arrow.clockwise.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .disabled(isWorking)

                            Button {
                                startForwardSecrecySession()
                            } label: {
                                Label("New Ephemeral Session", systemImage: "key.fill")
                            }
                            .buttonStyle(.bordered)
                            .disabled(isWorking)
                        }
                    }
                }

                Section("Configure / Rotate Key") {
                    Picker("Mode", selection: $selectedMode) {
                        Text("Shared Passphrase (PBKDF2)").tag(E2EEMode.sframeSharedKey)
                        Text("Ratchet Raw Key (HKDF)").tag(E2EEMode.sframeRatchet)
                    }

                    if selectedMode == .sframeRatchet {
                        Picker("Key Encoding", selection: $rawKeyEncoding) {
                            ForEach(RawKeyEncoding.allCases) { encoding in
                                Text(encoding.rawValue).tag(encoding)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Stepper("Key Index: \(keyIndex)", value: $keyIndex, in: 0...15)

                    SecureField(
                        selectedMode == .sframeSharedKey
                            ? "Shared passphrase (min 16 UTF-8 bytes)"
                            : "Raw 256-bit key (\(rawKeyEncoding.rawValue))",
                        text: $secretInput
                    )
                    .textFieldStyle(.roundedBorder)

                    Text(
                        selectedMode == .sframeSharedKey
                            ? "PBKDF2 derives an SFrame shared key from the passphrase. Never logged or stored on disk."
                            : "HKDF expects raw key bytes (at least 32 bytes for AES-256-GCM). Never logged or stored on disk."
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                    if let localValidationError {
                        Text(localValidationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    HStack {
                        Button("Configure E2EE") {
                            configure()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isWorking)

                        Button("Rotate Key") {
                            rotate()
                        }
                        .buttonStyle(.bordered)
                        .disabled(isWorking || !store.e2eeStatus.enabled || secretInput.isEmpty)
                    }

                    if selectedMode == .sframeRatchet {
                        Button {
                            startForwardSecrecySession()
                        } label: {
                            Label("Generate Ephemeral Forward-Secrecy Epoch (RAM-Only)", systemImage: "sparkles")
                        }
                        .buttonStyle(.bordered)
                        .disabled(isWorking)
                    }
                }

                Section("Key Lifecycle") {
                    Button {
                        ratchet()
                    } label: {
                        Label("Ratchet Key Forward (HKDF)", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(isWorking || !store.e2eeStatus.enabled)

                    Button(role: .destructive) {
                        clearKeys()
                    } label: {
                        Label("Clear In-Memory Keys", systemImage: "trash")
                    }
                    .disabled(isWorking)
                }

                Section("Fail-Closed Server Policies") {
                    VStack(alignment: .leading, spacing: 6) {
                        policyRow(
                            code: MumboE2EEPolicyError.incompatibleGrantCode,
                            description: "Privileged agent/recorder tokens cannot join E2EE channels."
                        )
                        policyRow(
                            code: MumboE2EEPolicyError.agentForbiddenCode,
                            description: "AI agent dispatch is blocked on E2EE channels."
                        )
                        policyRow(
                            code: MumboE2EEPolicyError.recordingForbiddenCode,
                            description: "Egress recording is blocked on E2EE channels."
                        )
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("SFrame E2EE")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        wipeSecretInput()
                        dismiss()
                    }
                }
            }
            .onAppear {
                if store.e2eeStatus.mode != .none {
                    selectedMode = store.e2eeStatus.mode
                } else if let channelMode = store.activeChannel()?.effectiveE2EEMode, channelMode != .none {
                    selectedMode = channelMode
                }
                keyIndex = store.e2eeStatus.keyIndex
            }
            .onDisappear {
                wipeSecretInput()
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 500)
        #endif
    }

    private func policyRow(code: String, description: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("409 \(code)")
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(.orange)
            Text(description)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func decodeSecretBytes() -> [UInt8]? {
        localValidationError = nil
        let trimmed = secretInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if selectedMode == .sframeSharedKey {
            return Array(trimmed.utf8)
        }
        switch rawKeyEncoding {
        case .hex:
            guard var data = Self.decodeHex(trimmed) else {
                localValidationError = "Invalid hex key. Provide an even number of hexadecimal characters."
                return nil
            }
            defer { MumboE2EEKeyMaterial.secureZero(&data) }
            return [UInt8](data)
        case .base64:
            guard var data = Data(base64Encoded: trimmed), !data.isEmpty else {
                localValidationError = "Invalid Base64 key material."
                return nil
            }
            defer { MumboE2EEKeyMaterial.secureZero(&data) }
            return [UInt8](data)
        }
    }

    private func configure() {
        let hadInput = !secretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var rawBytes = decodeSecretBytes()
        wipeSecretInput()
        if hadInput && rawBytes == nil {
            return
        }
        let mode = selectedMode
        let idx = keyIndex
        let config = MumboE2EEConfiguration.forMode(mode)
        var initialKey: MumboE2EEKeyMaterial?
        if rawBytes != nil {
            defer {
                if rawBytes != nil {
                    var toWipe = rawBytes!
                    rawBytes = nil
                    MumboE2EEKeyMaterial.secureZero(&toWipe)
                }
            }
            let required = config.minimumKeyByteCount
            guard rawBytes!.count >= required else {
                localValidationError = config.keyDerivationAlgorithm == .pbkdf2
                    ? "Passphrase must be at least \(required) UTF-8 bytes."
                    : "Raw HKDF key must be at least \(required) bytes."
                return
            }
            do {
                initialKey = try MumboE2EEKeyMaterial(
                    keyBytes: rawBytes!,
                    keyIndex: idx,
                    epoch: 0,
                    mode: config.mode,
                    keyRingSize: config.keyRingSize
                )
            } catch {
                localValidationError = error.localizedDescription
                return
            }
        }
        isWorking = true
        Task {
            defer {
                initialKey?.zeroize()
                isWorking = false
            }
            _ = await store.configureE2EE(config, initialKey: initialKey)
        }
    }

    private func rotate() {
        guard var rawBytes = decodeSecretBytes() else {
            if localValidationError == nil {
                localValidationError = "Enter a passphrase or raw key before rotating."
            }
            return
        }
        wipeSecretInput()
        let required = store.e2eeStatus.enabled
            ? MumboE2EEConfiguration.forMode(store.e2eeStatus.mode).minimumKeyByteCount
            : MumboE2EEConfiguration.forMode(selectedMode).minimumKeyByteCount
        guard rawBytes.count >= required else {
            MumboE2EEKeyMaterial.secureZero(&rawBytes)
            localValidationError = (selectedMode == .sframeSharedKey)
                ? "Passphrase must be at least \(required) UTF-8 bytes."
                : "Raw HKDF key must be at least \(required) bytes."
            return
        }
        let idx = keyIndex
        let box = OneShotSecretBuffer(rawBytes)
        MumboE2EEKeyMaterial.secureZero(&rawBytes)
        isWorking = true
        Task {
            defer {
                box.zeroize()
                isWorking = false
            }
            _ = await store.rotateE2EEKey(keyData: box.takeAsData(), keyIndex: idx)
        }
    }

    private func ratchet() {
        isWorking = true
        let idx = keyIndex
        Task {
            defer { isWorking = false }
            _ = await store.ratchetE2EEKey(keyIndex: idx)
        }
    }

    private func clearKeys() {
        wipeSecretInput()
        isWorking = true
        Task {
            defer { isWorking = false }
            await store.clearE2EEKeys()
        }
    }

    private func recoverMismatch() {
        wipeSecretInput()
        isWorking = true
        Task {
            defer { isWorking = false }
            _ = await store.recoverE2EEKeyMismatch()
        }
    }

    private func startForwardSecrecySession() {
        wipeSecretInput()
        isWorking = true
        Task {
            defer { isWorking = false }
            _ = await store.enableForwardSecrecyEpoch()
        }
    }

    private func wipeSecretInput() {
        secretInput = ""
    }

    private static func decodeHex(_ hex: String) -> Data? {
        let clean = hex.replacingOccurrences(of: " ", with: "")
        guard !clean.isEmpty, clean.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return Data(bytes)
    }
}

/// Single-owner transient byte buffer wiped deterministically via `memset_s`.
private final class OneShotSecretBuffer: @unchecked Sendable {
    private var bytes: [UInt8]

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    func takeAsData() -> Data {
        defer { zeroize() }
        return Data(bytes)
    }

    func zeroize() {
        MumboE2EEKeyMaterial.secureZero(&bytes)
        bytes.removeAll(keepingCapacity: false)
    }

    deinit {
        zeroize()
    }
}
