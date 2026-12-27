import Foundation

/// Canonical real-`MumboApp` UI-reference capture scenarios (macOS DEBUG only).
///
/// Pure `Foundation` value types so both `MumboApp` and `MumboCoreTests` can share
/// parsing and validation logic without adding AppKit/UIKit/LiveKit imports or
/// modifying `clients/apple/Package.swift`.
public enum MumboUIReferenceScenario: String, CaseIterable, Equatable, Sendable {
    case welcome = "welcome"
    case connectedChat = "connected-chat"
    case sidebarSearchRevealed = "sidebar-search-revealed"
    case quickLook = "quicklook"
    case messageActions = "message-actions"
    case messageActionsStates = "message-actions-states"
    case liveStage = "live-stage"
    case liveStageOndemand = "live-stage-ondemand"
    case liveStageActiveStats = "live-stage-active-stats"
    case goLiveDirect = "go-live-direct"
    case goLiveWhip = "go-live-whip"
    case goLiveWhipE2EE = "go-live-whip-e2ee"
    case preferencesAudio = "preferences-audio"
    case audioMixer = "audio-mixer"
    case sidebarCategories = "sidebar-categories"

    /// Human-readable description of the real `MumboApp` scene exercised by this scenario.
    public var sceneName: String {
        switch self {
        case .welcome:
            return "WindowGroup(Mumbo)/WelcomeView"
        case .connectedChat:
            return "WindowGroup(Mumbo)/ConnectedSplitView/MessagesView"
        case .sidebarSearchRevealed:
            return "WindowGroup(Mumbo)/SidebarSearchRevealed"
        case .quickLook:
            return "QLPreviewPanel(MacQuickLookPanelController)"
        case .messageActions:
            return "WindowGroup(Mumbo)/MessagesView/ComposerActionBanner"
        case .messageActionsStates:
            return "WindowGroup(Mumbo)/MessagesView/ActionStatesBanner"
        case .liveStage:
            return "WindowGroup(Mumbo)/LiveStageView"
        case .liveStageOndemand:
            return "WindowGroup(Mumbo)/LiveStageView(onDemand)"
        case .liveStageActiveStats:
            return "WindowGroup(Mumbo)/LiveStageView(activeStats)"
        case .goLiveDirect:
            return "WindowGroup(Mumbo)/Sheet(GoLiveSheetView.quickShare)"
        case .goLiveWhip:
            return "WindowGroup(Mumbo)/Sheet(GoLiveSheetView.whipStream)"
        case .goLiveWhipE2EE:
            return "WindowGroup(Mumbo)/Sheet(GoLiveSheetView.whipStream.e2ee)"
        case .preferencesAudio:
            return "Settings(PreferencesView.audio)"
        case .audioMixer:
            return "Window(audio-mixer)/AudioPluginMixerView"
        case .sidebarCategories:
            return "WindowGroup(Mumbo)/ChannelTreeView(categories)"
        }
    }
}

/// Requested Aqua / Dark Aqua color scheme for synthetic UI-reference captures.
public enum MumboUIReferenceColorScheme: String, CaseIterable, Equatable, Sendable {
    case light
    case dark
}

/// Optional deterministic non-PII backdrop placed strictly behind translucent capture windows.
public enum MumboUIReferenceBackdrop: String, CaseIterable, Equatable, Sendable {
    case none
    case gradient
    case solid
}

/// Validated runtime configuration for `MumboApp` synthetic UI-reference capture mode.
public struct MumboUIReferenceCaptureConfig: Equatable, Sendable {
    public static let defaultFocusTimeoutSeconds: TimeInterval = 4.0
    public static let defaultSettleIterations: Int = 8
    public static let defaultMinimumPNGBytes: Int = 2048

    public let scenario: MumboUIReferenceScenario
    public let scheme: MumboUIReferenceColorScheme
    public let outputURL: URL
    public let backdrop: MumboUIReferenceBackdrop
    public let focusTimeoutSeconds: TimeInterval
    public let settleIterations: Int
    public let minimumPNGBytes: Int

    public init(
        scenario: MumboUIReferenceScenario,
        scheme: MumboUIReferenceColorScheme,
        outputURL: URL,
        backdrop: MumboUIReferenceBackdrop = .none,
        focusTimeoutSeconds: TimeInterval = defaultFocusTimeoutSeconds,
        settleIterations: Int = defaultSettleIterations,
        minimumPNGBytes: Int = defaultMinimumPNGBytes
    ) {
        self.scenario = scenario
        self.scheme = scheme
        self.outputURL = outputURL
        self.backdrop = backdrop
        self.focusTimeoutSeconds = focusTimeoutSeconds
        self.settleIterations = settleIterations
        self.minimumPNGBytes = minimumPNGBytes
    }
}

/// Fail-closed validation errors produced by `MumboUIReferenceCaptureParser`.
public enum MumboUIReferenceCaptureConfigError: Error, Equatable, LocalizedError {
    case missingFlagValue(String)
    case missingScenario
    case unknownScenario(String)
    case invalidScheme(String)
    case invalidBackdrop(String)
    case missingOutputPath

    public var errorDescription: String? {
        switch self {
        case let .missingFlagValue(flag):
            return "Missing value for CLI flag \(flag)."
        case .missingScenario:
            let allowed = MumboUIReferenceScenario.allCases.map(\.rawValue).joined(separator: ", ")
            return "Missing UI-reference scenario. Pass --ui-reference-scenario <id> or set MUMBO_UI_REFERENCE_SCENARIO. Allowed: \(allowed)."
        case let .unknownScenario(value):
            let allowed = MumboUIReferenceScenario.allCases.map(\.rawValue).joined(separator: ", ")
            return "Unknown UI-reference scenario '\(value)'. Allowed: \(allowed)."
        case let .invalidScheme(value):
            return "Invalid UI-reference color scheme '\(value)'. Allowed: light, dark."
        case let .invalidBackdrop(value):
            return "Invalid UI-reference backdrop '\(value)'. Allowed: none, gradient, solid."
        case .missingOutputPath:
            return "Missing UI-reference output path. Pass --ui-reference-out <path> or set MUMBO_UI_REFERENCE_OUT."
        }
    }
}

/// Strict opt-in parser for `MumboApp` synthetic UI-reference capture mode.
///
/// Always returns `nil` unless `MUMBO_UI_REFERENCE_CAPTURE=1` is explicitly set in the environment,
/// ensuring zero impact on normal launches.
public enum MumboUIReferenceCaptureParser {
    public static let enableEnvKey = "MUMBO_UI_REFERENCE_CAPTURE"
    public static let scenarioEnvKey = "MUMBO_UI_REFERENCE_SCENARIO"
    public static let schemeEnvKey = "MUMBO_UI_REFERENCE_SCHEME"
    public static let outputEnvKey = "MUMBO_UI_REFERENCE_OUT"
    public static let backdropEnvKey = "MUMBO_UI_REFERENCE_BACKDROP"

    public static let scenarioFlag = "--ui-reference-scenario"
    public static let schemeFlag = "--ui-reference-scheme"
    public static let outputFlag = "--ui-reference-out"
    public static let backdropFlag = "--ui-reference-backdrop"

    public static func parseFromProcessInfo() throws -> MumboUIReferenceCaptureConfig? {
        try parse(
            arguments: Array(CommandLine.arguments.dropFirst()),
            environment: ProcessInfo.processInfo.environment
        )
    }

    public static func parse(
        arguments: [String],
        environment: [String: String]
    ) throws -> MumboUIReferenceCaptureConfig? {
        guard environment[enableEnvKey] == "1" else {
            return nil
        }

        var rawScenario: String?
        var rawScheme: String?
        var rawOutput: String?
        var rawBackdrop: String?

        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case scenarioFlag:
                rawScenario = try nextValue(after: arg, arguments: arguments, index: &index)
            case schemeFlag:
                rawScheme = try nextValue(after: arg, arguments: arguments, index: &index)
            case outputFlag:
                rawOutput = try nextValue(after: arg, arguments: arguments, index: &index)
            case backdropFlag:
                rawBackdrop = try nextValue(after: arg, arguments: arguments, index: &index)
            default:
                if let value = extractEqualsValue(from: arg, flag: scenarioFlag) {
                    rawScenario = value
                } else if let value = extractEqualsValue(from: arg, flag: schemeFlag) {
                    rawScheme = value
                } else if let value = extractEqualsValue(from: arg, flag: outputFlag) {
                    rawOutput = value
                } else if let value = extractEqualsValue(from: arg, flag: backdropFlag) {
                    rawBackdrop = value
                }
            }
            index += 1
        }

        let scenarioToken = trimmedNonEmpty(rawScenario) ?? trimmedNonEmpty(environment[scenarioEnvKey])
        guard let scenarioToken else {
            throw MumboUIReferenceCaptureConfigError.missingScenario
        }
        guard let scenario = MumboUIReferenceScenario(rawValue: scenarioToken) else {
            throw MumboUIReferenceCaptureConfigError.unknownScenario(scenarioToken)
        }

        let schemeToken = (trimmedNonEmpty(rawScheme) ?? trimmedNonEmpty(environment[schemeEnvKey]))?.lowercased()
        let scheme: MumboUIReferenceColorScheme
        if let schemeToken {
            guard let parsed = MumboUIReferenceColorScheme(rawValue: schemeToken) else {
                throw MumboUIReferenceCaptureConfigError.invalidScheme(schemeToken)
            }
            scheme = parsed
        } else {
            scheme = .light
        }

        let backdropToken = (trimmedNonEmpty(rawBackdrop) ?? trimmedNonEmpty(environment[backdropEnvKey]))?.lowercased()
        let backdrop: MumboUIReferenceBackdrop
        if let backdropToken {
            guard let parsed = MumboUIReferenceBackdrop(rawValue: backdropToken) else {
                throw MumboUIReferenceCaptureConfigError.invalidBackdrop(backdropToken)
            }
            backdrop = parsed
        } else {
            backdrop = .none
        }

        let outputToken = trimmedNonEmpty(rawOutput) ?? trimmedNonEmpty(environment[outputEnvKey])
        guard let outputToken else {
            throw MumboUIReferenceCaptureConfigError.missingOutputPath
        }
        let expandedPath = (outputToken as NSString).expandingTildeInPath
        let outputURL = URL(fileURLWithPath: expandedPath).standardizedFileURL

        return MumboUIReferenceCaptureConfig(
            scenario: scenario,
            scheme: scheme,
            outputURL: outputURL,
            backdrop: backdrop
        )
    }

    private static func nextValue(
        after flag: String,
        arguments: [String],
        index: inout Int
    ) throws -> String {
        let nextIndex = index + 1
        guard nextIndex < arguments.count else {
            throw MumboUIReferenceCaptureConfigError.missingFlagValue(flag)
        }
        let value = arguments[nextIndex]
        guard !value.hasPrefix("--") else {
            throw MumboUIReferenceCaptureConfigError.missingFlagValue(flag)
        }
        index = nextIndex
        return value
    }

    private static func extractEqualsValue(from argument: String, flag: String) -> String? {
        let prefix = "\(flag)="
        guard argument.hasPrefix(prefix) else { return nil }
        return String(argument.dropFirst(prefix.count))
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// RFC 2606 / `.demo.local` synthetic fixture constants for offline UI-reference captures.
/// Contains zero real hosts, credentials, tokens, private IPs, or personal data.
public enum MumboUIReferenceFixtures {
    public static let demoServerHostname = "demo.example.org"
    public static let labServerHostname = "lab.example.org"
    public static let liveKitHostname = "voice.example.test"
    public static let whipHostname = "whip.demo.local"

    public static let demoServerURLString = "http://demo.example.org:8080"
    public static let labServerURLString = "http://lab.example.org:8080"
    public static let liveKitURLString = "ws://voice.example.test:7880"
    public static let whipURLString = "https://whip.demo.local/w"

    /// Synthetic non-secret placeholders used solely by the offline stub `URLProtocol`.
    public static let syntheticTokenPlaceholder = "synthetic-demo-token-not-real"
    public static let syntheticStreamKeyPlaceholder = "demo_one_time_key_not_real"

    /// All hostnames embedded in synthetic UI-reference fixtures (for automated hygiene checks).
    public static let allReservedHostnames: [String] = [
        demoServerHostname,
        labServerHostname,
        liveKitHostname,
        whipHostname
    ]

    /// Returns `true` when `hostname` belongs strictly to RFC 2606 or `.demo.local` reserved namespaces.
    public static func isReservedSyntheticHostname(_ hostname: String) -> Bool {
        let lower = hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "example.org"
            || lower.hasSuffix(".example.org")
            || lower == "example.com"
            || lower.hasSuffix(".example.com")
            || lower == "example.net"
            || lower.hasSuffix(".example.net")
            || lower.hasSuffix(".example.test")
            || lower.hasSuffix(".test")
            || lower.hasSuffix(".demo.local")
    }
}

#if os(macOS) && DEBUG
/// Internal DEBUG-only notification names used exclusively when `MUMBO_UI_REFERENCE_CAPTURE=1`
/// to trigger real in-app sheets, Quick Look, channel selection, and composer banners.
public extension Notification.Name {
    static let mumboUIReferenceSetGoLiveTab = Notification.Name("com.mumbo.apple.uiReference.setGoLiveTab")
    static let mumboUIReferenceSelectChannel = Notification.Name("com.mumbo.apple.uiReference.selectChannel")
    static let mumboUIReferencePresentQuickLook = Notification.Name("com.mumbo.apple.uiReference.presentQuickLook")
    static let mumboUIReferenceSetMessageComposerMode = Notification.Name("com.mumbo.apple.uiReference.setMessageComposerMode")
    static let mumboUIReferenceSetLiveStageStatsHUD = Notification.Name("com.mumbo.apple.uiReference.setLiveStageStatsHUD")
    static let mumboUIReferenceScrollPreferencesVoiceProcessing = Notification.Name("com.mumbo.apple.uiReference.scrollPreferencesVoiceProcessing")
}
#endif
