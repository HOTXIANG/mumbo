import Foundation
#if canImport(AVFAudio)
import AVFAudio
#endif
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

// MARK: - Granular TTS Events (11 Events)

/// Fine-grained event categories for opt-in experimental TTS voice announcements.
/// Master TTS enablement defaults to `false` (`#30-D4=B`).
public enum TTSEvent: String, CaseIterable, Identifiable, Codable, Sendable {
    case serverConnected
    case serverDisconnected
    case channelJoined
    case channelLeft
    case userJoinedChannel
    case userLeftChannel
    case selfMuted
    case selfUnmuted
    case selfDeafened
    case selfUndeafened
    case chatMessageReceived

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .serverConnected: return "Server Connected"
        case .serverDisconnected: return "Server Disconnected"
        case .channelJoined: return "Channel Joined"
        case .channelLeft: return "Channel Left"
        case .userJoinedChannel: return "User Joined Channel"
        case .userLeftChannel: return "User Left Channel"
        case .selfMuted: return "Microphone Muted"
        case .selfUnmuted: return "Microphone Unmuted"
        case .selfDeafened: return "Audio Deafened"
        case .selfUndeafened: return "Audio Undeafened"
        case .chatMessageReceived: return "Chat Message Received"
        }
    }

    /// Whether this event announces even if the local user is currently deafened.
    var bypassesDeafenSuppression: Bool {
        switch self {
        case .selfDeafened, .selfUndeafened, .serverDisconnected, .channelLeft:
            return true
        case .serverConnected, .channelJoined, .userJoinedChannel, .userLeftChannel,
             .selfMuted, .selfUnmuted, .chatMessageReceived:
            return false
        }
    }
}

// MARK: - Configuration (Backward-Compatible Codable, Default OFF)

/// Configuration for experimental TTS voice announcements.
/// Always defaults to disabled (`isEnabled == false`).
public struct TTSConfiguration: Equatable, Codable, Sendable {
    public static let defaultMinIntervalSeconds: TimeInterval = 0.75
    public static let defaultPerEventCooldownSeconds: TimeInterval = 1.5
    public static let defaultMaxQueuedUtterances: Int = 4
    public static let defaultRate: Float = 0.5
    public static let defaultVolume: Float = 1.0
    public static let `default` = TTSConfiguration()

    public var isEnabled: Bool
    public var enabledEvents: Set<TTSEvent>
    public var autoDetectLanguage: Bool
    public var minIntervalSeconds: TimeInterval
    public var perEventCooldownSeconds: TimeInterval
    public var maxQueuedUtterances: Int
    public var rate: Float
    public var volume: Float

    public init(
        isEnabled: Bool = false,
        enabledEvents: Set<TTSEvent> = Set(TTSEvent.allCases),
        autoDetectLanguage: Bool = true,
        minIntervalSeconds: TimeInterval = defaultMinIntervalSeconds,
        perEventCooldownSeconds: TimeInterval = defaultPerEventCooldownSeconds,
        maxQueuedUtterances: Int = defaultMaxQueuedUtterances,
        rate: Float = defaultRate,
        volume: Float = defaultVolume
    ) {
        self.isEnabled = isEnabled
        self.enabledEvents = enabledEvents
        self.autoDetectLanguage = autoDetectLanguage
        self.minIntervalSeconds = Self.clampNonNegative(minIntervalSeconds, fallback: Self.defaultMinIntervalSeconds)
        self.perEventCooldownSeconds = Self.clampNonNegative(perEventCooldownSeconds, fallback: Self.defaultPerEventCooldownSeconds)
        self.maxQueuedUtterances = max(1, maxQueuedUtterances)
        self.rate = Self.clampUnit(rate, fallback: Self.defaultRate)
        self.volume = Self.clampUnit(volume, fallback: Self.defaultVolume)
    }

    public func isEventEnabled(_ event: TTSEvent) -> Bool {
        isEnabled && enabledEvents.contains(event)
    }

    public mutating func setEvent(_ event: TTSEvent, enabled: Bool) {
        if enabled {
            enabledEvents.insert(event)
        } else {
            enabledEvents.remove(event)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case enabledEvents
        case autoDetectLanguage
        case minIntervalSeconds
        case perEventCooldownSeconds
        case maxQueuedUtterances
        case rate
        case volume
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false

        let enabledEvents: Set<TTSEvent>
        if let rawEvents = try? container.decodeIfPresent([String].self, forKey: .enabledEvents) {
            enabledEvents = Set(rawEvents.compactMap(TTSEvent.init(rawValue:)))
        } else {
            enabledEvents = Set(TTSEvent.allCases)
        }

        let autoDetectLanguage = try container.decodeIfPresent(Bool.self, forKey: .autoDetectLanguage) ?? true
        let minIntervalSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .minIntervalSeconds)
            ?? Self.defaultMinIntervalSeconds
        let perEventCooldownSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .perEventCooldownSeconds)
            ?? Self.defaultPerEventCooldownSeconds
        let maxQueuedUtterances = try container.decodeIfPresent(Int.self, forKey: .maxQueuedUtterances)
            ?? Self.defaultMaxQueuedUtterances
        let rate = try container.decodeIfPresent(Float.self, forKey: .rate) ?? Self.defaultRate
        let volume = try container.decodeIfPresent(Float.self, forKey: .volume) ?? Self.defaultVolume

        self.init(
            isEnabled: isEnabled,
            enabledEvents: enabledEvents,
            autoDetectLanguage: autoDetectLanguage,
            minIntervalSeconds: minIntervalSeconds,
            perEventCooldownSeconds: perEventCooldownSeconds,
            maxQueuedUtterances: maxQueuedUtterances,
            rate: rate,
            volume: volume
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isEnabled, forKey: .isEnabled)
        let sortedRaw = enabledEvents.map(\.rawValue).sorted()
        try container.encode(sortedRaw, forKey: .enabledEvents)
        try container.encode(autoDetectLanguage, forKey: .autoDetectLanguage)
        try container.encode(minIntervalSeconds, forKey: .minIntervalSeconds)
        try container.encode(perEventCooldownSeconds, forKey: .perEventCooldownSeconds)
        try container.encode(maxQueuedUtterances, forKey: .maxQueuedUtterances)
        try container.encode(rate, forKey: .rate)
        try container.encode(volume, forKey: .volume)
    }

    private static func clampNonNegative(_ value: TimeInterval, fallback: TimeInterval) -> TimeInterval {
        guard value.isFinite else { return fallback }
        return max(0.0, value)
    }

    private static func clampUnit(_ value: Float, fallback: Float) -> Float {
        guard value.isFinite else { return fallback }
        return min(1.0, max(0.0, value))
    }
}

// MARK: - Utterance Model

public struct TTSUtterance: Equatable, Sendable {
    public let id: UUID
    public let event: TTSEvent
    public let text: String
    public let languageCode: String?
    public let rate: Float
    public let volume: Float
    public let createdAt: TimeInterval

    public init(
        id: UUID = UUID(),
        event: TTSEvent,
        text: String,
        languageCode: String?,
        rate: Float,
        volume: Float,
        createdAt: TimeInterval
    ) {
        self.id = id
        self.event = event
        self.text = text
        self.languageCode = languageCode
        self.rate = rate
        self.volume = volume
        self.createdAt = createdAt
    }
}

// MARK: - Auto Language Detection (Zero New Dependencies)

public enum TTSLanguageDetector {
    /// Detects a BCP-47 language tag suitable for `AVSpeechSynthesisVoice(language:)`.
    /// Uses `NaturalLanguage.NLLanguageRecognizer` when available, with script-based fallback.
    public static func detectLanguage(
        for text: String,
        fallbackLocale: Locale = .current
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTag = normalizedLocaleTag(fallbackLocale.identifier)
        guard !trimmed.isEmpty else {
            return fallbackTag
        }

        if let scriptTag = detectScriptFallback(trimmed) {
            // For non-Latin scripts, refine Chinese/Japanese distinction with NLLanguageRecognizer if available.
            #if canImport(NaturalLanguage)
            if scriptTag == "zh-Hans", let recognized = recognizeWithNL(trimmed) {
                if recognized == "ja-JP" { return recognized }
                if recognized == "zh-Hant" { return recognized }
            }
            #endif
            return scriptTag
        }

        #if canImport(NaturalLanguage)
        if trimmed.count >= 12, let recognized = recognizeWithNL(trimmed) {
            return recognized
        }
        #endif

        return fallbackTag
    }

    public static func normalizedLocaleTag(_ identifier: String) -> String {
        let normalized = identifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        return normalized.isEmpty ? "en-US" : normalized
    }

    #if canImport(NaturalLanguage)
    private static func recognizeWithNL(_ text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else {
            return nil
        }
        let confidence = recognizer.languageHypotheses(withMaximum: 1)[dominant] ?? 0
        guard confidence >= 0.6 else { return nil }
        switch dominant {
        case .simplifiedChinese: return "zh-Hans"
        case .traditionalChinese: return "zh-Hant"
        case .japanese: return "ja-JP"
        case .korean: return "ko-KR"
        case .russian: return "ru-RU"
        case .arabic: return "ar-SA"
        case .english: return "en-US"
        default: return normalizedLocaleTag(dominant.rawValue)
        }
    }
    #endif

    private static func detectScriptFallback(_ text: String) -> String? {
        var hasHan = false
        var hasKana = false
        var hasHangul = false
        var hasCyrillic = false
        var hasArabic = false

        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF:
                hasKana = true
            case 0xAC00...0xD7AF, 0x1100...0x11FF:
                hasHangul = true
            case 0x4E00...0x9FFF, 0x3400...0x4DBF:
                hasHan = true
            case 0x0400...0x04FF:
                hasCyrillic = true
            case 0x0600...0x06FF:
                hasArabic = true
            default:
                continue
            }
        }

        if hasKana { return "ja-JP" }
        if hasHangul { return "ko-KR" }
        if hasHan { return "zh-Hans" }
        if hasCyrillic { return "ru-RU" }
        if hasArabic { return "ar-SA" }
        return nil
    }
}

// MARK: - Audio-Session Safety Guard (iOS .playAndRecord Coexistence & Idle Protection)

public struct TTSAudioSessionState: Equatable, Sendable {
    public var categoryMode: MumboAudioSessionCategoryMode
    public var isPlayAndRecordActive: Bool
    public var isLocalDeafened: Bool
    public var isLocalMuted: Bool
    public var isOtherAudioPlaying: Bool

    public init(
        categoryMode: MumboAudioSessionCategoryMode = .idleAmbient,
        isPlayAndRecordActive: Bool = false,
        isLocalDeafened: Bool = false,
        isLocalMuted: Bool = false,
        isOtherAudioPlaying: Bool = false
    ) {
        self.categoryMode = categoryMode
        self.isPlayAndRecordActive = isPlayAndRecordActive
        self.isLocalDeafened = isLocalDeafened
        self.isLocalMuted = isLocalMuted
        self.isOtherAudioPlaying = isOtherAudioPlaying
    }

    public static let idle = TTSAudioSessionState()
}

public enum TTSAudioSessionSuppressionReason: String, Equatable, Sendable {
    case disabled
    case idleSessionGuard
    case playAndRecordNotActive
    case otherAudioPlaying
    case deafened
}

public enum TTSAudioSessionDecision: Equatable, Sendable {
    /// Safe to speak without activating or modifying any audio session (e.g., macOS).
    case speakWithoutSessionActivation
    /// Safe to speak by reusing the already-active `.playAndRecord` session without altering VPIO or mute state.
    case speakCoexistingWithPlayAndRecord
    /// Speech is suppressed to preserve audio-session safety, background music, or user state.
    case suppress(TTSAudioSessionSuppressionReason)

    public var allowsSpeech: Bool {
        switch self {
        case .speakWithoutSessionActivation, .speakCoexistingWithPlayAndRecord:
            return true
        case .suppress:
            return false
        }
    }

    /// Always `false`: TTS must never activate `AVAudioSession`.
    public var shouldActivateAudioSession: Bool { false }
}

public enum TTSAudioSessionSafetyGuard {
    public static var defaultIsIOSPlatform: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    /// Evaluates whether an utterance may be spoken safely without activating an idle audio session,
    /// interrupting background music, or mutating an active `.playAndRecord` / VPIO mute state.
    public static func evaluate(
        event: TTSEvent,
        configuration: TTSConfiguration,
        sessionState: TTSAudioSessionState,
        isIOSPlatform: Bool = defaultIsIOSPlatform
    ) -> TTSAudioSessionDecision {
        guard configuration.isEnabled else {
            return .suppress(.disabled)
        }

        if sessionState.isLocalDeafened && !event.bypassesDeafenSuppression {
            return .suppress(.deafened)
        }

        if isIOSPlatform {
            switch sessionState.categoryMode {
            case .idleAmbient:
                // Hard safety rule: idle mode on iOS must NEVER activate AVAudioSession
                // or interrupt background music.
                if sessionState.isOtherAudioPlaying {
                    return .suppress(.otherAudioPlaying)
                }
                return .suppress(.idleSessionGuard)

            case .localMonitor, .activeVoiceCall:
                // Only coexist when `.playAndRecord` is already active; never switch category or VPIO state.
                guard sessionState.isPlayAndRecordActive else {
                    return .suppress(.playAndRecordNotActive)
                }
                return .speakCoexistingWithPlayAndRecord
            }
        }

        // On macOS / non-iOS platforms there is no shared AVAudioSession to activate.
        return .speakWithoutSessionActivation
    }
}

// MARK: - Testable Speech Sink Protocol & Default AVSpeechSynthesizer Sink

@MainActor
public protocol TTSSpeechSink: AnyObject {
    func speak(_ utterance: TTSUtterance, sessionState: TTSAudioSessionState)
    func stopSpeaking()
}

/// Safe no-op sink used for offline tests, previews, and unsupported platforms.
@MainActor
public final class NoOpTTSSpeechSink: TTSSpeechSink {
    public init() {}
    public func speak(_ utterance: TTSUtterance, sessionState: TTSAudioSessionState) {}
    public func stopSpeaking() {}
}

/// Default Apple-native sink backed by lazily allocated `AVSpeechSynthesizer`.
/// Never calls `AVAudioSession.setActive(true)` and never mutates `.playAndRecord` or VPIO mute state.
@MainActor
public final class AVSpeechSynthesizerTTSSink: TTSSpeechSink {
    #if canImport(AVFAudio)
    private var synthesizer: AVSpeechSynthesizer?
    #endif

    /// Always `0`: this sink never activates `AVAudioSession`.
    public private(set) var audioSessionActivationCount: Int = 0
    public private(set) var lastDecision: TTSAudioSessionDecision?

    public var isSynthesizerAllocated: Bool {
        #if canImport(AVFAudio)
        return synthesizer != nil
        #else
        return false
        #endif
    }

    public init() {}

    public func speak(_ utterance: TTSUtterance, sessionState: TTSAudioSessionState) {
        let decision = TTSAudioSessionSafetyGuard.evaluate(
            event: utterance.event,
            configuration: TTSConfiguration(isEnabled: true),
            sessionState: sessionState
        )
        lastDecision = decision
        guard decision.allowsSpeech else { return }

        #if canImport(AVFAudio)
        #if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        guard sessionState.categoryMode != .idleAmbient,
              audioSession.category == .playAndRecord else {
            lastDecision = .suppress(.playAndRecordNotActive)
            return
        }
        #endif

        let synth = synthesizer ?? AVSpeechSynthesizer()
        if synthesizer == nil {
            #if os(iOS)
            // Reuse the existing active voice-call session; never create a competing session
            // or route TTS announcements into the telephony/VOIP uplink.
            synth.usesApplicationAudioSession = true
            synth.mixToTelephonyUplink = false
            #endif
            synthesizer = synth
        }

        let avUtterance = AVSpeechUtterance(string: utterance.text)
        if let languageCode = utterance.languageCode,
           let voice = AVSpeechSynthesisVoice(language: languageCode) {
            avUtterance.voice = voice
        }

        let minRate = AVSpeechUtteranceMinimumSpeechRate
        let maxRate = AVSpeechUtteranceMaximumSpeechRate
        let clampedUnitRate = min(1.0, max(0.0, utterance.rate))
        avUtterance.rate = minRate + clampedUnitRate * (maxRate - minRate)
        avUtterance.volume = min(1.0, max(0.0, utterance.volume))
        synth.speak(avUtterance)
        #endif
    }

    public func stopSpeaking() {
        #if canImport(AVFAudio)
        synthesizer?.stopSpeaking(at: .immediate)
        #endif
    }
}

// MARK: - Rate-Limited TTS Announcer

@MainActor
public final class TTSAnnouncer {
    public private(set) var configuration: TTSConfiguration
    public let sink: any TTSSpeechSink
    private let clock: () -> TimeInterval
    private let fallbackLocaleProvider: () -> Locale
    private var sessionStateProvider: () -> TTSAudioSessionState

    private var lastSpokenAt: TimeInterval?
    private var lastSpokenByEvent: [TTSEvent: TimeInterval] = [:]
    private var recentEmissionTimestamps: [TimeInterval] = []
    private let floodWindowSeconds: TimeInterval

    public init(
        configuration: TTSConfiguration = .default,
        sink: (any TTSSpeechSink)? = nil,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        fallbackLocaleProvider: @escaping () -> Locale = { .current },
        sessionStateProvider: @escaping () -> TTSAudioSessionState = { .idle },
        floodWindowSeconds: TimeInterval = 5.0
    ) {
        self.configuration = configuration
        self.sink = sink ?? AVSpeechSynthesizerTTSSink()
        self.clock = clock
        self.fallbackLocaleProvider = fallbackLocaleProvider
        self.sessionStateProvider = sessionStateProvider
        self.floodWindowSeconds = max(0.5, floodWindowSeconds)
    }

    public func setSessionStateProvider(_ provider: @escaping () -> TTSAudioSessionState) {
        self.sessionStateProvider = provider
    }

    public func updateConfiguration(_ next: TTSConfiguration) {
        let wasEnabled = configuration.isEnabled
        configuration = next
        if wasEnabled && !next.isEnabled {
            sink.stopSpeaking()
        }
    }

    public func stop() {
        sink.stopSpeaking()
    }

    /// Evaluates opt-in flags, audio-session safety, and rate limiting before forwarding to `sink`.
    /// Returns `true` if the utterance was dispatched to `sink`; `false` if suppressed or dropped.
    @discardableResult
    public func announce(
        _ event: TTSEvent,
        text: String,
        languageHint: String? = nil
    ) -> Bool {
        guard configuration.isEnabled else { return false }
        guard configuration.enabledEvents.contains(event) else { return false }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let sessionState = sessionStateProvider()
        let decision = TTSAudioSessionSafetyGuard.evaluate(
            event: event,
            configuration: configuration,
            sessionState: sessionState
        )
        guard decision.allowsSpeech else { return false }

        let now = clock()
        pruneFloodWindow(now: now)

        if let last = lastSpokenAt, (now - last) < configuration.minIntervalSeconds {
            return false
        }
        if let lastForEvent = lastSpokenByEvent[event], (now - lastForEvent) < configuration.perEventCooldownSeconds {
            return false
        }
        if recentEmissionTimestamps.count >= configuration.maxQueuedUtterances {
            return false
        }

        let resolvedLanguage: String?
        if configuration.autoDetectLanguage {
            resolvedLanguage = TTSLanguageDetector.detectLanguage(
                for: trimmed,
                fallbackLocale: fallbackLocaleProvider()
            )
        } else if let languageHint, !languageHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedLanguage = TTSLanguageDetector.normalizedLocaleTag(languageHint)
        } else {
            resolvedLanguage = TTSLanguageDetector.normalizedLocaleTag(fallbackLocaleProvider().identifier)
        }

        let utterance = TTSUtterance(
            event: event,
            text: trimmed,
            languageCode: resolvedLanguage,
            rate: configuration.rate,
            volume: configuration.volume,
            createdAt: now
        )

        lastSpokenAt = now
        lastSpokenByEvent[event] = now
        recentEmissionTimestamps.append(now)
        sink.speak(utterance, sessionState: sessionState)
        return true
    }

    public func resetRateLimits() {
        lastSpokenAt = nil
        lastSpokenByEvent.removeAll()
        recentEmissionTimestamps.removeAll()
    }

    private func pruneFloodWindow(now: TimeInterval) {
        let cutoff = now - floodWindowSeconds
        recentEmissionTimestamps.removeAll { $0 <= cutoff }
    }
}
