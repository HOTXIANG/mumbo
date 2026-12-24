import Foundation
import XCTest
#if canImport(AVFAudio)
import AVFAudio
#endif
@testable import MumboCore

@MainActor
private final class MockTTSSpeechSink: TTSSpeechSink {
    private(set) var spoken: [(utterance: TTSUtterance, state: TTSAudioSessionState)] = []
    private(set) var stopCount: Int = 0

    func speak(_ utterance: TTSUtterance, sessionState: TTSAudioSessionState) {
        spoken.append((utterance, sessionState))
    }

    func stopSpeaking() {
        stopCount += 1
    }
}

final class TTSAnnouncerTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.mumbo.tts.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        if let name = suiteName {
            defaults.removePersistentDomain(forName: name)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Default Off & Event Count

    @MainActor
    func testDefaultsToDisabledWithElevenGranularEvents() {
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(prefs.ttsEnabled)
        XCTAssertFalse(prefs.ttsConfiguration.isEnabled)
        XCTAssertEqual(TTSEvent.allCases.count, 11)
        XCTAssertEqual(prefs.ttsEnabledEvents.count, 11)
        XCTAssertTrue(prefs.ttsAutoDetectLanguage)

        let sink = MockTTSSpeechSink()
        let announcer = TTSAnnouncer(configuration: .default, sink: sink)
        for event in TTSEvent.allCases {
            XCTAssertFalse(announcer.announce(event, text: "Test \(event.rawValue)"))
        }
        XCTAssertTrue(sink.spoken.isEmpty)
    }

    // MARK: - Master Switch & Granular Event Filtering

    @MainActor
    func testDisablingMasterSwitchStopsAndSuppressesSpeech() {
        let sink = MockTTSSpeechSink()
        var now: TimeInterval = 10.0
        let announcer = TTSAnnouncer(
            configuration: TTSConfiguration(isEnabled: true, minIntervalSeconds: 0, perEventCooldownSeconds: 0, maxQueuedUtterances: 10),
            sink: sink,
            clock: { now },
            sessionStateProvider: { TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true) }
        )

        XCTAssertTrue(announcer.announce(.channelJoined, text: "Joined Lobby"))
        XCTAssertEqual(sink.spoken.count, 1)

        announcer.updateConfiguration(TTSConfiguration(isEnabled: false))
        XCTAssertEqual(sink.stopCount, 1)

        now += 10.0
        XCTAssertFalse(announcer.announce(.channelJoined, text: "Joined Lobby again"))
        XCTAssertEqual(sink.spoken.count, 1)
    }

    @MainActor
    func testIndividualEventTogglesFilterCleanlyForAllElevenEvents() {
        for disabledEvent in TTSEvent.allCases {
            var config = TTSConfiguration(
                isEnabled: true,
                enabledEvents: Set(TTSEvent.allCases),
                minIntervalSeconds: 0,
                perEventCooldownSeconds: 0,
                maxQueuedUtterances: 20
            )
            config.setEvent(disabledEvent, enabled: false)

            let sink = MockTTSSpeechSink()
            var now: TimeInterval = 0
            let announcer = TTSAnnouncer(
                configuration: config,
                sink: sink,
                clock: {
                    now += 1.0
                    return now
                },
                sessionStateProvider: { TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true) }
            )

            for event in TTSEvent.allCases {
                let spoken = announcer.announce(event, text: "Event \(event.rawValue)")
                if event == disabledEvent {
                    XCTAssertFalse(spoken, "Expected \(event.rawValue) to be suppressed")
                } else {
                    XCTAssertTrue(spoken, "Expected \(event.rawValue) to be spoken")
                }
            }

            XCTAssertEqual(sink.spoken.count, 10)
            XCTAssertFalse(sink.spoken.contains { $0.utterance.event == disabledEvent })
        }
    }

    @MainActor
    func testEmptyAndWhitespaceTextSuppressed() {
        let sink = MockTTSSpeechSink()
        let announcer = TTSAnnouncer(
            configuration: TTSConfiguration(isEnabled: true, minIntervalSeconds: 0, perEventCooldownSeconds: 0),
            sink: sink,
            sessionStateProvider: { TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true) }
        )

        XCTAssertFalse(announcer.announce(.chatMessageReceived, text: ""))
        XCTAssertFalse(announcer.announce(.chatMessageReceived, text: "   \n\t  "))
        XCTAssertTrue(sink.spoken.isEmpty)
    }

    // MARK: - Rate Limiting & Flood Protection

    @MainActor
    func testGlobalAndPerEventCooldownsAndFloodCap() {
        let sink = MockTTSSpeechSink()
        var now: TimeInterval = 100.0
        let config = TTSConfiguration(
            isEnabled: true,
            minIntervalSeconds: 1.0,
            perEventCooldownSeconds: 3.0,
            maxQueuedUtterances: 2
        )
        let announcer = TTSAnnouncer(
            configuration: config,
            sink: sink,
            clock: { now },
            sessionStateProvider: { TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true) },
            floodWindowSeconds: 5.0
        )

        // First announcement passes.
        XCTAssertTrue(announcer.announce(.userJoinedChannel, text: "Alice joined"))
        // Blocked by global minIntervalSeconds (0.5 < 1.0).
        now = 100.5
        XCTAssertFalse(announcer.announce(.chatMessageReceived, text: "Hello"))
        // Blocked by perEventCooldownSeconds (1.5 < 3.0).
        now = 101.5
        XCTAssertFalse(announcer.announce(.userJoinedChannel, text: "Bob joined"))
        // Different event after global cooldown passes (hits maxQueuedUtterances = 2).
        now = 101.5
        XCTAssertTrue(announcer.announce(.chatMessageReceived, text: "Hello"))
        // Blocked by flood window cap (2 utterances within 5s window).
        now = 104.0
        XCTAssertFalse(announcer.announce(.selfMuted, text: "Microphone muted"))
        // Window advances past first utterance at 100.0; now allowed.
        now = 105.5
        XCTAssertTrue(announcer.announce(.selfMuted, text: "Microphone muted"))
        XCTAssertEqual(sink.spoken.count, 3)
    }

    // MARK: - Backward-Compatible Codable & Preferences Persistence

    func testTTSConfigurationDecodesLegacyPartialAndUnknownEventsSafely() throws {
        // Empty JSON object defaults safely to OFF with all 11 events enabled.
        let empty = try JSONDecoder().decode(TTSConfiguration.self, from: Data("{}".utf8))
        XCTAssertFalse(empty.isEnabled)
        XCTAssertEqual(empty.enabledEvents, Set(TTSEvent.allCases))
        XCTAssertTrue(empty.autoDetectLanguage)

        // Unknown raw event names are dropped without failing decoding.
        let partialJSON = """
        {
            "isEnabled": true,
            "enabledEvents": ["serverConnected", "legacyRemovedEvent", "chatMessageReceived"]
        }
        """
        let partial = try JSONDecoder().decode(TTSConfiguration.self, from: Data(partialJSON.utf8))
        XCTAssertTrue(partial.isEnabled)
        XCTAssertEqual(partial.enabledEvents, [.serverConnected, .chatMessageReceived])

        // Round-trip preserves configuration.
        let encoded = try JSONEncoder().encode(partial)
        let roundTripped = try JSONDecoder().decode(TTSConfiguration.self, from: encoded)
        XCTAssertEqual(roundTripped, partial)
    }

    @MainActor
    func testPreferencesPersistenceAndCorruptEventDataFallback() {
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        prefs.ttsEnabled = true
        prefs.setTTSEvent(.userJoinedChannel, enabled: false)
        prefs.ttsAutoDetectLanguage = false

        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertTrue(reloaded.ttsEnabled)
        XCTAssertFalse(reloaded.isTTSEventEnabled(.userJoinedChannel))
        XCTAssertTrue(reloaded.isTTSEventEnabled(.channelJoined))
        XCTAssertFalse(reloaded.ttsAutoDetectLanguage)

        // Corrupted persisted bytes fall back cleanly to all events enabled without crashing.
        let corruptSuite = "com.mumbo.tts.corrupt.\(UUID().uuidString)"
        let corruptDefaults = UserDefaults(suiteName: corruptSuite)!
        defer { corruptDefaults.removePersistentDomain(forName: corruptSuite) }
        corruptDefaults.set(Data("{invalid-json".utf8), forKey: "mumbo.prefs.ttsEnabledEvents.v1")

        let safePrefs = MumboPreferencesStore(userDefaults: corruptDefaults)
        XCTAssertFalse(safePrefs.ttsEnabled)
        XCTAssertEqual(safePrefs.ttsEnabledEvents, Set(TTSEvent.allCases))
    }

    // MARK: - Auto Language Detection

    func testLanguageDetectionFallsBackAcrossScripts() {
        let enLocale = Locale(identifier: "en_US")
        XCTAssertEqual(TTSLanguageDetector.detectLanguage(for: "你好，欢迎加入频道", fallbackLocale: enLocale), "zh-Hans")
        XCTAssertEqual(TTSLanguageDetector.detectLanguage(for: "こんにちは、チャンネルに参加しました", fallbackLocale: enLocale), "ja-JP")
        XCTAssertEqual(TTSLanguageDetector.detectLanguage(for: "안녕하세요 채널에 참여했습니다", fallbackLocale: enLocale), "ko-KR")
        XCTAssertEqual(TTSLanguageDetector.detectLanguage(for: "Привет, добро пожаловать", fallbackLocale: enLocale), "ru-RU")
        XCTAssertEqual(TTSLanguageDetector.detectLanguage(for: "Joined", fallbackLocale: enLocale), "en-US")
    }

    // MARK: - Audio Session Safety (Idle Never Activates, iOS .playAndRecord Coexistence)

    @MainActor
    func testIdleModeNeverActivatesAudioSessionAndIOSGuardsCoexistence() {
        let enabledConfig = TTSConfiguration(isEnabled: true)

        // iOS idle mode suppresses speech and never activates AVAudioSession.
        let iosIdleDecision = TTSAudioSessionSafetyGuard.evaluate(
            event: .serverConnected,
            configuration: enabledConfig,
            sessionState: .idle,
            isIOSPlatform: true
        )
        XCTAssertFalse(iosIdleDecision.allowsSpeech)
        XCTAssertFalse(iosIdleDecision.shouldActivateAudioSession)
        XCTAssertEqual(iosIdleDecision, .suppress(.idleSessionGuard))

        // iOS idle with background music suppresses speech to protect other audio.
        let iosOtherAudioDecision = TTSAudioSessionSafetyGuard.evaluate(
            event: .chatMessageReceived,
            configuration: enabledConfig,
            sessionState: TTSAudioSessionState(categoryMode: .idleAmbient, isOtherAudioPlaying: true),
            isIOSPlatform: true
        )
        XCTAssertEqual(iosOtherAudioDecision, .suppress(.otherAudioPlaying))
        XCTAssertFalse(iosOtherAudioDecision.shouldActivateAudioSession)

        // iOS active voice call without .playAndRecord active refuses to touch session.
        let iosMissingPlayAndRecord = TTSAudioSessionSafetyGuard.evaluate(
            event: .userJoinedChannel,
            configuration: enabledConfig,
            sessionState: TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: false),
            isIOSPlatform: true
        )
        XCTAssertEqual(iosMissingPlayAndRecord, .suppress(.playAndRecordNotActive))

        // iOS active voice call WITH .playAndRecord coexists safely without activating a new session.
        let iosCoexist = TTSAudioSessionSafetyGuard.evaluate(
            event: .userJoinedChannel,
            configuration: enabledConfig,
            sessionState: TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true),
            isIOSPlatform: true
        )
        XCTAssertEqual(iosCoexist, .speakCoexistingWithPlayAndRecord)
        XCTAssertFalse(iosCoexist.shouldActivateAudioSession)

        // macOS idle speaks without touching any audio session.
        let macIdle = TTSAudioSessionSafetyGuard.evaluate(
            event: .serverConnected,
            configuration: enabledConfig,
            sessionState: .idle,
            isIOSPlatform: false
        )
        XCTAssertEqual(macIdle, .speakWithoutSessionActivation)
        XCTAssertFalse(macIdle.shouldActivateAudioSession)

        // Deafened suppresses chat announcements but still permits selfDeafened confirmation.
        let deafenedChat = TTSAudioSessionSafetyGuard.evaluate(
            event: .chatMessageReceived,
            configuration: enabledConfig,
            sessionState: TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true, isLocalDeafened: true),
            isIOSPlatform: true
        )
        XCTAssertEqual(deafenedChat, .suppress(.deafened))

        let deafenedSelf = TTSAudioSessionSafetyGuard.evaluate(
            event: .selfDeafened,
            configuration: enabledConfig,
            sessionState: TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true, isLocalDeafened: true),
            isIOSPlatform: true
        )
        XCTAssertTrue(deafenedSelf.allowsSpeech)
    }

    @MainActor
    func testAVSpeechSynthesizerSinkLazyInitAndZeroSessionActivations() {
        let sink = AVSpeechSynthesizerTTSSink()
        XCTAssertFalse(sink.isSynthesizerAllocated)
        XCTAssertEqual(sink.audioSessionActivationCount, 0)
        // Calling stopSpeaking when synthesizer was never allocated is a safe no-op.
        sink.stopSpeaking()
        XCTAssertFalse(sink.isSynthesizerAllocated)
        XCTAssertEqual(sink.audioSessionActivationCount, 0)

        #if canImport(AVFAudio)
        // Verify AVSpeechSynthesizer can be instantiated and stopped cleanly without crashing
        // and without requiring live audio hardware output.
        let synth = AVSpeechSynthesizer()
        synth.stopSpeaking(at: .immediate)
        #endif
    }

    // MARK: - MumboSessionStore Integration

    @MainActor
    func testSessionStoreDispatchesMuteDeafenAndRespectsMasterToggle() async {
        let sink = MockTTSSpeechSink()
        var now: TimeInterval = 0
        let announcer = TTSAnnouncer(
            configuration: TTSConfiguration(isEnabled: false, minIntervalSeconds: 0, perEventCooldownSeconds: 0, maxQueuedUtterances: 20),
            sink: sink,
            clock: {
                now += 1.0
                return now
            },
            sessionStateProvider: { TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true) }
        )

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            ttsAnnouncer: announcer,
            userDefaults: defaults,
            preferences: prefs
        )

        // Default OFF suppresses all events.
        await store.toggleMute()
        XCTAssertTrue(sink.spoken.isEmpty)

        // Opt-in via preferences propagates to announcer via Combine binding.
        prefs.ttsEnabled = true
        await store.toggleMute()
        XCTAssertEqual(sink.spoken.last?.utterance.event, .selfUnmuted)

        await store.toggleDeafen()
        XCTAssertEqual(sink.spoken.last?.utterance.event, .selfDeafened)

        await store.toggleDeafen()
        XCTAssertEqual(sink.spoken.last?.utterance.event, .selfUndeafened)

        await store.disconnectFromServer()
        XCTAssertEqual(sink.spoken.last?.utterance.event, .serverDisconnected)
    }

    @MainActor
    func testSessionStoreChatAnnouncementSkipsSelfAndRespectsEventFilter() async {
        let sink = MockTTSSpeechSink()
        var now: TimeInterval = 0
        let announcer = TTSAnnouncer(
            configuration: TTSConfiguration(isEnabled: true, minIntervalSeconds: 0, perEventCooldownSeconds: 0, maxQueuedUtterances: 20),
            sink: sink,
            clock: {
                now += 1.0
                return now
            },
            sessionStateProvider: { TTSAudioSessionState(categoryMode: .activeVoiceCall, isPlayAndRecordActive: true) }
        )

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        prefs.ttsEnabled = true
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            ttsAnnouncer: announcer,
            userDefaults: defaults,
            preferences: prefs
        )
        withExtendedLifetime(store) {
            // Non-local message triggers announcement.
            let remoteMsg = MumboChatMessage(
                senderID: "alice",
                senderName: "Alice",
                channelID: "root",
                body: "Hello world!"
            )
            transport.onChatMessageReceived?(remoteMsg)
            XCTAssertEqual(sink.spoken.count, 1)
            XCTAssertEqual(sink.spoken[0].utterance.event, .chatMessageReceived)
            XCTAssertEqual(sink.spoken[0].utterance.text, "Alice: Hello world!")

            // Duplicate message is deduplicated and not announced twice.
            transport.onChatMessageReceived?(remoteMsg)
            XCTAssertEqual(sink.spoken.count, 1)

            // Self/local message is skipped.
            let localMsg = MumboChatMessage(
                senderID: "local",
                senderName: "Me",
                channelID: "root",
                body: "Self echo"
            )
            transport.onChatMessageReceived?(localMsg)
            XCTAssertEqual(sink.spoken.count, 1)

            // Disabling chatMessageReceived silences future messages.
            prefs.setTTSEvent(.chatMessageReceived, enabled: false)
            let anotherMsg = MumboChatMessage(
                senderID: "bob",
                senderName: "Bob",
                channelID: "root",
                body: "Should be silenced"
            )
            transport.onChatMessageReceived?(anotherMsg)
            XCTAssertEqual(sink.spoken.count, 1)
        }
    }
}
