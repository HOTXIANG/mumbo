import Foundation

// MARK: - VAD Hysteresis Configuration & Gate

/// Normalized configuration for dual-threshold Voice Activity Detection (VAD) hysteresis.
/// Thresholds use the shared logarithmic dBFS scale (`[-60.0 dBFS, 0.0 dBFS]` mapped to `[0.0, 1.0]`).
public struct MumboVADConfiguration: Codable, Equatable, Sendable {
    public static let defaultLowerThreshold: Float = 0.25 // -45 dBFS
    public static let defaultUpperThreshold: Float = 0.50 // -30 dBFS
    public static let defaultHoldDurationSeconds: TimeInterval = 0.35
    public static let defaultMinAttackSamples: Int = 2
    public static let minimumHysteresisGap: Float = 0.05
    public static let maximumInStreamHoldDurationSeconds: TimeInterval = 0.30
    public static let silenceHoldRangeMs: ClosedRange<Int> = 0...300
    public static let silenceHoldStepMs: Int = 10
    public static let defaultSilenceHoldMs: Int = 100

    /// Clamps silence hold duration (milliseconds) to `[0, 300]`.
    public static func clampSilenceHoldMs(_ ms: Int) -> Int {
        min(max(silenceHoldRangeMs.lowerBound, ms), silenceHoldRangeMs.upperBound)
    }

    /// Snaps a silence hold duration (milliseconds) to the nearest `10 ms` step within `[0, 300]`.
    public static func snapSilenceHoldMs(_ ms: Int) -> Int {
        let clamped = clampSilenceHoldMs(ms)
        let step = Double(silenceHoldStepMs)
        let snapped = Int((Double(clamped) / step).rounded() * step)
        return clampSilenceHoldMs(snapped)
    }

    public static let `default` = MumboVADConfiguration()

    public let lowerThreshold: Float
    public let upperThreshold: Float
    public let holdDurationSeconds: TimeInterval
    public let minAttackSamples: Int

    enum CodingKeys: String, CodingKey {
        case lowerThreshold = "lower_threshold"
        case upperThreshold = "upper_threshold"
        case holdDurationSeconds = "hold_duration_seconds"
        case minAttackSamples = "min_attack_samples"
    }

    public init(
        lowerThreshold: Float = defaultLowerThreshold,
        upperThreshold: Float = defaultUpperThreshold,
        holdDurationSeconds: TimeInterval = defaultHoldDurationSeconds,
        minAttackSamples: Int = defaultMinAttackSamples
    ) {
        let clampedLower = Self.clampThreshold(lowerThreshold)
        let clampedUpper = max(clampedLower, Self.clampThreshold(upperThreshold))
        let clampedHold = holdDurationSeconds.isFinite && holdDurationSeconds > 0
            ? holdDurationSeconds
            : 0.0
        let clampedAttack = max(1, minAttackSamples)

        self.lowerThreshold = clampedLower
        self.upperThreshold = clampedUpper
        self.holdDurationSeconds = clampedHold
        self.minAttackSamples = clampedAttack
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let lower = try container.decodeIfPresent(Float.self, forKey: .lowerThreshold)
            ?? Self.defaultLowerThreshold
        let upper = try container.decodeIfPresent(Float.self, forKey: .upperThreshold)
            ?? Self.defaultUpperThreshold
        let hold = try container.decodeIfPresent(TimeInterval.self, forKey: .holdDurationSeconds)
            ?? Self.defaultHoldDurationSeconds
        let attack = try container.decodeIfPresent(Int.self, forKey: .minAttackSamples)
            ?? Self.defaultMinAttackSamples

        self.init(
            lowerThreshold: lower,
            upperThreshold: upper,
            holdDurationSeconds: hold,
            minAttackSamples: attack
        )
    }

    /// Returns a configuration enforcing the in-stream hysteresis contract:
    /// minimum `0.05` gap between `lowerThreshold` and `upperThreshold` within `[0.0, 1.0]`,
    /// and `holdDurationSeconds` clamped to `[0.0, 0.30]`.
    public func clampedForInStreamGating(
        minGap: Float = minimumHysteresisGap,
        maxHoldSeconds: TimeInterval = maximumInStreamHoldDurationSeconds
    ) -> MumboVADConfiguration {
        let safeGap = minGap.isFinite ? min(max(0.0, minGap), 1.0) : Self.minimumHysteresisGap
        let safeMaxHold = maxHoldSeconds.isFinite && maxHoldSeconds > 0
            ? maxHoldSeconds
            : Self.maximumInStreamHoldDurationSeconds

        var lower = Self.clampThreshold(lowerThreshold)
        var upper = Self.clampThreshold(upperThreshold)
        if upper - lower < safeGap {
            if lower + safeGap <= 1.0 {
                upper = lower + safeGap
            } else {
                upper = 1.0
                lower = max(0.0, 1.0 - safeGap)
            }
        }
        let clampedHold = holdDurationSeconds.isFinite
            ? min(max(0.0, holdDurationSeconds), safeMaxHold)
            : 0.0
        return MumboVADConfiguration(
            lowerThreshold: lower,
            upperThreshold: upper,
            holdDurationSeconds: clampedHold,
            minAttackSamples: max(1, minAttackSamples)
        )
    }

    /// Returns a threshold value safely clamped into `[0.0, 1.0]`, mapping non-finite values to `0.0` (or `1.0` for `+infinity`).
    static func clampThreshold(_ value: Float) -> Float {
        guard value.isFinite else {
            return value == .infinity ? 1.0 : 0.0
        }
        return min(max(0.0, value), 1.0)
    }
}

/// Current state of `MumboVADGate`.
public enum MumboVADGateState: Equatable, Sendable {
    case silent
    case attacking(consecutiveFrames: Int)
    case speaking
    case hold(elapsedSeconds: TimeInterval)
}

/// Deterministic, value-type dual-threshold VAD hysteresis gate with attack and hold/hangover timing.
/// Time advances strictly through explicit `deltaSeconds` arguments passed to `update(level:deltaSeconds:)`.
public struct MumboVADGate: Equatable, Sendable {
    public private(set) var configuration: MumboVADConfiguration
    public private(set) var state: MumboVADGateState = .silent

    /// Whether the gate is currently open (transmitting audio).
    public var isOpen: Bool {
        switch state {
        case .speaking, .hold:
            return true
        case .silent, .attacking:
            return false
        }
    }

    public init(configuration: MumboVADConfiguration = .default) {
        self.configuration = configuration
    }

    /// Updates the gate configuration while preserving valid state invariants.
    public mutating func updateConfiguration(_ configuration: MumboVADConfiguration) {
        self.configuration = configuration
        if case let .hold(elapsed) = state, elapsed >= configuration.holdDurationSeconds {
            state = .silent
        }
    }

    /// Resets the gate back to `.silent`.
    public mutating func reset() {
        state = .silent
    }

    /// Advances the gate by one audio level sample and explicit elapsed duration.
    /// Non-finite (`NaN`, `±Infinity`) audio levels are sanitized fail-safe to `0.0`.
    /// Negative or non-finite `deltaSeconds` are sanitized to `0.0`.
    ///
    /// - Returns: `true` if the microphone should transmit for this frame.
    @discardableResult
    public mutating func update(level: Float, deltaSeconds: TimeInterval = 0.0) -> Bool {
        let sanitizedLevel = Self.sanitizeSampleLevel(level)
        let sanitizedDelta = deltaSeconds.isFinite && deltaSeconds > 0 ? deltaSeconds : 0.0

        switch state {
        case .silent:
            if sanitizedLevel >= configuration.upperThreshold {
                if configuration.minAttackSamples <= 1 {
                    state = .speaking
                    return true
                }
                state = .attacking(consecutiveFrames: 1)
            }
            return false

        case let .attacking(consecutiveFrames):
            if sanitizedLevel >= configuration.upperThreshold {
                let nextFrames = consecutiveFrames + 1
                if nextFrames >= configuration.minAttackSamples {
                    state = .speaking
                    return true
                }
                state = .attacking(consecutiveFrames: nextFrames)
            } else {
                state = .silent
            }
            return false

        case .speaking:
            if sanitizedLevel > configuration.lowerThreshold {
                return true
            }
            if configuration.holdDurationSeconds <= 0 || sanitizedDelta >= configuration.holdDurationSeconds {
                state = .silent
                return false
            }
            state = .hold(elapsedSeconds: sanitizedDelta)
            return true

        case let .hold(elapsedSeconds):
            if sanitizedLevel > configuration.lowerThreshold {
                state = .speaking
                return true
            }
            let nextElapsed = elapsedSeconds + sanitizedDelta
            if nextElapsed >= configuration.holdDurationSeconds {
                state = .silent
                return false
            }
            state = .hold(elapsedSeconds: nextElapsed)
            return true
        }
    }

    private static func sanitizeSampleLevel(_ value: Float) -> Float {
        guard value.isFinite else {
            return 0.0
        }
        return min(max(0.0, value), 1.0)
    }
}

// MARK: - Push-to-Talk State Machine

/// Source that can hold Push-to-Talk active.
public enum MumboPTTTriggerReason: String, CaseIterable, Codable, Hashable, Sendable {
    case hotkey
    case floatingButton = "floating_button"
    case mcpDebug = "mcp_debug"
}

/// Reason why the stuck-key failsafe forcefully released Push-to-Talk.
public enum MumboPTTStuckKeyReason: String, CaseIterable, Codable, Hashable, Sendable {
    case tapTimeout = "tap_timeout"
    case systemSleep = "system_sleep"
    case disconnected
    case focusLost = "focus_lost"
    case monitorStopped = "monitor_stopped"
    case bindingChanged = "binding_changed"
    case permissionLost = "permission_lost"
}

/// Active monitoring backend used for macOS Push-to-Talk capture.
public enum MumboPTTMonitorMode: String, Equatable, Sendable {
    case globalEventTap = "global_event_tap"
    case localFallback = "local_fallback"
    case stopped
}

/// Permission state for macOS global event monitoring (Input Monitoring / Accessibility).
public enum MumboPTTPermissionStatus: String, Equatable, Sendable {
    case granted
    case denied
    case unknown
    case notApplicable = "not_applicable"
}

/// Deterministic state machine managing transmit mode, mute/deafen precedence,
/// connection safety, focus-loss release, and multi-trigger PTT reference counting.
public struct MumboPTTState: Equatable, Sendable {
    public private(set) var transmitMode: MumboTransmitMode
    public private(set) var isMuted: Bool
    public private(set) var isDeafened: Bool
    public private(set) var isConnected: Bool
    public private(set) var activeTriggers: Set<MumboPTTTriggerReason>

    /// Whether the microphone should transmit right now.
    /// Safety invariants:
    /// - `isConnected == false` or `isDeafened == true` unconditionally yields `false`.
    /// - In `.ptt` mode, transmission requires `!isMuted` and at least one active trigger.
    /// - In `.vad` mode, transmission requires `!isMuted` (subject to external VAD gating).
    /// - In `.continuous` mode, transmission requires `!isMuted`.
    public var shouldTransmit: Bool {
        guard isConnected, !isDeafened else { return false }
        switch transmitMode {
        case .vad, .continuous:
            return !isMuted
        case .ptt:
            return !isMuted && !activeTriggers.isEmpty
        }
    }

    public init(
        transmitMode: MumboTransmitMode = .vad,
        isMuted: Bool = false,
        isDeafened: Bool = false,
        isConnected: Bool = false,
        activeTriggers: Set<MumboPTTTriggerReason> = []
    ) {
        self.transmitMode = transmitMode
        self.isDeafened = isDeafened
        self.isConnected = isConnected

        if transmitMode == .ptt && isConnected && !isDeafened && !isMuted {
            self.activeTriggers = activeTriggers
            self.isMuted = activeTriggers.isEmpty
        } else {
            self.activeTriggers = []
            self.isMuted = isDeafened ? true : isMuted
        }
    }

    /// Registers a PTT trigger press. Ignored when not in `.ptt` mode, disconnected, or deafened.
    public mutating func pressTrigger(_ reason: MumboPTTTriggerReason) {
        guard transmitMode == .ptt, isConnected, !isDeafened else { return }
        activeTriggers.insert(reason)
        isMuted = false
    }

    /// Releases a PTT trigger. Audio continues if another trigger remains active.
    public mutating func releaseTrigger(_ reason: MumboPTTTriggerReason) {
        activeTriggers.remove(reason)
        if transmitMode == .ptt && activeTriggers.isEmpty {
            isMuted = true
        }
    }

    /// Switches between `.vad` and `.ptt` modes.
    /// Switching from `.vad` to `.ptt` clears active triggers and mutes until a PTT trigger is pressed.
    public mutating func setTransmitMode(_ mode: MumboTransmitMode) {
        guard mode != transmitMode else { return }
        transmitMode = mode
        activeTriggers.removeAll()
        if mode == .ptt {
            isMuted = true
        }
    }

    /// Explicitly sets muted state. Muting clears active PTT triggers.
    /// Unmuting clears deafened state (matching `MumboSessionStore`).
    public mutating func setMuted(_ muted: Bool) {
        isMuted = muted
        if muted {
            activeTriggers.removeAll()
        } else if isDeafened {
            isDeafened = false
        }
    }

    /// Toggles muted state, matching `MumboSessionStore.toggleMute()` precedence.
    public mutating func toggleMute() {
        setMuted(!isMuted)
    }

    /// Explicitly sets deafened state. Deafening forces mute and releases all active PTT triggers.
    /// Undeafening preserves `isMuted = true` to avoid unexpected hot-mic transitions.
    public mutating func setDeafened(_ deafened: Bool) {
        isDeafened = deafened
        if deafened {
            isMuted = true
            activeTriggers.removeAll()
        }
    }

    /// Toggles deafened state, matching `MumboSessionStore.toggleDeafen()` precedence.
    public mutating func toggleDeafen() {
        setDeafened(!isDeafened)
    }

    /// Marks the session connected without automatically opening PTT transmission.
    public mutating func handleConnected() {
        isConnected = true
        if transmitMode == .ptt && activeTriggers.isEmpty {
            isMuted = true
        }
    }

    /// Marks the session disconnected and releases all active PTT triggers.
    public mutating func handleDisconnected() {
        triggerStuckKeyFailsafe(reason: .disconnected)
    }

    /// Releases all active PTT triggers on app-resign / window focus loss to prevent stuck-open mics.
    /// Does not alter manual mute state while in `.vad` mode.
    public mutating func handleFocusLost() {
        triggerStuckKeyFailsafe(reason: .focusLost)
    }

    /// Failsafe invoked on tap timeout, system sleep, disconnect, focus loss, monitor teardown,
    /// binding change, or permission revocation to immediately release Push-to-Talk and prevent
    /// stuck-open microphones. Manual mute state in `.vad` mode is left untouched.
    public mutating func triggerStuckKeyFailsafe(reason: MumboPTTStuckKeyReason) {
        if reason == .disconnected {
            isConnected = false
        }
        activeTriggers.removeAll()
        if transmitMode == .ptt {
            isMuted = true
        }
    }
}

// MARK: - Input Mic Gain & Soft Limiter

/// Lock-free, zero-allocation `0–200%` microphone gain stage with C1-continuous soft-knee limiting.
///
/// Design:
/// - Linear pass-through for `|x| <= 0.9` so normal speech and unity `100%` gain stay bit-exact.
/// - Smooth algebraic saturation above `0.9` compressing `[0.9, +∞)` asymptotically into `[0.9, 1.0)`
///   with zero transcendental math (`tanh`), zero branches on the hot loop beyond knee comparison,
///   odd symmetry (`apply(-x) == -apply(x)`), and strict finite `[-1.0, 1.0]` output bounds.
/// - Non-finite samples (`NaN`, `±Infinity`) sanitize fail-safe to `0.0`.
public enum MumboMicGainLimiter {
    public static let minGain: Float = 0.0
    public static let defaultGain: Float = 1.0
    public static let maxGain: Float = 2.0
    public static let minPercent: Double = 0.0
    public static let defaultPercent: Double = 100.0
    public static let maxPercent: Double = 200.0
    public static let knee: Float = 0.9
    private static let headroom: Float = 1.0 - knee

    /// Sanitizes a control-plane gain multiplier into `[0.0, 2.0]`, mapping `NaN` to `1.0`.
    public static func sanitizeGain(_ raw: Float) -> Float {
        guard raw.isFinite else {
            if raw == .infinity { return maxGain }
            if raw == -.infinity { return minGain }
            return defaultGain
        }
        return min(max(minGain, raw), maxGain)
    }

    /// Sanitizes a control-plane percentage into `[0.0, 200.0]`, mapping `NaN` to `100.0`.
    public static func sanitizePercent(_ raw: Double) -> Double {
        guard raw.isFinite else {
            if raw == .infinity { return maxPercent }
            if raw == -.infinity { return minPercent }
            return defaultPercent
        }
        return min(max(minPercent, raw), maxPercent)
    }

    /// Applies soft-knee limiting to a normalized sample so output stays finite in `[-1.0, 1.0]`.
    @inline(__always)
    public static func softLimit(_ sample: Float) -> Float {
        guard sample.isFinite else { return 0.0 }
        let absX = abs(sample)
        guard absX > knee else { return sample }
        let excess = absX - knee
        let denom = headroom + excess
        guard denom.isFinite, denom > 0 else {
            return sample >= 0 ? 1.0 : -1.0
        }
        let limited = knee + headroom * (excess / denom)
        guard limited.isFinite else {
            return sample >= 0 ? 1.0 : -1.0
        }
        let signed = sample >= 0 ? limited : -limited
        return min(max(-1.0, signed), 1.0)
    }

    /// Applies `0–200%` gain followed by soft-knee limiting on the real-time audio thread.
    /// Non-finite samples or gains fail safe to `0.0`.
    @inline(__always)
    public static func apply(normalizedSample sample: Float, gain: Float) -> Float {
        guard sample.isFinite, gain.isFinite else { return 0.0 }
        let safeGain = min(max(minGain, gain), maxGain)
        if safeGain == 0.0 { return 0.0 }
        let scaled = sample * safeGain
        return softLimit(scaled)
    }
}

// MARK: - Hotkey Binding Validation

/// Actions that can be bound to keyboard shortcuts.
public enum MumboHotkeyAction: String, CaseIterable, Codable, Hashable, Sendable {
    case pushToTalk = "push_to_talk"
    case toggleMute = "toggle_mute"
    case toggleDeafen = "toggle_deafen"

    public var displayName: String {
        switch self {
        case .pushToTalk: return "Push to Talk"
        case .toggleMute: return "Toggle Mute"
        case .toggleDeafen: return "Toggle Deafen"
        }
    }
}

/// Diagnostic describing an invalid, unmapped, or conflicting hotkey binding.
public enum MumboHotkeyConflict: Equatable, Sendable {
    case invalidKeyCode(action: MumboHotkeyAction, keyCode: Int)
    case unmappedKeyCode(action: MumboHotkeyAction, keyCode: Int)
    case duplicateKeyCode(keyCode: Int, actions: [MumboHotkeyAction])
}

/// Validates hotkey bindings for invalid/negative codes, optional unmapped codes, and duplicates.
public enum MumboHotkeyConflictValidator {
    /// Validates `[MumboHotkeyAction: Int]` hotkey bindings in deterministic order.
    ///
    /// - Parameters:
    ///   - bindings: Mapping of actions to virtual key codes (`0...UInt16.max`).
    ///   - allowedKeyCodes: Optional allowlist of supported key codes. When provided,
    ///     non-negative codes outside this set produce `.unmappedKeyCode`.
    /// - Returns: Deterministically ordered list of conflict diagnostics (empty when valid).
    public static func validate(
        _ bindings: [MumboHotkeyAction: Int],
        allowedKeyCodes: Set<Int>? = nil
    ) -> [MumboHotkeyConflict] {
        var conflicts: [MumboHotkeyConflict] = []
        var actionsByKeyCode: [Int: [MumboHotkeyAction]] = [:]

        for action in MumboHotkeyAction.allCases {
            guard let keyCode = bindings[action] else { continue }
            if keyCode < 0 || keyCode > Int(UInt16.max) {
                conflicts.append(.invalidKeyCode(action: action, keyCode: keyCode))
                continue
            }
            if let allowedKeyCodes, !allowedKeyCodes.contains(keyCode) {
                conflicts.append(.unmappedKeyCode(action: action, keyCode: keyCode))
            }
            actionsByKeyCode[keyCode, default: []].append(action)
        }

        for keyCode in actionsByKeyCode.keys.sorted() {
            if let actions = actionsByKeyCode[keyCode], actions.count > 1 {
                conflicts.append(.duplicateKeyCode(keyCode: keyCode, actions: actions))
            }
        }

        return conflicts
    }

    /// Validates generalized `[MumboHotkeyAction: MumboPTTBinding]` bindings in deterministic order.
    ///
    /// Checks:
    /// - Valid key code (`0...UInt16.max`) or non-primary mouse button (`2...31` when `rejectPrimaryMouseButtons` is true).
    /// - Reserved macOS system shortcuts (e.g., `⌘Q`, `⌘W`, `⌘H`, `⌘Tab`, `⌘Space`, `⌘,`, `⌘⌥Esc`) when enabled.
    /// - Duplicate normalized bindings shared by multiple actions.
    public static func validateBindings(
        _ bindings: [MumboHotkeyAction: MumboPTTBinding],
        rejectPrimaryMouseButtons: Bool = true,
        rejectReservedSystemShortcuts: Bool = true
    ) -> [MumboPTTBindingConflict] {
        var conflicts: [MumboPTTBindingConflict] = []
        var actionsByBinding: [MumboPTTBinding: [MumboHotkeyAction]] = [:]

        for action in MumboHotkeyAction.allCases {
            guard let binding = bindings[action] else { continue }
            let isValidMouse = !rejectPrimaryMouseButtons && binding.kind == .mouseButton
                ? (binding.code >= 0 && binding.code <= MumboPTTBinding.maxMouseButton)
                : binding.isValid

            if !isValidMouse {
                conflicts.append(.invalidBinding(action: action, binding: binding))
                continue
            }

            if rejectReservedSystemShortcuts, let reason = reservedSystemShortcutReason(for: binding) {
                conflicts.append(.reservedSystemBinding(action: action, binding: binding, reason: reason))
            }

            actionsByBinding[binding, default: []].append(action)
        }

        let sortedDuplicates = actionsByBinding
            .filter { $0.value.count > 1 }
            .sorted { lhs, rhs in
                if lhs.key.kind.rawValue != rhs.key.kind.rawValue {
                    return lhs.key.kind.rawValue < rhs.key.kind.rawValue
                }
                if lhs.key.code != rhs.key.code {
                    return lhs.key.code < rhs.key.code
                }
                return lhs.key.modifiers.rawValue < rhs.key.modifiers.rawValue
            }

        for (binding, actions) in sortedDuplicates {
            conflicts.append(.duplicateBinding(binding: binding, actions: actions))
        }

        return conflicts
    }

    /// Convenience helper validating a candidate Push-to-Talk binding against any existing bindings.
    public static func validatePTTBinding(
        _ binding: MumboPTTBinding,
        existingBindings: [MumboHotkeyAction: MumboPTTBinding] = [:],
        rejectPrimaryMouseButtons: Bool = true,
        rejectReservedSystemShortcuts: Bool = true
    ) -> [MumboPTTBindingConflict] {
        var candidate = existingBindings
        candidate[.pushToTalk] = binding
        return validateBindings(
            candidate,
            rejectPrimaryMouseButtons: rejectPrimaryMouseButtons,
            rejectReservedSystemShortcuts: rejectReservedSystemShortcuts
        )
    }

    private static func reservedSystemShortcutReason(for binding: MumboPTTBinding) -> String? {
        guard binding.kind == .key else { return nil }
        let mods = binding.modifiers.canonicalMask
        switch (mods, binding.code) {
        case ([.command], 12): return "Quit Application (⌘Q)"
        case ([.command], 13): return "Close Window (⌘W)"
        case ([.command], 4): return "Hide Application (⌘H)"
        case ([.command], 48): return "App Switcher (⌘Tab)"
        case ([.command], 49): return "Spotlight (⌘Space)"
        case ([.command], 43): return "Settings (⌘,)"
        case ([.command, .option], 53): return "Force Quit (⌘⌥Esc)"
        default: return nil
        }
    }
}

/// Diagnostic describing an invalid, reserved, or conflicting generalized PTT binding.
public enum MumboPTTBindingConflict: Equatable, Sendable {
    case invalidBinding(action: MumboHotkeyAction, binding: MumboPTTBinding)
    case reservedSystemBinding(action: MumboHotkeyAction, binding: MumboPTTBinding, reason: String)
    case duplicateBinding(binding: MumboPTTBinding, actions: [MumboHotkeyAction])

    public var message: String {
        switch self {
        case let .invalidBinding(_, binding):
            if binding.kind == .mouseButton && binding.code < MumboPTTBinding.minNonPrimaryMouseButton {
                return "Primary mouse buttons cannot be bound to Push to Talk."
            }
            return "Invalid binding: \(binding.displayName)."
        case let .reservedSystemBinding(_, binding, reason):
            return "\(binding.displayName) conflicts with macOS shortcut: \(reason)."
        case let .duplicateBinding(binding, actions):
            let names = actions.map(\.displayName).joined(separator: ", ")
            return "\(binding.displayName) is already assigned to: \(names)."
        }
    }
}

// MARK: - Key Recorder State Machine

/// Phase of the interactive Push-to-Talk binding recorder.
public enum MumboPTTKeyRecorderPhase: Equatable, Sendable {
    case idle
    case recording
}

/// Deterministic, offline-testable state machine for recording arbitrary keyboard keys
/// (with optional modifiers), standalone modifier keys, and mouse side/extra buttons.
public struct MumboPTTKeyRecorderState: Equatable, Sendable {
    public static let escapeKeyCode = 53

    public private(set) var phase: MumboPTTKeyRecorderPhase = .idle
    public private(set) var pendingModifierCode: Int?
    public private(set) var activeModifiers: MumboPTTModifierFlags = []
    public private(set) var lastValidationConflicts: [MumboPTTBindingConflict] = []
    public private(set) var lastError: String?

    public init() {}

    public mutating func startRecording() {
        phase = .recording
        pendingModifierCode = nil
        activeModifiers = []
        lastValidationConflicts = []
        lastError = nil
    }

    public mutating func cancelRecording() {
        phase = .idle
        pendingModifierCode = nil
        activeModifiers = []
    }

    public mutating func clearError() {
        lastValidationConflicts = []
        lastError = nil
    }

    /// Processes a single normalized input event while recording.
    ///
    /// - Returns: A validated `MumboPTTBinding` when recording completes, or `nil` otherwise.
    @discardableResult
    public mutating func handleEvent(
        _ event: MumboPTTInputEvent,
        existingBindings: [MumboHotkeyAction: MumboPTTBinding] = [:]
    ) -> MumboPTTBinding? {
        guard phase == .recording else { return nil }

        switch event {
        case let .keyDown(code, modifiers, isAutoRepeat):
            guard !isAutoRepeat else { return nil }
            pendingModifierCode = nil
            let cleanModifiers = modifiers.canonicalMask
            if code == Self.escapeKeyCode && cleanModifiers.isEmpty {
                cancelRecording()
                return nil
            }
            let candidate = MumboPTTBinding(kind: .key, code: code, modifiers: cleanModifiers)
            return validateAndCommit(candidate, existingBindings: existingBindings)

        case let .modifierChanged(code, isDown, modifiers):
            activeModifiers = modifiers.canonicalMask
            if isDown {
                pendingModifierCode = code
                return nil
            }
            guard pendingModifierCode == code else { return nil }
            pendingModifierCode = nil
            let candidate = MumboPTTBinding(kind: .modifier, code: code, modifiers: [])
            return validateAndCommit(candidate, existingBindings: existingBindings)

        case let .mouseDown(button, modifiers):
            pendingModifierCode = nil
            let candidate = MumboPTTBinding(kind: .mouseButton, code: button, modifiers: modifiers.canonicalMask)
            return validateAndCommit(candidate, existingBindings: existingBindings)

        case .keyUp, .mouseUp:
            return nil
        }
    }

    private mutating func validateAndCommit(
        _ candidate: MumboPTTBinding,
        existingBindings: [MumboHotkeyAction: MumboPTTBinding]
    ) -> MumboPTTBinding? {
        let conflicts = MumboHotkeyConflictValidator.validatePTTBinding(
            candidate,
            existingBindings: existingBindings
        )
        if !conflicts.isEmpty {
            lastValidationConflicts = conflicts
            lastError = conflicts.first?.message
            return nil
        }
        lastValidationConflicts = []
        lastError = nil
        phase = .idle
        pendingModifierCode = nil
        activeModifiers = []
        return candidate
    }
}

// MARK: - Global / Local PTT Event Router

/// Deterministic press/release and stuck-key router backing the macOS `CGEventTap` listener
/// and local `NSEvent` fallback monitor.
public struct MumboPTTEventRouter: Equatable, Sendable {
    public var binding: MumboPTTBinding
    public var isEnabled: Bool
    public private(set) var isPressed: Bool = false
    public private(set) var lastFailsafeReason: MumboPTTStuckKeyReason?

    public init(binding: MumboPTTBinding = .defaultSpace, isEnabled: Bool = false) {
        self.binding = binding
        self.isEnabled = isEnabled
    }

    /// Processes a normalized input event.
    ///
    /// - Parameters:
    ///   - event: Incoming key, modifier, or mouse button event.
    ///   - isTextInputFocused: When `true`, suppresses new press activations for regular key bindings.
    /// - Returns: `true` to begin transmitting, `false` to stop transmitting, or `nil` for no transition.
    public mutating func handleEvent(
        _ event: MumboPTTInputEvent,
        isTextInputFocused: Bool = false
    ) -> Bool? {
        if isPressed {
            if binding.matchesRelease(event) {
                isPressed = false
                return false
            }
            return nil
        }

        guard isEnabled else { return nil }
        if binding.kind == .key && isTextInputFocused {
            return nil
        }
        if binding.matchesPress(event) {
            isPressed = true
            lastFailsafeReason = nil
            return true
        }
        return nil
    }

    /// Immediately releases PTT if currently pressed.
    /// - Returns: `true` if a release transition should be emitted to audio transport.
    @discardableResult
    public mutating func forceRelease(reason: MumboPTTStuckKeyReason) -> Bool {
        lastFailsafeReason = reason
        guard isPressed else { return false }
        isPressed = false
        return true
    }
}
