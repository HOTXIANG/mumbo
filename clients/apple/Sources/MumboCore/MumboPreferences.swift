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

@MainActor
public final class MumboPreferencesStore: ObservableObject {
    nonisolated public static let defaultParticipantAudioStorageKey = "mumbo.prefs.participantAudio.v1"
    /// Locked audio pipeline sample rate (`#28-D2=A`).
    nonisolated public static let lockedSampleRateHz: Int = 48_000
    /// Unified 48 kHz buffer size tiers (`#28-D2=A`).
    nonisolated public static let supportedBufferFrameTiers: [Int] = [64, 128, 256, 480, 512, 1024, 2048]
    nonisolated public static let globalOutputVolumeRange: ClosedRange<Double> = 0.0...2.0
    nonisolated public static let globalOutputVolumeDefault: Double = 1.0
    nonisolated public static let globalOutputVolumeDetentTolerance: Double = ParticipantAudioPreference.unitySnapTolerance
    nonisolated public static let defaultChannelDisplayStorageKey = "mumbo.prefs.channelDisplay.v1"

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
        static let ttsEnabled = "mumbo.prefs.ttsEnabled"
        static let ttsEnabledEvents = "mumbo.prefs.ttsEnabledEvents.v1"
        static let ttsAutoDetectLanguage = "mumbo.prefs.ttsAutoDetectLanguage"
        static let globalOutputVolume = "mumbo.prefs.globalOutputVolume"
        static let speakerOutputPreferred = "mumbo.prefs.speakerOutputPreferred"
        static let showHiddenChannels = "mumbo.prefs.showHiddenChannels"
    }

    private let userDefaults: UserDefaults
    private let participantAudioStorageKey: String
    private let channelDisplayStorageKey: String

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

    /// Persisted per-user audio overrides grouped by canonical `serverKey` -> `identity`.
    /// Default entries (`volume == 1.0 && !isLocallyMuted`) and empty server maps are pruned automatically.
    @Published public private(set) var participantAudioPreferencesByServer: [String: [String: ParticipantAudioPreference]]

    /// Whether locally hidden channels are shown in the channel tree.
    @Published public var showHiddenChannels: Bool {
        didSet { userDefaults.set(showHiddenChannels, forKey: Keys.showHiddenChannels) }
    }

    /// Persisted per-server channel pin & hide sets keyed by canonical server URL (`scheme://host[:port][/path]`).
    @Published public private(set) var channelDisplayPreferencesByServer: [String: ChannelDisplayPreferences]

    public init(
        userDefaults: UserDefaults = .standard,
        participantAudioStorageKey: String = MumboPreferencesStore.defaultParticipantAudioStorageKey,
        channelDisplayStorageKey: String = MumboPreferencesStore.defaultChannelDisplayStorageKey
    ) {
        self.userDefaults = userDefaults
        self.participantAudioStorageKey = participantAudioStorageKey
        self.channelDisplayStorageKey = channelDisplayStorageKey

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

        self.participantAudioPreferencesByServer = Self.loadParticipantAudioPreferences(
            from: userDefaults,
            key: participantAudioStorageKey
        )
        self.showHiddenChannels = userDefaults.object(forKey: Keys.showHiddenChannels) as? Bool ?? false
        self.channelDisplayPreferencesByServer = Self.loadChannelDisplayPreferences(
            from: userDefaults,
            key: channelDisplayStorageKey
        )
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
}
