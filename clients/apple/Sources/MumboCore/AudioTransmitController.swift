import Foundation

// MARK: - VAD Hysteresis Configuration & Gate

/// Normalized configuration for dual-threshold Voice Activity Detection (VAD) hysteresis.
public struct MumboVADConfiguration: Codable, Equatable, Sendable {
    public static let defaultLowerThreshold: Float = 0.08
    public static let defaultUpperThreshold: Float = 0.25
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
        isConnected = false
        activeTriggers.removeAll()
        if transmitMode == .ptt {
            isMuted = true
        }
    }

    /// Releases all active PTT triggers on app-resign / window focus loss to prevent stuck-open mics.
    /// Does not alter manual mute state while in `.vad` mode.
    public mutating func handleFocusLost() {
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
}
