import Combine
import Foundation

public enum MumboPTTHotkeyOption: Int, CaseIterable, Identifiable, Codable, Sendable {
    case space = 49
    case returnKey = 36
    case tab = 48
    case leftShift = 56
    case rightShift = 60
    case leftOption = 58
    case rightOption = 61
    case leftControl = 59
    case rightControl = 62
    case leftCommand = 55
    case rightCommand = 54

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .space: return "Space"
        case .returnKey: return "Return"
        case .tab: return "Tab"
        case .leftShift: return "Left Shift"
        case .rightShift: return "Right Shift"
        case .leftOption: return "Left Option"
        case .rightOption: return "Right Option"
        case .leftControl: return "Left Control"
        case .rightControl: return "Right Control"
        case .leftCommand: return "Left Command"
        case .rightCommand: return "Right Command"
        }
    }

    public var isModifierKey: Bool {
        switch self {
        case .leftShift, .rightShift, .leftOption, .rightOption,
             .leftControl, .rightControl, .leftCommand, .rightCommand:
            return true
        case .space, .returnKey, .tab:
            return false
        }
    }
}

/// Platform-neutral modifier mask for Push-to-Talk bindings.
public struct MumboPTTModifierFlags: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let control = MumboPTTModifierFlags(rawValue: 1 << 0)
    public static let option  = MumboPTTModifierFlags(rawValue: 1 << 1)
    public static let shift   = MumboPTTModifierFlags(rawValue: 1 << 2)
    public static let command = MumboPTTModifierFlags(rawValue: 1 << 3)

    public static let allSupported: MumboPTTModifierFlags = [.control, .option, .shift, .command]

    public var canonicalMask: MumboPTTModifierFlags {
        intersection(.allSupported)
    }

    public var symbolPrefix: String {
        var result = ""
        if contains(.control) { result += "⌃" }
        if contains(.option) { result += "⌥" }
        if contains(.shift) { result += "⇧" }
        if contains(.command) { result += "⌘" }
        return result
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(UInt32.self)
        self.init(rawValue: raw & Self.allSupported.rawValue)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(canonicalMask.rawValue)
    }
}

/// Input category for a generalized Push-to-Talk binding.
public enum MumboPTTBindingKind: String, CaseIterable, Codable, Hashable, Sendable {
    case key
    case modifier
    case mouseButton = "mouse_button"
}

/// Generalized Push-to-Talk binding supporting regular keys (with optional modifiers),
/// standalone modifier keys (including left/right distinction), and mouse side/extra buttons.
public struct MumboPTTBinding: Codable, Equatable, Hashable, Sendable {
    public static let defaultSpace = MumboPTTBinding(
        kind: .key,
        code: MumboPTTHotkeyOption.space.rawValue,
        modifiers: []
    )

    public static let maxKeyCode = Int(UInt16.max)
    public static let minNonPrimaryMouseButton = 2
    public static let maxMouseButton = 31

    /// macOS virtual key codes for standalone modifier keys.
    public static let knownModifierKeyCodes: Set<Int> = [
        54, // Right Command
        55, // Left Command
        56, // Left Shift
        57, // Caps Lock
        58, // Left Option
        59, // Left Control
        60, // Right Shift
        61, // Right Option
        62, // Right Control
        63  // Function (Fn)
    ]

    public let kind: MumboPTTBindingKind
    public let code: Int
    public let modifiers: MumboPTTModifierFlags

    enum CodingKeys: String, CodingKey {
        case kind
        case code
        case modifiers
    }

    public init(kind: MumboPTTBindingKind, code: Int, modifiers: MumboPTTModifierFlags = []) {
        self.kind = kind
        self.code = code
        self.modifiers = kind == .modifier ? [] : modifiers.canonicalMask
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(MumboPTTBindingKind.self, forKey: .kind)
        let code = try container.decode(Int.self, forKey: .code)
        let modifiers = try container.decodeIfPresent(MumboPTTModifierFlags.self, forKey: .modifiers) ?? []
        self.init(kind: kind, code: code, modifiers: modifiers)
    }

    public static func fromLegacyKeyCode(_ keyCode: Int) -> MumboPTTBinding {
        if knownModifierKeyCodes.contains(keyCode) {
            return MumboPTTBinding(kind: .modifier, code: keyCode)
        }
        return MumboPTTBinding(kind: .key, code: keyCode)
    }

    public static func isKnownModifierKeyCode(_ keyCode: Int) -> Bool {
        knownModifierKeyCodes.contains(keyCode)
    }

    /// Whether the binding carries a valid code for its input kind.
    /// Primary mouse buttons (left = 0, right = 1) are rejected to avoid breaking UI interaction.
    public var isValid: Bool {
        switch kind {
        case .key, .modifier:
            return code >= 0 && code <= Self.maxKeyCode
        case .mouseButton:
            return code >= Self.minNonPrimaryMouseButton && code <= Self.maxMouseButton
        }
    }

    /// Canonical display label suitable for menus, recorder pills, and accessibility labels.
    public var displayName: String {
        switch kind {
        case .mouseButton:
            let base: String
            switch code {
            case 2: base = "Middle Mouse"
            case 3: base = "Mouse 4 (Back)"
            case 4: base = "Mouse 5 (Forward)"
            default: base = "Mouse Button \(code + 1)"
            }
            return modifiers.isEmpty ? base : "\(modifiers.symbolPrefix)\(base)"
        case .modifier:
            return Self.keyName(for: code)
        case .key:
            let base = Self.keyName(for: code)
            return modifiers.isEmpty ? base : "\(modifiers.symbolPrefix)\(base)"
        }
    }

    /// Evaluates whether an incoming input event should activate this binding.
    /// Auto-repeated key-down events are ignored so press transitions stay edge-triggered.
    public func matchesPress(_ event: MumboPTTInputEvent) -> Bool {
        switch (kind, event) {
        case let (.key, .keyDown(eventCode, eventModifiers, isAutoRepeat)):
            guard !isAutoRepeat, eventCode == code else { return false }
            if modifiers.isEmpty {
                return true
            }
            return eventModifiers.canonicalMask.isSuperset(of: modifiers)
        case let (.modifier, .modifierChanged(eventCode, isDown, _)):
            return isDown && eventCode == code
        case let (.mouseButton, .mouseDown(button, eventModifiers)):
            guard button == code else { return false }
            if modifiers.isEmpty {
                return true
            }
            return eventModifiers.canonicalMask.isSuperset(of: modifiers)
        default:
            return false
        }
    }

    /// Evaluates whether an incoming input event should release this binding.
    /// Releases match on the underlying key/button code alone so lifting a modifier first
    /// can never leave Push-to-Talk stuck active.
    public func matchesRelease(_ event: MumboPTTInputEvent) -> Bool {
        switch (kind, event) {
        case let (.key, .keyUp(eventCode)):
            return eventCode == code
        case let (.modifier, .modifierChanged(eventCode, isDown, _)):
            return !isDown && eventCode == code
        case let (.mouseButton, .mouseUp(button)):
            return button == code
        default:
            return false
        }
    }

    private static func keyName(for keyCode: Int) -> String {
        if let option = MumboPTTHotkeyOption(rawValue: keyCode) {
            return option.displayName
        }
        return macOSKeyCodeNames[keyCode] ?? "Key \(keyCode)"
    }

    private static let macOSKeyCodeNames: [Int: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
        26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[",
        34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\",
        43: ",", 44: "/", 45: "N", 46: "M", 47: ".",
        50: "`", 51: "Delete", 53: "Escape", 57: "Caps Lock", 63: "Fn",
        64: "F17", 79: "F18", 80: "F19", 90: "F20",
        96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9",
        103: "F11", 105: "F13", 106: "F16", 107: "F14", 109: "F10",
        111: "F12", 113: "F15", 114: "Help", 115: "Home", 116: "Page Up",
        117: "Forward Delete", 118: "F4", 119: "End", 120: "F2", 121: "Page Down",
        122: "F1", 123: "Left Arrow", 124: "Right Arrow", 125: "Down Arrow", 126: "Up Arrow"
    ]
}

/// Normalized input event fed to PTT binding matching, routing, and the key recorder state machine.
public enum MumboPTTInputEvent: Equatable, Sendable {
    case keyDown(code: Int, modifiers: MumboPTTModifierFlags, isAutoRepeat: Bool = false)
    case keyUp(code: Int)
    case modifierChanged(code: Int, isDown: Bool, modifiers: MumboPTTModifierFlags)
    case mouseDown(button: Int, modifiers: MumboPTTModifierFlags)
    case mouseUp(button: Int)
}

public enum MumboColorSchemeOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}

/// Canonical per-user local social preference persisted under `(canonicalServerKey, userIdentity)`.
/// Keyed strictly by `(canonicalServerKey, userIdentity)` — never X.509 `userHash` or transient LiveKit `participant.sid`.
public struct ParticipantSocialPreference: Codable, Equatable, Hashable, Sendable {
    public static let maxNoteLength: Int = 200
    public static let `default` = ParticipantSocialPreference()

    public var isFriend: Bool
    public var isIgnored: Bool
    /// When `isIgnored` is `true`, local voice mute is applied by default unless the user
    /// explicitly sets this independent manual unmute override to `true`.
    public var ignoreVoiceUnmuteOverride: Bool
    public var note: String?

    enum CodingKeys: String, CodingKey {
        case isFriend = "is_friend"
        case isIgnored = "is_ignored"
        case ignoreVoiceUnmuteOverride = "ignore_voice_unmute_override"
        case note
    }

    public init(
        isFriend: Bool = false,
        isIgnored: Bool = false,
        ignoreVoiceUnmuteOverride: Bool = false,
        note: String? = nil
    ) {
        self.isFriend = isFriend
        self.isIgnored = isIgnored
        self.ignoreVoiceUnmuteOverride = isIgnored ? ignoreVoiceUnmuteOverride : false
        self.note = Self.normalizeNote(note)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let isFriend = (try? container.decodeIfPresent(Bool.self, forKey: .isFriend)) ?? false
        let isIgnored = (try? container.decodeIfPresent(Bool.self, forKey: .isIgnored)) ?? false
        let rawOverride = (try? container.decodeIfPresent(Bool.self, forKey: .ignoreVoiceUnmuteOverride)) ?? false
        let rawNote = try? container.decodeIfPresent(String.self, forKey: .note)
        self.init(
            isFriend: isFriend,
            isIgnored: isIgnored,
            ignoreVoiceUnmuteOverride: rawOverride,
            note: rawNote
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isFriend, forKey: .isFriend)
        try container.encode(isIgnored, forKey: .isIgnored)
        try container.encode(isIgnored ? ignoreVoiceUnmuteOverride : false, forKey: .ignoreVoiceUnmuteOverride)
        try container.encodeIfPresent(Self.normalizeNote(note), forKey: .note)
    }

    /// Returns `true` when all social fields match unmodified defaults and can be pruned from storage.
    public var isDefault: Bool {
        !isFriend && !isIgnored && !ignoreVoiceUnmuteOverride && Self.normalizeNote(note) == nil
    }

    /// Returns `true` when ignoring this user should default-mute their local voice playout.
    public var isVoiceMutedByIgnore: Bool {
        isIgnored && !ignoreVoiceUnmuteOverride
    }

    /// Resolves effective local voice mute by combining audio preference with ignore-linked
    /// default mute and any independent manual unmute override.
    public func effectiveLocalMuted(audioPreference: ParticipantAudioPreference) -> Bool {
        if isIgnored {
            return !ignoreVoiceUnmuteOverride
        }
        return audioPreference.isLocallyMuted
    }

    /// Returns the displayed label for a participant: appends the custom note when present,
    /// and reverts to `serverDisplayName` when the note is cleared or empty.
    public func resolvedDisplayLabel(serverDisplayName: String) -> String {
        if let normalized = Self.normalizeNote(note) {
            return "\(serverDisplayName) (\(normalized))"
        }
        return serverDisplayName
    }

    /// Trims whitespace/newlines, returns `nil` when empty, and clamps length to `maxNoteLength`.
    public static func normalizeNote(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxNoteLength {
            return String(trimmed.prefix(maxNoteLength))
        }
        return trimmed
    }
}

public struct MumboNotificationPreferences: Codable, Equatable, Sendable {
    public static let defaults = MumboNotificationPreferences()

    public var userJoinedChannel: Bool
    public var userLeftChannel: Bool
    public var userJoinedServer: Bool
    public var userLeftServer: Bool
    public var channelMessage: Bool
    public var directMessage: Bool
    public var chatMention: Bool
    public var serverDisconnected: Bool
    public var mutedOrDeafenedByAdmin: Bool
    public var hideMessageText: Bool

    enum CodingKeys: String, CodingKey {
        case userJoinedChannel
        case userLeftChannel
        case userJoinedServer
        case userLeftServer
        case channelMessage
        case directMessage
        case chatMention
        case serverDisconnected
        case mutedOrDeafenedByAdmin
        case hideMessageText
    }

    public init(
        userJoinedChannel: Bool = true,
        userLeftChannel: Bool = true,
        userJoinedServer: Bool = false,
        userLeftServer: Bool = false,
        channelMessage: Bool = true,
        directMessage: Bool = true,
        chatMention: Bool = true,
        serverDisconnected: Bool = true,
        mutedOrDeafenedByAdmin: Bool = true,
        hideMessageText: Bool = false
    ) {
        self.userJoinedChannel = userJoinedChannel
        self.userLeftChannel = userLeftChannel
        self.userJoinedServer = userJoinedServer
        self.userLeftServer = userLeftServer
        self.channelMessage = channelMessage
        self.directMessage = directMessage
        self.chatMention = chatMention
        self.serverDisconnected = serverDisconnected
        self.mutedOrDeafenedByAdmin = mutedOrDeafenedByAdmin
        self.hideMessageText = hideMessageText
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            userJoinedChannel: try container.decode(Bool.self, forKey: .userJoinedChannel),
            userLeftChannel: try container.decode(Bool.self, forKey: .userLeftChannel),
            userJoinedServer: try container.decode(Bool.self, forKey: .userJoinedServer),
            userLeftServer: try container.decode(Bool.self, forKey: .userLeftServer),
            channelMessage: try container.decode(Bool.self, forKey: .channelMessage),
            directMessage: try container.decode(Bool.self, forKey: .directMessage),
            chatMention: try container.decodeIfPresent(Bool.self, forKey: .chatMention) ?? true,
            serverDisconnected: try container.decode(Bool.self, forKey: .serverDisconnected),
            mutedOrDeafenedByAdmin: try container.decode(Bool.self, forKey: .mutedOrDeafenedByAdmin),
            hideMessageText: try container.decodeIfPresent(Bool.self, forKey: .hideMessageText) ?? false
        )
    }

    public var hasAnyEnabled: Bool {
        userJoinedChannel
            || userLeftChannel
            || userJoinedServer
            || userLeftServer
            || channelMessage
            || directMessage
            || chatMention
            || serverDisconnected
            || mutedOrDeafenedByAdmin
    }
}

@MainActor
public final class MumboPreferencesStore: ObservableObject {
    nonisolated public static let defaultParticipantAudioStorageKey = "mumbo.prefs.participantAudio.v1"
    nonisolated public static let defaultParticipantSocialStorageKey = "mumbo.prefs.participantSocial.v1"
    /// Locked audio pipeline sample rate (`#28-D2=A`).
    nonisolated public static let lockedSampleRateHz: Int = 48_000
    /// Default target Opus bitrate in bps (128 kbps).
    nonisolated public static let defaultAudioBitrateBps: Int = AudioProfilePreset.defaultVoiceBitrateBps
    /// Selectable target Opus bitrate tiers in bps (12–510 kbps range).
    nonisolated public static let supportedAudioBitrateTiersBps: [Int] = AudioProfilePreset.supportedBitrateTiersBps
    /// Unified 48 kHz buffer size tiers (`#28-D2=A`).
    nonisolated public static let supportedBufferFrameTiers: [Int] = [64, 128, 256, 480, 512, 1024, 2048]
    nonisolated public static let globalOutputVolumeRange: ClosedRange<Double> = 0.0...2.0
    nonisolated public static let globalOutputVolumeDefault: Double = 1.0
    nonisolated public static let globalOutputVolumeDetentTolerance: Double = ParticipantAudioPreference.unitySnapTolerance
    nonisolated public static let defaultChannelDisplayStorageKey = "mumbo.prefs.channelDisplay.v1"
    nonisolated public static let defaultIgnoredParticipantsStorageKey = "mumbo.prefs.ignoredParticipants.v1"
    nonisolated public static let defaultManualSplitParticipantsStorageKey = "mumbo.prefs.manualSplitParticipants.v1"

    private enum Keys {
        static let colorSchemeOption = "mumbo.prefs.colorSchemeOption"
        static let downlinkAudioMode = "mumbo.prefs.downlinkAudioMode.v1"
        static let pttHotkeyCode = "mumbo.prefs.pttHotkeyCode"
        static let pttBinding = "mumbo.prefs.pttBinding.v1"
        static let vadLowerThreshold = "mumbo.prefs.vadLowerThreshold"
        static let vadUpperThreshold = "mumbo.prefs.vadUpperThreshold"
        static let vadThresholdScaleVersion = "mumbo.prefs.vadThresholdScaleVersion"
        static let vadSilenceHoldMs = "mumbo.prefs.vadSilenceHoldMs"
        static let inputMicGainPercent = "mumbo.prefs.inputMicGainPercent"
        static let inputChannelMapping = "mumbo.prefs.inputChannelMapping.v1"
        static let sidetoneEnabled = "mumbo.prefs.sidetoneEnabled"
        static let sidetoneVolumePercent = "mumbo.prefs.sidetoneVolumePercent"
        static let hasCompletedVADOnboarding = "mumbo.prefs.hasCompletedVADOnboarding"
        static let voiceProcessingEnabled = "mumbo.prefs.voiceProcessingEnabled"
        static let nonDuckingVoiceModeEnabled = "mumbo.prefs.nonDuckingVoiceModeEnabled"
        static let voiceEnhancementTier = "mumbo.prefs.voiceEnhancementTier.v1"
        static let voiceModelMirrorURL = "mumbo.prefs.voiceModelMirrorURL.v1"
        static let autoGainControlEnabled = "mumbo.prefs.autoGainControlEnabled"
        static let audioBitrateBps = "mumbo.prefs.audioBitrateBps"
        static let hiResAudioEnabled = "mumbo.prefs.hiResAudioEnabled"
        static let pluginHostBufferFrames = "mumbo.prefs.pluginHostBufferFrames"
        static let showPTTButton = "mumbo.prefs.showPTTButton"
        static let transmitMode = "mumbo.prefs.transmitMode"
        static let prioritySpeakerDuckingEnabled = "mumbo.prefs.prioritySpeakerDuckingEnabled"
        static let prioritySpeakerDuckFactor = "mumbo.prefs.prioritySpeakerDuckFactor"
        static let ttsEnabled = "mumbo.prefs.ttsEnabled"
        static let ttsEnabledEvents = "mumbo.prefs.ttsEnabledEvents.v1"
        static let ttsAutoDetectLanguage = "mumbo.prefs.ttsAutoDetectLanguage"
        static let globalOutputVolume = "mumbo.prefs.globalOutputVolume"
        static let speakerOutputPreferred = "mumbo.prefs.speakerOutputPreferred"
        static let showHiddenChannels = "mumbo.prefs.showHiddenChannels"
        static let notificationsEnabled = "mumbo.prefs.notificationsEnabled"
        static let notificationPreferences = "mumbo.prefs.notificationPreferences.v1"
        static let defaultLogLevel = "mumbo.prefs.logging.defaultLevel"
        static let logCategoryOverrides = "mumbo.prefs.logging.categoryOverrides.v1"
        static let autoReconnectEnabled = "mumbo.prefs.autoReconnectEnabled"
        static let forceRelayEnabled = "mumbo.prefs.forceRelayEnabled"
        static let autoWatchLiveStreams = "mumbo.prefs.autoWatchLiveStreams"
        static let defaultScreenSharePreset = "mumbo.prefs.defaultScreenSharePreset"
        static let autoCheckForUpdatesEnabled = "mumbo.prefs.autoCheckForUpdatesEnabled.v1"
        static let updateChannel = "mumbo.prefs.updateChannel.v1"
        static let customUpdateManifestURL = "mumbo.prefs.customUpdateManifestURL.v1"
        static let skippedUpdateVersion = "mumbo.prefs.skippedUpdateVersion.v1"
        static let lastUpdateCheckTimestamp = "mumbo.prefs.lastUpdateCheckTimestamp.v1"
    }

    private let userDefaults: UserDefaults
    private let participantAudioStorageKey: String
    private let participantSocialStorageKey: String
    private let channelDisplayStorageKey: String
    private let ignoredParticipantsStorageKey: String
    private let manualSplitParticipantsStorageKey: String
    private var isSyncingPTTBinding = false
    private var isClampingInputChannelMapping = false
    private var pendingClampDeviceChannelCount: Int?

    @Published public var colorSchemeOption: MumboColorSchemeOption {
        didSet { userDefaults.set(colorSchemeOption.rawValue, forKey: Keys.colorSchemeOption) }
    }

    @Published public var pttHotkeyCode: Int {
        didSet {
            userDefaults.set(pttHotkeyCode, forKey: Keys.pttHotkeyCode)
            guard !isSyncingPTTBinding else { return }
            let migrated = MumboPTTBinding.fromLegacyKeyCode(pttHotkeyCode)
            if pttBinding != migrated {
                isSyncingPTTBinding = true
                pttBinding = migrated
                isSyncingPTTBinding = false
            }
        }
    }

    /// Generalized Push-to-Talk binding (regular key + modifiers, standalone modifier, or mouse side button).
    /// Automatically stays synchronized with legacy `pttHotkeyCode` for keyboard bindings.
    @Published public var pttBinding: MumboPTTBinding {
        didSet {
            let normalized = pttBinding.isValid ? pttBinding : .defaultSpace
            if normalized != pttBinding {
                pttBinding = normalized
                return
            }
            if let data = try? JSONEncoder().encode(normalized) {
                userDefaults.set(data, forKey: Keys.pttBinding)
            }
            guard !isSyncingPTTBinding else { return }
            if normalized.kind != .mouseButton && pttHotkeyCode != normalized.code {
                isSyncingPTTBinding = true
                pttHotkeyCode = normalized.code
                isSyncingPTTBinding = false
            }
        }
    }

    /// Version marker for normalized VAD threshold persistence (`2` = logarithmic `[-60, 0] dBFS` scale).
    nonisolated public static let currentVADThresholdScaleVersion = 2

    private static func sanitizeVADLowerThreshold(_ value: Float) -> Float {
        guard value.isFinite else {
            return value == .infinity ? 0.95 : 0.0
        }
        return min(max(0.0, value), 0.95)
    }

    private static func sanitizeVADUpperThreshold(_ value: Float, lower: Float) -> Float {
        guard value.isFinite else {
            return value == .infinity ? 1.0 : lower
        }
        return min(max(lower, value), 1.0)
    }

    private static func readFloat(from userDefaults: UserDefaults, key: String) -> Float? {
        guard let obj = userDefaults.object(forKey: key) else { return nil }
        if let num = obj as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return num.floatValue
        }
        return nil
    }

    @Published public var vadLowerThreshold: Float {
        didSet {
            let clamped = Self.sanitizeVADLowerThreshold(vadLowerThreshold)
            if clamped != vadLowerThreshold { vadLowerThreshold = clamped; return }
            if vadUpperThreshold < clamped { vadUpperThreshold = clamped }
            userDefaults.set(clamped, forKey: Keys.vadLowerThreshold)
            userDefaults.set(Self.currentVADThresholdScaleVersion, forKey: Keys.vadThresholdScaleVersion)
        }
    }

    @Published public var vadUpperThreshold: Float {
        didSet {
            let clamped = Self.sanitizeVADUpperThreshold(vadUpperThreshold, lower: vadLowerThreshold)
            if clamped != vadUpperThreshold { vadUpperThreshold = clamped; return }
            userDefaults.set(clamped, forKey: Keys.vadUpperThreshold)
            userDefaults.set(Self.currentVADThresholdScaleVersion, forKey: Keys.vadThresholdScaleVersion)
        }
    }

    /// VAD silence hold / hangover duration in milliseconds (`0...300`, step `10`).
    @Published public var vadSilenceHoldMs: Int {
        didSet {
            let clamped = MumboVADConfiguration.clampSilenceHoldMs(vadSilenceHoldMs)
            if clamped != vadSilenceHoldMs { vadSilenceHoldMs = clamped; return }
            userDefaults.set(clamped, forKey: Keys.vadSilenceHoldMs)
        }
    }

    /// Software input microphone gain percentage (`0...200`, default `100%`) with soft-knee limiting.
    @Published public var inputMicGainPercent: Double {
        didSet {
            let clamped = MumboMicGainLimiter.sanitizePercent(inputMicGainPercent)
            if clamped != inputMicGainPercent { inputMicGainPercent = clamped; return }
            userDefaults.set(clamped, forKey: Keys.inputMicGainPercent)
        }
    }

    /// Normalized input microphone gain multiplier (`0.0...2.0`).
    public var inputMicGain: Float {
        MumboMicGainLimiter.sanitizeGain(Float(inputMicGainPercent / 100.0))
    }

    /// Multichannel soundcard input mapping (Mono `1..N` or Stereo Pair `L,R`), clamped safely on device changes.
    @Published public var inputChannelMapping: MumboInputChannelMapping {
        didSet {
            let clamped = inputChannelMapping.clamped(forDeviceChannelCount: MumboInputChannelMapping.maxAllowedChannelIndex)
            if clamped != inputChannelMapping {
                inputChannelMapping = clamped
                return
            }
            if let data = try? JSONEncoder().encode(clamped) {
                userDefaults.set(data, forKey: Keys.inputChannelMapping)
            }
        }
    }

    /// Clamps persisted input channel mapping indices safely when an input device drops channel count.
    public func clampInputChannelMapping(forDeviceChannelCount channelCount: Int) {
        guard channelCount > 0 else { return }
        if isClampingInputChannelMapping {
            if let pending = pendingClampDeviceChannelCount {
                pendingClampDeviceChannelCount = min(pending, channelCount)
            } else {
                pendingClampDeviceChannelCount = channelCount
            }
            return
        }
        isClampingInputChannelMapping = true
        defer {
            isClampingInputChannelMapping = false
            pendingClampDeviceChannelCount = nil
        }
        var targetChannelCount: Int? = channelCount
        var passCount = 0
        while let nextCount = targetChannelCount, passCount < 4 {
            passCount += 1
            pendingClampDeviceChannelCount = nil
            let clamped = inputChannelMapping.clamped(forDeviceChannelCount: nextCount)
            if clamped != inputChannelMapping {
                inputChannelMapping = clamped
            }
            targetChannelCount = pendingClampDeviceChannelCount
        }
    }

    /// Whether sidetone preference is enabled (audible AU sidetone DSP bus routing is out of scope here).
    @Published public var sidetoneEnabled: Bool {
        didSet { userDefaults.set(sidetoneEnabled, forKey: Keys.sidetoneEnabled) }
    }

    /// Persisted sidetone monitor volume percentage (`0...100`, default `50%`).
    @Published public var sidetoneVolumePercent: Double {
        didSet {
            let clamped = Self.clampSidetoneVolumePercent(sidetoneVolumePercent)
            if clamped != sidetoneVolumePercent { sidetoneVolumePercent = clamped; return }
            userDefaults.set(clamped, forKey: Keys.sidetoneVolumePercent)
        }
    }

    /// Persisted flag recording whether the user completed or dismissed the first-run VAD onboarding wizard.
    @Published public var hasCompletedVADOnboarding: Bool {
        didSet { userDefaults.set(hasCompletedVADOnboarding, forKey: Keys.hasCompletedVADOnboarding) }
    }

    /// Current VAD configuration derived from persisted thresholds and silence hold duration.
    public var vadConfiguration: MumboVADConfiguration {
        MumboVADConfiguration(
            lowerThreshold: vadLowerThreshold,
            upperThreshold: vadUpperThreshold,
            holdDurationSeconds: Double(vadSilenceHoldMs) / 1_000.0
        )
    }

    @Published public var voiceProcessingEnabled: Bool {
        didSet { userDefaults.set(voiceProcessingEnabled, forKey: Keys.voiceProcessingEnabled) }
    }

    /// When enabled, prefers non-ducking desktop voice mode (in-app WebRTC software AEC3/NS/HPF)
    /// and disallows Apple system VPIO. Defaults to `true` on macOS, `false` on iOS/iPadOS.
    @Published public var nonDuckingVoiceModeEnabled: Bool {
        didSet { userDefaults.set(nonDuckingVoiceModeEnabled, forKey: Keys.nonDuckingVoiceModeEnabled) }
    }

    /// Persisted 5-tier on-device voice enhancement preference (ADR 0006, default `.standard`).
    /// Never stores biometric voiceprint vectors.
    @Published public var voiceEnhancementTier: VoiceEnhancementTier {
        didSet { userDefaults.set(voiceEnhancementTier.rawValue, forKey: Keys.voiceEnhancementTier) }
    }

    /// Optional user-configured HTTPS mirror base URL for on-demand voice model downloads.
    /// Empty string uses the manifest's default mirrors.
    @Published public var voiceModelMirrorURL: String {
        didSet {
            let trimmed = voiceModelMirrorURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != voiceModelMirrorURL {
                voiceModelMirrorURL = trimmed
                return
            }
            if trimmed.isEmpty {
                userDefaults.removeObject(forKey: Keys.voiceModelMirrorURL)
            } else {
                userDefaults.set(trimmed, forKey: Keys.voiceModelMirrorURL)
            }
        }
    }

    /// Enables Mumbo's post-VAD automatic gain control (default `true` for voice;
    /// automatically bypassed in Music Hi-Fi / Hi-Res Audio mode). WebRTC pre-VAD capture AGC is always off.
    @Published public var autoGainControlEnabled: Bool {
        didSet { userDefaults.set(autoGainControlEnabled, forKey: Keys.autoGainControlEnabled) }
    }

    /// Persisted target Opus bitrate in bps (`12_000...510_000`, default `128_000`).
    @Published public var audioBitrateBps: Int {
        didSet {
            let clamped = AudioProfilePreset.clampBitrateBps(audioBitrateBps)
            if clamped != audioBitrateBps { audioBitrateBps = clamped; return }
            userDefaults.set(clamped, forKey: Keys.audioBitrateBps)
        }
    }

    /// Persisted Hi-Res Audio toggle enabling 48 kHz stereo, DTX off (`TF_NO_DTX`),
    /// RED + in-band FEC on, and bypassing voice AEC/NS/AGC.
    @Published public var hiResAudioEnabled: Bool {
        didSet { userDefaults.set(hiResAudioEnabled, forKey: Keys.hiResAudioEnabled) }
    }

    /// Derived user audio quality preferences forwarded to `VoiceTransport`.
    public var audioQualityPreferences: UserAudioQualityPreferences {
        UserAudioQualityPreferences(
            targetBitrateBps: audioBitrateBps,
            hiResAudioEnabled: hiResAudioEnabled,
            voiceProcessingEnabled: voiceProcessingEnabled,
            voiceEnhancementTier: voiceEnhancementTier,
            preferNonDuckingVoiceMode: nonDuckingVoiceModeEnabled
        )
    }

    /// Selectable bitrate tiers for the UI picker, preserving any custom valid persisted bitrate.
    public var selectableAudioBitrateTiersBps: [Int] {
        var tiers = Set(Self.supportedAudioBitrateTiersBps)
        tiers.insert(AudioProfilePreset.clampBitrateBps(audioBitrateBps))
        return tiers.sorted()
    }

    /// Human-readable label for a target Opus bitrate tier.
    nonisolated public static func audioBitrateTierLabel(for bps: Int) -> String {
        let kbps = Int((Double(bps) / 1_000.0).rounded())
        if bps == defaultAudioBitrateBps {
            return "\(kbps) kbps (Default)"
        }
        return "\(kbps) kbps"
    }

    @Published public var pluginHostBufferFrames: Int {
        didSet {
            let snapped = Self.nearestBufferFrameTier(to: pluginHostBufferFrames)
            if snapped != pluginHostBufferFrames { pluginHostBufferFrames = snapped; return }
            userDefaults.set(snapped, forKey: Keys.pluginHostBufferFrames)
        }
    }

    @Published public var globalOutputVolume: Double {
        didSet {
            let snapped = Self.snapGlobalOutputVolume(globalOutputVolume)
            if snapped != globalOutputVolume { globalOutputVolume = snapped; return }
            userDefaults.set(snapped, forKey: Keys.globalOutputVolume)
        }
    }

    @Published public var speakerOutputPreferred: Bool {
        didSet { userDefaults.set(speakerOutputPreferred, forKey: Keys.speakerOutputPreferred) }
    }

    @Published public var showPTTButton: Bool {
        didSet { userDefaults.set(showPTTButton, forKey: Keys.showPTTButton) }
    }

    @Published public var transmitMode: MumboTransmitMode {
        didSet { userDefaults.set(transmitMode.rawValue, forKey: Keys.transmitMode) }
    }

    @Published public var prioritySpeakerDuckingEnabled: Bool {
        didSet { userDefaults.set(prioritySpeakerDuckingEnabled, forKey: Keys.prioritySpeakerDuckingEnabled) }
    }

    @Published public var prioritySpeakerDuckFactor: Double {
        didSet {
            let clamped = Self.clampDuckFactor(prioritySpeakerDuckFactor)
            if clamped != prioritySpeakerDuckFactor { prioritySpeakerDuckFactor = clamped; return }
            userDefaults.set(clamped, forKey: Keys.prioritySpeakerDuckFactor)
        }
    }

    /// Experimental opt-in TTS voice announcements master switch (default `false`, `#30-D4=B`).
    @Published public var ttsEnabled: Bool {
        didSet { userDefaults.set(ttsEnabled, forKey: Keys.ttsEnabled) }
    }

    /// Granular event filter for experimental TTS voice announcements (11 events).
    @Published public var ttsEnabledEvents: Set<TTSEvent> {
        didSet { persistTTSEnabledEvents() }
    }

    /// Whether TTS detects utterance language automatically via `NaturalLanguage` / script fallback.
    @Published public var ttsAutoDetectLanguage: Bool {
        didSet { userDefaults.set(ttsAutoDetectLanguage, forKey: Keys.ttsAutoDetectLanguage) }
    }

    /// Current derived TTS announcement configuration.
    public var ttsConfiguration: TTSConfiguration {
        TTSConfiguration(
            isEnabled: ttsEnabled,
            enabledEvents: ttsEnabledEvents,
            autoDetectLanguage: ttsAutoDetectLanguage
        )
    }

    public func isTTSEventEnabled(_ event: TTSEvent) -> Bool {
        ttsEnabledEvents.contains(event)
    }

    public func setTTSEvent(_ event: TTSEvent, enabled: Bool) {
        if enabled {
            ttsEnabledEvents.insert(event)
        } else {
            ttsEnabledEvents.remove(event)
        }
    }

    @Published public var notificationsEnabled: Bool {
        didSet { userDefaults.set(notificationsEnabled, forKey: Keys.notificationsEnabled) }
    }

    @Published public var notificationPreferences: MumboNotificationPreferences {
        didSet { persistNotificationPreferences() }
    }

    @Published public var defaultLogLevel: MumboLogLevel {
        didSet { userDefaults.set(defaultLogLevel.label, forKey: Keys.defaultLogLevel) }
    }

    @Published public var logCategoryOverrides: [MumboLogCategory: MumboLogLevel] {
        didSet { persistLogCategoryOverrides() }
    }

    /// Enables automatic reconnection after transient control/media drops (`#21-D3=A`, default on).
    @Published public var autoReconnectEnabled: Bool {
        didSet { userDefaults.set(autoReconnectEnabled, forKey: Keys.autoReconnectEnabled) }
    }

    /// Diagnostic toggle forcing WebRTC media through TURN/TCP(TLS) relay (`#21-D2=B`, default off).
    @Published public var forceRelayEnabled: Bool {
        didSet { userDefaults.set(forceRelayEnabled, forKey: Keys.forceRelayEnabled) }
    }

    /// Opt-in toggle for automatically subscribing to remote live video streams on channel join (default `false`).
    @Published public var autoWatchLiveStreams: Bool {
        didSet { userDefaults.set(autoWatchLiveStreams, forKey: Keys.autoWatchLiveStreams) }
    }

    /// Default screen-share capture quality preset for Track 1 Direct Screen Share (default `1080p60`).
    @Published public var defaultScreenSharePreset: ScreenShareQualityPreset {
        didSet { userDefaults.set(defaultScreenSharePreset.rawValue, forKey: Keys.defaultScreenSharePreset) }
    }

    /// Enables deferred background update checks on launch (default `true`).
    @Published public var autoCheckForUpdatesEnabled: Bool {
        didSet { userDefaults.set(autoCheckForUpdatesEnabled, forKey: Keys.autoCheckForUpdatesEnabled) }
    }

    /// Release channel for in-app update checks (`stable` default, `preview` opt-in).
    @Published public var updateChannel: UpdateChannel {
        didSet { userDefaults.set(updateChannel.rawValue, forKey: Keys.updateChannel) }
    }

    /// Optional custom HTTPS manifest URL or mirror base URL for in-app update checks.
    /// Empty string uses the official GitHub Releases feed for `updateChannel`.
    @Published public var customUpdateManifestURL: String {
        didSet {
            let trimmed = customUpdateManifestURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != customUpdateManifestURL {
                customUpdateManifestURL = trimmed
                return
            }
            if trimmed.isEmpty {
                userDefaults.removeObject(forKey: Keys.customUpdateManifestURL)
            } else {
                userDefaults.set(trimmed, forKey: Keys.customUpdateManifestURL)
            }
        }
    }

    /// Optional SemVer string skipped by the user for automatic background update prompts.
    @Published public var skippedUpdateVersion: String? {
        didSet {
            let trimmed = skippedUpdateVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
            if normalized != skippedUpdateVersion {
                skippedUpdateVersion = normalized
                return
            }
            if let normalized {
                userDefaults.set(normalized, forKey: Keys.skippedUpdateVersion)
            } else {
                userDefaults.removeObject(forKey: Keys.skippedUpdateVersion)
            }
        }
    }

    /// Unix timestamp of the last successful update manifest check.
    @Published public var lastUpdateCheckTimestamp: TimeInterval? {
        didSet {
            guard let ts = lastUpdateCheckTimestamp, ts.isFinite, ts > 0 else {
                if lastUpdateCheckTimestamp != nil {
                    lastUpdateCheckTimestamp = nil
                    return
                }
                userDefaults.removeObject(forKey: Keys.lastUpdateCheckTimestamp)
                return
            }
            userDefaults.set(ts, forKey: Keys.lastUpdateCheckTimestamp)
        }
    }

    /// Derived transport connection options honoring persisted `autoReconnectEnabled` and `forceRelayEnabled`.
    public var voiceConnectionOptions: VoiceConnectionOptions {
        VoiceConnectionOptions(
            singlePeerConnection: true,
            autoReconnect: autoReconnectEnabled,
            forceRelay: forceRelayEnabled
        )
    }

    /// Persisted per-user audio overrides grouped by canonical `serverKey` -> `identity`.
    /// Default entries (`volume == 1.0 && !isLocallyMuted`) and empty server maps are pruned automatically.
    @Published public private(set) var participantAudioPreferencesByServer: [String: [String: ParticipantAudioPreference]]

    /// Persisted per-user local friends, ignore entries (with optional voice-unmute override),
    /// and custom user notes grouped strictly by canonical `serverKey` -> `userIdentity`.
    /// Default entries and empty server maps are pruned automatically.
    @Published public private(set) var participantSocialPreferencesByServer: [String: [String: ParticipantSocialPreference]]

    /// Whether locally hidden channels are shown in the channel tree.
    @Published public var showHiddenChannels: Bool {
        didSet { userDefaults.set(showHiddenChannels, forKey: Keys.showHiddenChannels) }
    }

    /// Persisted per-server channel pin & hide sets keyed by canonical server URL (`scheme://host[:port][/path]`).
    @Published public private(set) var channelDisplayPreferencesByServer: [String: ChannelDisplayPreferences]

    /// Persisted user preference for downlink audio mode (`.mixed` default / `.direct`, ADR-0009).
    @Published public var downlinkAudioMode: MumboDownlinkAudioMode {
        didSet { userDefaults.set(downlinkAudioMode.rawValue, forKey: Keys.downlinkAudioMode) }
    }

    /// Persisted per-`(serverKey, remoteUserIdentity)` manual track split-out set (`Independent Track` vs `Server Mix`).
    /// Persists across channels and reconnects on the same server; empty server buckets are pruned automatically.
    @Published public private(set) var manualSplitParticipantIDsByServer: [String: Set<String>]

    /// Persisted per-server locally ignored participant identities keyed by canonical `serverKey`.
    @Published public private(set) var ignoredParticipantIDsByServer: [String: Set<String>]

    public init(
        userDefaults: UserDefaults = .standard,
        participantAudioStorageKey: String = MumboPreferencesStore.defaultParticipantAudioStorageKey,
        channelDisplayStorageKey: String = MumboPreferencesStore.defaultChannelDisplayStorageKey,
        ignoredParticipantsStorageKey: String = MumboPreferencesStore.defaultIgnoredParticipantsStorageKey,
        participantSocialStorageKey: String = MumboPreferencesStore.defaultParticipantSocialStorageKey,
        manualSplitParticipantsStorageKey: String = MumboPreferencesStore.defaultManualSplitParticipantsStorageKey
    ) {
        self.userDefaults = userDefaults
        self.participantAudioStorageKey = participantAudioStorageKey
        self.channelDisplayStorageKey = channelDisplayStorageKey
        self.ignoredParticipantsStorageKey = ignoredParticipantsStorageKey
        self.participantSocialStorageKey = participantSocialStorageKey
        self.manualSplitParticipantsStorageKey = manualSplitParticipantsStorageKey

        self.colorSchemeOption = userDefaults.string(forKey: Keys.colorSchemeOption)
            .flatMap(MumboColorSchemeOption.init(rawValue:)) ?? .system
        self.downlinkAudioMode = userDefaults.string(forKey: Keys.downlinkAudioMode)
            .flatMap(MumboDownlinkAudioMode.init(rawValue:)) ?? .mixed

        let savedHotkey = userDefaults.object(forKey: Keys.pttHotkeyCode) as? Int
        let resolvedHotkey = savedHotkey ?? MumboPTTHotkeyOption.space.rawValue
        let savedBinding: MumboPTTBinding? = {
            guard let data = userDefaults.data(forKey: Keys.pttBinding),
                  let decoded = try? JSONDecoder().decode(MumboPTTBinding.self, from: data),
                  decoded.isValid else {
                return nil
            }
            return decoded
        }()
        if let savedBinding {
            self.pttBinding = savedBinding
            self.pttHotkeyCode = savedBinding.kind == .mouseButton ? resolvedHotkey : savedBinding.code
        } else {
            self.pttBinding = MumboPTTBinding.fromLegacyKeyCode(resolvedHotkey)
            self.pttHotkeyCode = resolvedHotkey
        }

        let savedVADScaleVersion = userDefaults.object(forKey: Keys.vadThresholdScaleVersion) as? Int ?? 0
        let rawSavedLower = Self.readFloat(from: userDefaults, key: Keys.vadLowerThreshold)
        let rawSavedUpper = Self.readFloat(from: userDefaults, key: Keys.vadUpperThreshold)
        if savedVADScaleVersion < Self.currentVADThresholdScaleVersion {
            // Migrate legacy unversioned linear VAD thresholds cleanly to log-dBFS defaults (-45 / -30 dBFS).
            let migratedLower = MumboVADConfiguration.defaultLowerThreshold
            let migratedUpper = MumboVADConfiguration.defaultUpperThreshold
            self.vadLowerThreshold = migratedLower
            self.vadUpperThreshold = migratedUpper
            if rawSavedLower != nil || rawSavedUpper != nil {
                userDefaults.set(migratedLower, forKey: Keys.vadLowerThreshold)
                userDefaults.set(migratedUpper, forKey: Keys.vadUpperThreshold)
                userDefaults.set(Self.currentVADThresholdScaleVersion, forKey: Keys.vadThresholdScaleVersion)
            }
        } else {
            let clampedLower = Self.sanitizeVADLowerThreshold(
                rawSavedLower ?? MumboVADConfiguration.defaultLowerThreshold
            )
            let clampedUpper = Self.sanitizeVADUpperThreshold(
                rawSavedUpper ?? MumboVADConfiguration.defaultUpperThreshold,
                lower: clampedLower
            )
            self.vadLowerThreshold = clampedLower
            self.vadUpperThreshold = clampedUpper
        }

        let savedHoldMs = userDefaults.object(forKey: Keys.vadSilenceHoldMs) as? Int
            ?? MumboVADConfiguration.defaultSilenceHoldMs
        self.vadSilenceHoldMs = MumboVADConfiguration.clampSilenceHoldMs(savedHoldMs)

        let savedMicGainPercent: Double = {
            if let num = userDefaults.object(forKey: Keys.inputMicGainPercent) as? NSNumber,
               CFGetTypeID(num) != CFBooleanGetTypeID() {
                return num.doubleValue
            }
            return MumboMicGainLimiter.defaultPercent
        }()
        self.inputMicGainPercent = MumboMicGainLimiter.sanitizePercent(savedMicGainPercent)

        self.inputChannelMapping = Self.loadInputChannelMapping(from: userDefaults, key: Keys.inputChannelMapping)

        self.sidetoneEnabled = userDefaults.object(forKey: Keys.sidetoneEnabled) as? Bool ?? false
        let savedSidetoneVolume: Double = {
            if let num = userDefaults.object(forKey: Keys.sidetoneVolumePercent) as? NSNumber,
               CFGetTypeID(num) != CFBooleanGetTypeID() {
                return num.doubleValue
            }
            return 50.0
        }()
        self.sidetoneVolumePercent = Self.clampSidetoneVolumePercent(savedSidetoneVolume)

        self.hasCompletedVADOnboarding = userDefaults.object(forKey: Keys.hasCompletedVADOnboarding) as? Bool ?? false

        self.voiceProcessingEnabled = userDefaults.object(forKey: Keys.voiceProcessingEnabled) as? Bool ?? true
        self.nonDuckingVoiceModeEnabled = userDefaults.object(forKey: Keys.nonDuckingVoiceModeEnabled) as? Bool
            ?? UserAudioQualityPreferences.defaultPreferNonDuckingVoiceMode
        self.voiceEnhancementTier = userDefaults.string(forKey: Keys.voiceEnhancementTier)
            .flatMap(VoiceEnhancementTier.init(rawValue:)) ?? .standard
        self.voiceModelMirrorURL = (userDefaults.string(forKey: Keys.voiceModelMirrorURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.autoGainControlEnabled = userDefaults.object(forKey: Keys.autoGainControlEnabled) as? Bool ?? true
        let savedBitrate = userDefaults.object(forKey: Keys.audioBitrateBps) as? Int
            ?? Self.defaultAudioBitrateBps
        self.audioBitrateBps = AudioProfilePreset.clampBitrateBps(savedBitrate)
        self.hiResAudioEnabled = userDefaults.object(forKey: Keys.hiResAudioEnabled) as? Bool ?? false

        let savedFrames = userDefaults.object(forKey: Keys.pluginHostBufferFrames) as? Int ?? 480
        self.pluginHostBufferFrames = Self.nearestBufferFrameTier(to: savedFrames)

        let savedGlobalVolume: Double = {
            if let num = userDefaults.object(forKey: Keys.globalOutputVolume) as? NSNumber,
               CFGetTypeID(num) != CFBooleanGetTypeID() {
                return num.doubleValue
            }
            return Self.globalOutputVolumeDefault
        }()
        self.globalOutputVolume = Self.snapGlobalOutputVolume(savedGlobalVolume)

        self.speakerOutputPreferred = userDefaults.object(forKey: Keys.speakerOutputPreferred) as? Bool ?? true

        self.showPTTButton = userDefaults.object(forKey: Keys.showPTTButton) as? Bool ?? false
        self.transmitMode = userDefaults.string(forKey: Keys.transmitMode)
            .flatMap(MumboTransmitMode.init(rawValue:)) ?? .vad

        self.prioritySpeakerDuckingEnabled = userDefaults.object(forKey: Keys.prioritySpeakerDuckingEnabled) as? Bool ?? true
        let savedDuckFactor: Double = {
            if let num = userDefaults.object(forKey: Keys.prioritySpeakerDuckFactor) as? NSNumber,
               CFGetTypeID(num) != CFBooleanGetTypeID() {
                return num.doubleValue
            }
            return 0.25
        }()
        self.prioritySpeakerDuckFactor = Self.clampDuckFactor(savedDuckFactor)

        self.ttsEnabled = userDefaults.object(forKey: Keys.ttsEnabled) as? Bool ?? false
        self.ttsEnabledEvents = Self.loadTTSEnabledEvents(from: userDefaults, key: Keys.ttsEnabledEvents)
        self.ttsAutoDetectLanguage = userDefaults.object(forKey: Keys.ttsAutoDetectLanguage) as? Bool ?? true

        self.notificationsEnabled = userDefaults.object(forKey: Keys.notificationsEnabled) as? Bool ?? false
        self.notificationPreferences = Self.loadNotificationPreferences(from: userDefaults)
        self.defaultLogLevel = userDefaults.string(forKey: Keys.defaultLogLevel)
            .flatMap(MumboLogLevel.init(parsing:)) ?? .info
        self.logCategoryOverrides = Self.loadLogCategoryOverrides(from: userDefaults)
        self.autoReconnectEnabled = userDefaults.object(forKey: Keys.autoReconnectEnabled) as? Bool ?? true
        self.forceRelayEnabled = userDefaults.object(forKey: Keys.forceRelayEnabled) as? Bool ?? false
        self.autoWatchLiveStreams = userDefaults.object(forKey: Keys.autoWatchLiveStreams) as? Bool ?? false
        self.defaultScreenSharePreset = userDefaults.string(forKey: Keys.defaultScreenSharePreset)
            .flatMap(ScreenShareQualityPreset.init(rawValue:)) ?? .p1080_60

        self.autoCheckForUpdatesEnabled = userDefaults.object(forKey: Keys.autoCheckForUpdatesEnabled) as? Bool ?? true
        self.updateChannel = userDefaults.string(forKey: Keys.updateChannel)
            .flatMap(UpdateChannel.init(rawValue:)) ?? .stable
        self.customUpdateManifestURL = (userDefaults.string(forKey: Keys.customUpdateManifestURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let savedSkippedVersion = userDefaults.string(forKey: Keys.skippedUpdateVersion)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.skippedUpdateVersion = (savedSkippedVersion?.isEmpty == false) ? savedSkippedVersion : nil
        let savedCheckTimestamp: TimeInterval? = {
            guard let num = userDefaults.object(forKey: Keys.lastUpdateCheckTimestamp) as? NSNumber,
                  CFGetTypeID(num) != CFBooleanGetTypeID() else {
                return nil
            }
            let ts = num.doubleValue
            return (ts.isFinite && ts > 0) ? ts : nil
        }()
        self.lastUpdateCheckTimestamp = savedCheckTimestamp

        self.participantAudioPreferencesByServer = Self.loadParticipantAudioPreferences(
            from: userDefaults,
            key: participantAudioStorageKey
        )
        self.participantSocialPreferencesByServer = Self.loadParticipantSocialPreferences(
            from: userDefaults,
            key: participantSocialStorageKey
        )
        self.showHiddenChannels = userDefaults.object(forKey: Keys.showHiddenChannels) as? Bool ?? false
        self.channelDisplayPreferencesByServer = Self.loadChannelDisplayPreferences(
            from: userDefaults,
            key: channelDisplayStorageKey
        )
        self.ignoredParticipantIDsByServer = Self.loadIgnoredParticipantIDs(
            from: userDefaults,
            key: ignoredParticipantsStorageKey
        )
        self.manualSplitParticipantIDsByServer = Self.loadManualSplitParticipantIDs(
            from: userDefaults,
            key: manualSplitParticipantsStorageKey
        )
    }

    // MARK: - Canonical Per-(Server, RemoteUser) Manual Split Persistence (ADR-0009)

    public func manualSplitParticipants(forServerKey serverKey: String) -> Set<String> {
        guard let normalizedServer = Self.normalizedComponent(serverKey) else { return [] }
        return manualSplitParticipantIDsByServer[normalizedServer] ?? []
    }

    public func isParticipantManuallySplit(serverKey: String, identity: String) -> Bool {
        guard let normalizedIdentity = Self.normalizedComponent(identity) else { return false }
        return manualSplitParticipants(forServerKey: serverKey).contains(normalizedIdentity)
    }

    public func setParticipantManuallySplit(serverKey: String, identity: String, split: Bool) {
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity),
              MumboAudioMixSpeakerPreference.isValidSpeakerKey(normalizedIdentity) else {
            return
        }
        var current = manualSplitParticipantIDsByServer[normalizedServer] ?? []
        if split {
            current.insert(normalizedIdentity)
        } else {
            current.remove(normalizedIdentity)
        }
        var next = manualSplitParticipantIDsByServer
        if current.isEmpty {
            next.removeValue(forKey: normalizedServer)
        } else {
            next[normalizedServer] = current
        }
        if next != manualSplitParticipantIDsByServer {
            manualSplitParticipantIDsByServer = next
            persistManualSplitParticipantIDs()
        }
    }

    public func resetManualSplitParticipants(forServerKey serverKey: String) {
        guard let normalizedServer = Self.normalizedComponent(serverKey) else { return }
        guard manualSplitParticipantIDsByServer[normalizedServer] != nil else { return }
        manualSplitParticipantIDsByServer.removeValue(forKey: normalizedServer)
        persistManualSplitParticipantIDs()
    }

    private func persistManualSplitParticipantIDs() {
        let encodable = manualSplitParticipantIDsByServer.mapValues { $0.sorted() }
        if encodable.isEmpty {
            userDefaults.removeObject(forKey: manualSplitParticipantsStorageKey)
            return
        }
        if let data = try? JSONSerialization.data(withJSONObject: encodable, options: [.sortedKeys]) {
            userDefaults.set(data, forKey: manualSplitParticipantsStorageKey)
        }
    }

    /// Tolerantly loads persisted per-`(serverKey, remoteUserIdentity)` manual split sets.
    /// Corrupted bytes, unknown/legacy shapes, non-string elements, or reserved `mumbo-mixer` entries
    /// are ignored safely without crashing.
    private static func loadManualSplitParticipantIDs(
        from userDefaults: UserDefaults,
        key: String
    ) -> [String: Set<String>] {
        guard let data = userDefaults.data(forKey: key),
              let rawRoot = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return [:]
        }
        var result: [String: Set<String>] = [:]
        for (rawServer, value) in rawRoot {
            guard let serverKey = normalizedComponent(rawServer),
                  let rawItems = value as? [Any] else {
                continue
            }
            var cleaned: Set<String> = []
            for item in rawItems {
                guard let rawID = item as? String,
                      let identity = normalizedComponent(rawID),
                      MumboAudioMixSpeakerPreference.isValidSpeakerKey(identity) else {
                    continue
                }
                cleaned.insert(identity)
            }
            if !cleaned.isEmpty {
                result[serverKey] = cleaned
            }
        }
        return result
    }

    // MARK: - Canonical Server-Scoped Ignored Users

    public func ignoredParticipants(forServerKey serverKey: String) -> Set<String> {
        guard let normalizedServer = Self.normalizedComponent(serverKey) else { return [] }
        var combined = ignoredParticipantIDsByServer[normalizedServer] ?? []
        if let social = participantSocialPreferencesByServer[normalizedServer] {
            for (identity, pref) in social where pref.isIgnored {
                combined.insert(identity)
            }
        }
        return combined
    }

    public func isParticipantIgnored(serverKey: String, identity: String) -> Bool {
        guard let normalizedIdentity = Self.normalizedComponent(identity) else { return false }
        return ignoredParticipants(forServerKey: serverKey).contains(normalizedIdentity)
    }

    public func setParticipantIgnored(serverKey: String, identity: String, ignored: Bool) {
        setParticipantIgnored(serverKey: serverKey, identity: identity, isIgnored: ignored)
    }

    private func syncIgnoredParticipantID(_ normalizedIdentity: String, serverKey normalizedServer: String, isIgnored: Bool) {
        var current = ignoredParticipantIDsByServer[normalizedServer] ?? []
        if isIgnored {
            current.insert(normalizedIdentity)
        } else {
            current.remove(normalizedIdentity)
        }
        if current.isEmpty {
            ignoredParticipantIDsByServer.removeValue(forKey: normalizedServer)
        } else {
            ignoredParticipantIDsByServer[normalizedServer] = current
        }
        persistIgnoredParticipantIDs()
    }

    private func persistIgnoredParticipantIDs() {
        let encodable = ignoredParticipantIDsByServer.mapValues { $0.sorted() }
        if encodable.isEmpty {
            userDefaults.removeObject(forKey: ignoredParticipantsStorageKey)
            return
        }
        if let data = try? JSONSerialization.data(withJSONObject: encodable, options: [.sortedKeys]) {
            userDefaults.set(data, forKey: ignoredParticipantsStorageKey)
        }
    }

    private static func loadIgnoredParticipantIDs(
        from userDefaults: UserDefaults,
        key: String
    ) -> [String: Set<String>] {
        guard let data = userDefaults.data(forKey: key),
              let raw = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return [:]
        }
        var result: [String: Set<String>] = [:]
        for (rawServer, value) in raw {
            guard let serverKey = normalizedComponent(rawServer),
                  let list = value as? [String] else {
                continue
            }
            let cleaned = Set(list.compactMap(normalizedComponent))
            if !cleaned.isEmpty {
                result[serverKey] = cleaned
            }
        }
        return result
    }

    // MARK: - Canonical Server-URL-Scoped Channel Pin & Hide Persistence

    public func channelDisplayPreferences(forServerURL baseURLString: String) -> ChannelDisplayPreferences {
        let canonical = MumboServerURLNormalizer.channelPrefsServerKey(baseURLString: baseURLString)
        guard !canonical.isEmpty else { return ChannelDisplayPreferences() }
        return channelDisplayPreferencesByServer[canonical] ?? ChannelDisplayPreferences()
    }

    public func isChannelPinned(serverURL baseURLString: String, channelID: String) -> Bool {
        guard let normalizedID = Self.normalizedComponent(channelID) else { return false }
        return channelDisplayPreferences(forServerURL: baseURLString).pinnedChannelIDs.contains(normalizedID)
    }

    public func isChannelHidden(serverURL baseURLString: String, channelID: String) -> Bool {
        guard let normalizedID = Self.normalizedComponent(channelID) else { return false }
        return channelDisplayPreferences(forServerURL: baseURLString).hiddenChannelIDs.contains(normalizedID)
    }

    public func setChannelPinned(serverURL baseURLString: String, channelID: String, pinned: Bool) {
        let canonical = MumboServerURLNormalizer.channelPrefsServerKey(baseURLString: baseURLString)
        guard !canonical.isEmpty, let normalizedID = Self.normalizedComponent(channelID) else { return }
        var prefs = channelDisplayPreferencesByServer[canonical] ?? ChannelDisplayPreferences()
        var pinnedSet = Set(prefs.pinnedChannelIDs)
        var hiddenSet = Set(prefs.hiddenChannelIDs)
        if pinned {
            pinnedSet.insert(normalizedID)
            hiddenSet.remove(normalizedID)
        } else {
            pinnedSet.remove(normalizedID)
        }
        prefs.pinnedChannelIDs = pinnedSet.sorted()
        prefs.hiddenChannelIDs = hiddenSet.sorted()
        storeChannelDisplayPreferences(prefs, forCanonicalServerURL: canonical)
    }

    public func setChannelHidden(serverURL baseURLString: String, channelID: String, hidden: Bool) {
        let canonical = MumboServerURLNormalizer.channelPrefsServerKey(baseURLString: baseURLString)
        guard !canonical.isEmpty, let normalizedID = Self.normalizedComponent(channelID) else { return }
        var prefs = channelDisplayPreferencesByServer[canonical] ?? ChannelDisplayPreferences()
        var pinnedSet = Set(prefs.pinnedChannelIDs)
        var hiddenSet = Set(prefs.hiddenChannelIDs)
        if hidden {
            hiddenSet.insert(normalizedID)
            pinnedSet.remove(normalizedID)
        } else {
            hiddenSet.remove(normalizedID)
        }
        prefs.pinnedChannelIDs = pinnedSet.sorted()
        prefs.hiddenChannelIDs = hiddenSet.sorted()
        storeChannelDisplayPreferences(prefs, forCanonicalServerURL: canonical)
    }

    private func storeChannelDisplayPreferences(
        _ preferences: ChannelDisplayPreferences,
        forCanonicalServerURL canonicalURL: String
    ) {
        var next = channelDisplayPreferencesByServer
        if preferences.isEmpty {
            next.removeValue(forKey: canonicalURL)
        } else {
            next[canonicalURL] = preferences
        }
        channelDisplayPreferencesByServer = next
        persistChannelDisplayPreferences()
    }

    private func persistChannelDisplayPreferences() {
        if channelDisplayPreferencesByServer.isEmpty {
            userDefaults.removeObject(forKey: channelDisplayStorageKey)
            return
        }
        if let data = try? JSONEncoder().encode(channelDisplayPreferencesByServer) {
            userDefaults.set(data, forKey: channelDisplayStorageKey)
        }
    }

    private static func loadChannelDisplayPreferences(
        from userDefaults: UserDefaults,
        key: String
    ) -> [String: ChannelDisplayPreferences] {
        guard let data = userDefaults.data(forKey: key),
              let rawRoot = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return [:]
        }
        var sanitized: [String: ChannelDisplayPreferences] = [:]
        for (rawKey, rawValue) in rawRoot {
            let canonical = MumboServerURLNormalizer.channelPrefsServerKey(baseURLString: rawKey)
            guard !canonical.isEmpty,
                  let dict = rawValue as? [String: Any] else {
                continue
            }
            let pinned = (dict["pinned_channel_ids"] as? [Any])?.compactMap { $0 as? String }.compactMap(normalizedComponent) ?? []
            let hidden = (dict["hidden_channel_ids"] as? [Any])?.compactMap { $0 as? String }.compactMap(normalizedComponent) ?? []
            let prefs = ChannelDisplayPreferences(pinnedChannelIDs: pinned, hiddenChannelIDs: hidden)
            if !prefs.isEmpty {
                sanitized[canonical] = prefs
            }
        }
        return sanitized
    }

    // MARK: - Notifications & Diagnostics Logging Preferences (Local-Only)

    public func resetNotificationPreferences() {
        notificationPreferences = .defaults
    }

    public func setLogCategoryOverride(_ level: MumboLogLevel?, for category: MumboLogCategory) {
        var next = logCategoryOverrides
        if let level {
            next[category] = level
        } else {
            next.removeValue(forKey: category)
        }
        logCategoryOverrides = next
    }

    public func resetLoggingPreferences() {
        defaultLogLevel = .info
        logCategoryOverrides = [:]
    }

    public func makeLogPolicy(environment: [String: String] = [:]) -> MumboLogPolicy {
        MumboLogPolicy(
            defaultLevel: .info,
            localDefaultLevel: defaultLogLevel,
            localCategoryOverrides: logCategoryOverrides,
            environment: environment
        )
    }

    public func effectiveLogLevel(
        for category: MumboLogCategory,
        environment: [String: String] = [:]
    ) -> MumboLogLevel {
        makeLogPolicy(environment: environment).effectiveLevel(for: category)
    }

    private func persistNotificationPreferences() {
        if let data = try? JSONEncoder().encode(notificationPreferences) {
            userDefaults.set(data, forKey: Keys.notificationPreferences)
        }
    }

    private func persistLogCategoryOverrides() {
        if logCategoryOverrides.isEmpty {
            userDefaults.removeObject(forKey: Keys.logCategoryOverrides)
            return
        }
        var rawMap: [String: String] = [:]
        rawMap.reserveCapacity(logCategoryOverrides.count)
        for (category, level) in logCategoryOverrides {
            rawMap[category.rawValue] = level.label
        }
        if let data = try? JSONEncoder().encode(rawMap) {
            userDefaults.set(data, forKey: Keys.logCategoryOverrides)
        }
    }

    private static func loadNotificationPreferences(
        from userDefaults: UserDefaults
    ) -> MumboNotificationPreferences {
        guard let data = userDefaults.data(forKey: Keys.notificationPreferences),
              let decoded = try? JSONDecoder().decode(MumboNotificationPreferences.self, from: data) else {
            return .defaults
        }
        return decoded
    }

    private static func loadLogCategoryOverrides(
        from userDefaults: UserDefaults
    ) -> [MumboLogCategory: MumboLogLevel] {
        guard let data = userDefaults.data(forKey: Keys.logCategoryOverrides),
              let rawMap = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        var parsed: [MumboLogCategory: MumboLogLevel] = [:]
        for (rawCategory, rawLevel) in rawMap {
            guard let category = MumboLogCategory(parsing: rawCategory),
                  let level = MumboLogLevel(parsing: rawLevel) else {
                continue
            }
            parsed[category] = level
        }
        return parsed
    }

    // MARK: - Canonical Per-User Audio Persistence

    public var storedParticipantAudioEntryCount: Int {
        participantAudioPreferencesByServer.values.reduce(0) { $0 + $1.count }
    }

    public func participantAudioPreference(serverKey: String, identity: String) -> ParticipantAudioPreference {
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return .default
        }
        return participantAudioPreferencesByServer[normalizedServer]?[normalizedIdentity] ?? .default
    }

    public func participantAudioPreferences(forServerKey serverKey: String) -> [String: ParticipantAudioPreference] {
        guard let normalizedServer = Self.normalizedComponent(serverKey) else {
            return [:]
        }
        return participantAudioPreferencesByServer[normalizedServer] ?? [:]
    }

    @discardableResult
    public func setParticipantVolume(
        serverKey: String,
        identity: String,
        volume: Double,
        snapToUnity: Bool = true
    ) -> Double {
        let resolvedVolume = snapToUnity
            ? ParticipantAudioPreference.snapVolume(volume)
            : ParticipantAudioPreference.clampVolume(volume)
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return resolvedVolume
        }
        var current = participantAudioPreferencesByServer[normalizedServer]?[normalizedIdentity] ?? .default
        current.volume = resolvedVolume
        storeParticipantAudioPreference(current, serverKey: normalizedServer, identity: normalizedIdentity)
        return resolvedVolume
    }

    public func setParticipantLocalMuted(
        serverKey: String,
        identity: String,
        muted: Bool
    ) {
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return
        }
        var current = participantAudioPreferencesByServer[normalizedServer]?[normalizedIdentity] ?? .default
        current.isLocallyMuted = muted
        storeParticipantAudioPreference(current, serverKey: normalizedServer, identity: normalizedIdentity)
    }

    public func resetParticipantAudioPreference(serverKey: String, identity: String) {
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return
        }
        storeParticipantAudioPreference(.default, serverKey: normalizedServer, identity: normalizedIdentity)
    }

    private func storeParticipantAudioPreference(
        _ preference: ParticipantAudioPreference,
        serverKey: String,
        identity: String
    ) {
        var next = participantAudioPreferencesByServer
        if preference.isDefault {
            next[serverKey]?.removeValue(forKey: identity)
            if next[serverKey]?.isEmpty == true {
                next.removeValue(forKey: serverKey)
            }
        } else {
            next[serverKey, default: [:]][identity] = ParticipantAudioPreference(
                volume: preference.volume,
                isLocallyMuted: preference.isLocallyMuted
            )
        }
        participantAudioPreferencesByServer = next
        persistParticipantAudioPreferences()
    }

    private func persistParticipantAudioPreferences() {
        if participantAudioPreferencesByServer.isEmpty {
            userDefaults.removeObject(forKey: participantAudioStorageKey)
            return
        }
        if let data = try? JSONEncoder().encode(participantAudioPreferencesByServer) {
            userDefaults.set(data, forKey: participantAudioStorageKey)
        }
    }

    private func persistTTSEnabledEvents() {
        let sortedRaw = ttsEnabledEvents.map(\.rawValue).sorted()
        if let data = try? JSONEncoder().encode(sortedRaw) {
            userDefaults.set(data, forKey: Keys.ttsEnabledEvents)
        }
    }

    private static func loadTTSEnabledEvents(
        from userDefaults: UserDefaults,
        key: String
    ) -> Set<TTSEvent> {
        guard let data = userDefaults.data(forKey: key),
              let rawArray = try? JSONDecoder().decode([String].self, from: data) else {
            return Set(TTSEvent.allCases)
        }
        return Set(rawArray.compactMap(TTSEvent.init(rawValue:)))
    }

    private static func normalizedComponent(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func clampDuckFactor(_ raw: Double) -> Double {
        if raw.isNaN { return 0.25 }
        return min(1.0, max(0.0, raw))
    }

    // MARK: - Unified 48 kHz Buffer Tiers & Global Output Volume Helpers

    nonisolated public static func nearestBufferFrameTier(to rawFrames: Int) -> Int {
        if rawFrames <= supportedBufferFrameTiers[0] {
            return supportedBufferFrameTiers[0]
        }
        if let last = supportedBufferFrameTiers.last, rawFrames >= last {
            return last
        }
        var best = supportedBufferFrameTiers[0]
        var bestDistance = abs(best - rawFrames)
        for tier in supportedBufferFrameTiers.dropFirst() {
            let distance = abs(tier - rawFrames)
            if distance < bestDistance {
                best = tier
                bestDistance = distance
            }
        }
        return best
    }

    nonisolated public static func bufferTierLabel(
        for frames: Int,
        sampleRateHz: Int = lockedSampleRateHz
    ) -> String {
        let rate = max(1, sampleRateHz)
        let ms = (Double(frames) * 1_000.0) / Double(rate)
        if abs(ms - ms.rounded()) < 0.05 {
            return "\(frames) frames (\(Int(ms.rounded())) ms)"
        }
        return String(format: "%d frames (%.1f ms)", frames, ms)
    }

    nonisolated public static func clampGlobalOutputVolume(_ raw: Double) -> Double {
        if raw.isNaN {
            return globalOutputVolumeDefault
        }
        if raw <= globalOutputVolumeRange.lowerBound {
            return globalOutputVolumeRange.lowerBound
        }
        if raw >= globalOutputVolumeRange.upperBound {
            return globalOutputVolumeRange.upperBound
        }
        return raw
    }

    nonisolated public static func snapGlobalOutputVolume(
        _ raw: Double,
        tolerance: Double = globalOutputVolumeDetentTolerance
    ) -> Double {
        let clamped = clampGlobalOutputVolume(raw)
        let effectiveTolerance = (tolerance.isNaN || tolerance < 0) ? 0.0 : tolerance
        if abs(clamped - globalOutputVolumeDefault) <= effectiveTolerance + 1e-12 {
            return globalOutputVolumeDefault
        }
        return clamped
    }

    nonisolated public static func isGlobalOutputVolumeAtUnityDetent(
        _ raw: Double,
        tolerance: Double = globalOutputVolumeDetentTolerance
    ) -> Bool {
        let clamped = clampGlobalOutputVolume(raw)
        let effectiveTolerance = (tolerance.isNaN || tolerance < 0) ? 0.0 : tolerance
        return abs(clamped - globalOutputVolumeDefault) <= effectiveTolerance + 1e-12
    }

    private static func clampSidetoneVolumePercent(_ raw: Double) -> Double {
        guard raw.isFinite else {
            if raw == .infinity { return 100.0 }
            if raw == -.infinity { return 0.0 }
            return 50.0
        }
        return min(100.0, max(0.0, raw))
    }

    private static func loadInputChannelMapping(from userDefaults: UserDefaults, key: String) -> MumboInputChannelMapping {
        guard let data = userDefaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(MumboInputChannelMapping.self, from: data) else {
            return .default
        }
        return decoded.clamped(forDeviceChannelCount: MumboInputChannelMapping.maxAllowedChannelIndex)
    }

    /// Tolerantly loads persisted per-user audio preferences.
    /// Corrupted bytes, unknown/legacy flat shapes, or malformed individual entries fall back safely
    /// without crashing and without leaking unkeyed legacy entries across servers.
    private static func loadParticipantAudioPreferences(
        from userDefaults: UserDefaults,
        key: String
    ) -> [String: [String: ParticipantAudioPreference]] {
        guard let data = userDefaults.data(forKey: key),
              let rawRoot = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return [:]
        }

        var sanitized: [String: [String: ParticipantAudioPreference]] = [:]
        for (rawServerKey, rawServerValue) in rawRoot {
            guard let serverKey = normalizedComponent(rawServerKey),
                  let rawUsers = rawServerValue as? [String: Any] else {
                // Skip legacy flat entries or corrupt server buckets safely to prevent cross-server leakage.
                continue
            }

            var validUsers: [String: ParticipantAudioPreference] = [:]
            for (rawIdentity, rawPrefValue) in rawUsers {
                guard let identity = normalizedComponent(rawIdentity),
                      let pref = decodeTolerantPreference(rawPrefValue),
                      !pref.isDefault else {
                    continue
                }
                validUsers[identity] = pref
            }

            if !validUsers.isEmpty {
                sanitized[serverKey] = validUsers
            }
        }
        return sanitized
    }

    private static func decodeTolerantPreference(_ rawValue: Any) -> ParticipantAudioPreference? {
        if let dict = rawValue as? [String: Any] {
            let volume: Double = {
                if let num = dict["volume"] as? NSNumber,
                   CFGetTypeID(num) != CFBooleanGetTypeID() {
                    return num.doubleValue
                }
                return ParticipantAudioPreference.defaultVolume
            }()
            let muted: Bool = {
                if let flag = dict["is_locally_muted"] as? Bool {
                    return flag
                }
                if let flag = dict["isLocallyMuted"] as? Bool {
                    return flag
                }
                return false
            }()
            return ParticipantAudioPreference(volume: volume, isLocallyMuted: muted)
        }
        return nil
    }

    // MARK: - Canonical Per-User Social Lists & Notes Persistence

    public var storedParticipantSocialEntryCount: Int {
        participantSocialPreferencesByServer.values.reduce(0) { $0 + $1.count }
    }

    public func participantSocialPreference(serverKey: String, identity: String) -> ParticipantSocialPreference {
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return .default
        }
        return participantSocialPreferencesByServer[normalizedServer]?[normalizedIdentity] ?? .default
    }

    public func participantSocialPreferences(forServerKey serverKey: String) -> [String: ParticipantSocialPreference] {
        guard let normalizedServer = Self.normalizedComponent(serverKey) else {
            return [:]
        }
        return participantSocialPreferencesByServer[normalizedServer] ?? [:]
    }

    public func isParticipantFriend(serverKey: String, identity: String) -> Bool {
        participantSocialPreference(serverKey: serverKey, identity: identity).isFriend
    }

    public func participantNote(serverKey: String, identity: String) -> String? {
        participantSocialPreference(serverKey: serverKey, identity: identity).note
    }

    /// Computes effective local voice mute combining audio preference with ignore-linked
    /// default mute and any independent manual unmute override.
    public func effectiveParticipantLocalMuted(serverKey: String, identity: String) -> Bool {
        let social = participantSocialPreference(serverKey: serverKey, identity: identity)
        let audio = participantAudioPreference(serverKey: serverKey, identity: identity)
        return social.effectiveLocalMuted(audioPreference: audio)
    }

    public func setParticipantFriend(
        serverKey: String,
        identity: String,
        isFriend: Bool
    ) {
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return
        }
        var current = participantSocialPreferencesByServer[normalizedServer]?[normalizedIdentity] ?? .default
        current.isFriend = isFriend
        storeParticipantSocialPreference(current, serverKey: normalizedServer, identity: normalizedIdentity)
    }

    /// Sets or clears ignore state for `(serverKey, identity)`.
    /// Ignoring a user resets `ignoreVoiceUnmuteOverride` to `false` so local voice mute applies by default.
    public func setParticipantIgnored(
        serverKey: String,
        identity: String,
        isIgnored: Bool
    ) {
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return
        }
        var current = participantSocialPreferencesByServer[normalizedServer]?[normalizedIdentity] ?? .default
        current.isIgnored = isIgnored
        current.ignoreVoiceUnmuteOverride = false
        storeParticipantSocialPreference(current, serverKey: normalizedServer, identity: normalizedIdentity)
        syncIgnoredParticipantID(normalizedIdentity, serverKey: normalizedServer, isIgnored: isIgnored)
    }

    /// Persists an independent manual per-user voice unmute override while the user remains ignored.
    public func setParticipantIgnoreVoiceUnmuteOverride(
        serverKey: String,
        identity: String,
        unmutedOverride: Bool
    ) {
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return
        }
        var current = participantSocialPreferencesByServer[normalizedServer]?[normalizedIdentity] ?? .default
        guard current.isIgnored else { return }
        current.ignoreVoiceUnmuteOverride = unmutedOverride
        storeParticipantSocialPreference(current, serverKey: normalizedServer, identity: normalizedIdentity)
    }

    /// Sets or clears a custom local note for `(serverKey, identity)`.
    /// Passing `nil` or whitespace-only clears the note and reverts display back to the server display name.
    @discardableResult
    public func setParticipantNote(
        serverKey: String,
        identity: String,
        note: String?
    ) -> String? {
        let normalizedNote = ParticipantSocialPreference.normalizeNote(note)
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return normalizedNote
        }
        var current = participantSocialPreferencesByServer[normalizedServer]?[normalizedIdentity] ?? .default
        current.note = normalizedNote
        storeParticipantSocialPreference(current, serverKey: normalizedServer, identity: normalizedIdentity)
        return normalizedNote
    }

    public func resetParticipantSocialPreference(serverKey: String, identity: String) {
        guard let normalizedServer = Self.normalizedComponent(serverKey),
              let normalizedIdentity = Self.normalizedComponent(identity) else {
            return
        }
        storeParticipantSocialPreference(.default, serverKey: normalizedServer, identity: normalizedIdentity)
    }

    private func storeParticipantSocialPreference(
        _ preference: ParticipantSocialPreference,
        serverKey: String,
        identity: String
    ) {
        var next = participantSocialPreferencesByServer
        let normalized = ParticipantSocialPreference(
            isFriend: preference.isFriend,
            isIgnored: preference.isIgnored,
            ignoreVoiceUnmuteOverride: preference.ignoreVoiceUnmuteOverride,
            note: preference.note
        )
        if normalized.isDefault {
            next[serverKey]?.removeValue(forKey: identity)
            if next[serverKey]?.isEmpty == true {
                next.removeValue(forKey: serverKey)
            }
        } else {
            next[serverKey, default: [:]][identity] = normalized
        }
        participantSocialPreferencesByServer = next
        persistParticipantSocialPreferences()
    }

    private func persistParticipantSocialPreferences() {
        if participantSocialPreferencesByServer.isEmpty {
            userDefaults.removeObject(forKey: participantSocialStorageKey)
            return
        }
        if let data = try? JSONEncoder().encode(participantSocialPreferencesByServer) {
            userDefaults.set(data, forKey: participantSocialStorageKey)
        }
    }

    /// Tolerantly loads persisted per-user social lists and notes.
    /// Corrupted bytes, legacy flat dictionaries, or malformed individual entries fall back safely
    /// without crashing and without leaking unkeyed entries across servers.
    private static func loadParticipantSocialPreferences(
        from userDefaults: UserDefaults,
        key: String
    ) -> [String: [String: ParticipantSocialPreference]] {
        guard let data = userDefaults.data(forKey: key),
              let rawRoot = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return [:]
        }

        var sanitized: [String: [String: ParticipantSocialPreference]] = [:]
        for (rawServerKey, rawServerValue) in rawRoot {
            guard let serverKey = normalizedComponent(rawServerKey),
                  let rawUsers = rawServerValue as? [String: Any] else {
                continue
            }

            var validUsers: [String: ParticipantSocialPreference] = [:]
            for (rawIdentity, rawPrefValue) in rawUsers {
                guard let identity = normalizedComponent(rawIdentity),
                      let pref = decodeTolerantSocialPreference(rawPrefValue),
                      !pref.isDefault else {
                    continue
                }
                validUsers[identity] = pref
            }

            if !validUsers.isEmpty {
                sanitized[serverKey] = validUsers
            }
        }
        return sanitized
    }

    private static func decodeTolerantSocialPreference(_ rawValue: Any) -> ParticipantSocialPreference? {
        guard let dict = rawValue as? [String: Any] else {
            return nil
        }
        let isFriend = (dict["is_friend"] as? Bool) ?? (dict["isFriend"] as? Bool) ?? false
        let isIgnored = (dict["is_ignored"] as? Bool) ?? (dict["isIgnored"] as? Bool) ?? false
        let unmuteOverride = (dict["ignore_voice_unmute_override"] as? Bool)
            ?? (dict["ignoreVoiceUnmuteOverride"] as? Bool)
            ?? false
        let note = dict["note"] as? String
        return ParticipantSocialPreference(
            isFriend: isFriend,
            isIgnored: isIgnored,
            ignoreVoiceUnmuteOverride: unmuteOverride,
            note: note
        )
    }
}
