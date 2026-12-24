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

@MainActor
public final class MumboPreferencesStore: ObservableObject {
    nonisolated public static let defaultParticipantAudioStorageKey = "mumbo.prefs.participantAudio.v1"
    nonisolated public static let defaultParticipantSocialStorageKey = "mumbo.prefs.participantSocial.v1"

    private enum Keys {
        static let colorSchemeOption = "mumbo.prefs.colorSchemeOption"
        static let pttHotkeyCode = "mumbo.prefs.pttHotkeyCode"
        static let vadLowerThreshold = "mumbo.prefs.vadLowerThreshold"
        static let vadUpperThreshold = "mumbo.prefs.vadUpperThreshold"
        static let vadSilenceHoldMs = "mumbo.prefs.vadSilenceHoldMs"
        static let inputMicGainPercent = "mumbo.prefs.inputMicGainPercent"
        static let sidetoneEnabled = "mumbo.prefs.sidetoneEnabled"
        static let sidetoneVolumePercent = "mumbo.prefs.sidetoneVolumePercent"
        static let hasCompletedVADOnboarding = "mumbo.prefs.hasCompletedVADOnboarding"
        static let voiceProcessingEnabled = "mumbo.prefs.voiceProcessingEnabled"
        static let pluginHostBufferFrames = "mumbo.prefs.pluginHostBufferFrames"
        static let showPTTButton = "mumbo.prefs.showPTTButton"
        static let transmitMode = "mumbo.prefs.transmitMode"
        static let prioritySpeakerDuckingEnabled = "mumbo.prefs.prioritySpeakerDuckingEnabled"
        static let prioritySpeakerDuckFactor = "mumbo.prefs.prioritySpeakerDuckFactor"
    }

    private let userDefaults: UserDefaults
    private let participantAudioStorageKey: String
    private let participantSocialStorageKey: String

    @Published public var colorSchemeOption: MumboColorSchemeOption {
        didSet { userDefaults.set(colorSchemeOption.rawValue, forKey: Keys.colorSchemeOption) }
    }

    @Published public var pttHotkeyCode: Int {
        didSet { userDefaults.set(pttHotkeyCode, forKey: Keys.pttHotkeyCode) }
    }

    @Published public var vadLowerThreshold: Float {
        didSet {
            let clamped = min(max(0.0, vadLowerThreshold), 0.95)
            if clamped != vadLowerThreshold { vadLowerThreshold = clamped; return }
            if vadUpperThreshold < clamped { vadUpperThreshold = clamped }
            userDefaults.set(clamped, forKey: Keys.vadLowerThreshold)
        }
    }

    @Published public var vadUpperThreshold: Float {
        didSet {
            let clamped = min(max(vadLowerThreshold, vadUpperThreshold), 1.0)
            if clamped != vadUpperThreshold { vadUpperThreshold = clamped; return }
            userDefaults.set(clamped, forKey: Keys.vadUpperThreshold)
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

    @Published public var pluginHostBufferFrames: Int {
        didSet {
            let clamped = min(max(128, pluginHostBufferFrames), 2048)
            if clamped != pluginHostBufferFrames { pluginHostBufferFrames = clamped; return }
            userDefaults.set(clamped, forKey: Keys.pluginHostBufferFrames)
        }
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

    /// Persisted per-user audio overrides grouped by canonical `serverKey` -> `identity`.
    /// Default entries (`volume == 1.0 && !isLocallyMuted`) and empty server maps are pruned automatically.
    @Published public private(set) var participantAudioPreferencesByServer: [String: [String: ParticipantAudioPreference]]

    /// Persisted per-user local friends, ignore entries (with optional voice-unmute override),
    /// and custom user notes grouped strictly by canonical `serverKey` -> `userIdentity`.
    /// Default entries and empty server maps are pruned automatically.
    @Published public private(set) var participantSocialPreferencesByServer: [String: [String: ParticipantSocialPreference]]

    public init(
        userDefaults: UserDefaults = .standard,
        participantAudioStorageKey: String = MumboPreferencesStore.defaultParticipantAudioStorageKey,
        participantSocialStorageKey: String = MumboPreferencesStore.defaultParticipantSocialStorageKey
    ) {
        self.userDefaults = userDefaults
        self.participantAudioStorageKey = participantAudioStorageKey
        self.participantSocialStorageKey = participantSocialStorageKey

        self.colorSchemeOption = userDefaults.string(forKey: Keys.colorSchemeOption)
            .flatMap(MumboColorSchemeOption.init(rawValue:)) ?? .system

        let savedHotkey = userDefaults.object(forKey: Keys.pttHotkeyCode) as? Int
        self.pttHotkeyCode = savedHotkey ?? MumboPTTHotkeyOption.space.rawValue

        let savedLower = userDefaults.object(forKey: Keys.vadLowerThreshold) as? Float ?? 0.08
        let savedUpper = userDefaults.object(forKey: Keys.vadUpperThreshold) as? Float ?? 0.25
        let clampedLower = min(max(0.0, savedLower), 0.95)
        self.vadLowerThreshold = clampedLower
        self.vadUpperThreshold = min(max(clampedLower, savedUpper), 1.0)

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

        let savedFrames = userDefaults.object(forKey: Keys.pluginHostBufferFrames) as? Int ?? 480
        self.pluginHostBufferFrames = min(max(128, savedFrames), 2048)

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

        self.participantAudioPreferencesByServer = Self.loadParticipantAudioPreferences(
            from: userDefaults,
            key: participantAudioStorageKey
        )
        self.participantSocialPreferencesByServer = Self.loadParticipantSocialPreferences(
            from: userDefaults,
            key: participantSocialStorageKey
        )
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

    private static func normalizedComponent(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func clampDuckFactor(_ raw: Double) -> Double {
        if raw.isNaN { return 0.25 }
        return min(1.0, max(0.0, raw))
    }

    private static func clampSidetoneVolumePercent(_ raw: Double) -> Double {
        guard raw.isFinite else {
            if raw == .infinity { return 100.0 }
            if raw == -.infinity { return 0.0 }
            return 50.0
        }
        return min(100.0, max(0.0, raw))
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

    public func isParticipantIgnored(serverKey: String, identity: String) -> Bool {
        participantSocialPreference(serverKey: serverKey, identity: identity).isIgnored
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
