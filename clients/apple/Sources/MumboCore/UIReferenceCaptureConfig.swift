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

// MARK: - Quick Look Capture Content-Readiness Gate (Pure Foundation)

/// Failure reason reported when a captured `QLPreviewPanel` frame is not yet ready.
public enum MumboQuickLookReadinessReason: String, Equatable, Sendable {
    case invalidImageBuffer = "invalid_image_buffer"
    case flatOrSpinnerPanel = "flat_or_spinner_panel"
    case partialOrMarginPanel = "partial_or_margin_panel"
}

/// Diagnostic pixel statistics emitted by `MumboQuickLookCaptureReadiness`.
public struct MumboQuickLookReadinessMetrics: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let sampleCount: Int
    public let nonCenterSampleCount: Int
    public let uniqueQuantizedColors: Int
    public let modeFraction: Double
    public let maxChannelSpread: Int
    public let flatAchromaticCornerCount: Int
    public let maxCornerChannelDiff: Int
    public let flatAchromaticEdgeStripCount: Int

    public init(
        width: Int,
        height: Int,
        sampleCount: Int,
        nonCenterSampleCount: Int,
        uniqueQuantizedColors: Int,
        modeFraction: Double,
        maxChannelSpread: Int,
        flatAchromaticCornerCount: Int,
        maxCornerChannelDiff: Int,
        flatAchromaticEdgeStripCount: Int
    ) {
        self.width = width
        self.height = height
        self.sampleCount = sampleCount
        self.nonCenterSampleCount = nonCenterSampleCount
        self.uniqueQuantizedColors = uniqueQuantizedColors
        self.modeFraction = modeFraction
        self.maxChannelSpread = maxChannelSpread
        self.flatAchromaticCornerCount = flatAchromaticCornerCount
        self.maxCornerChannelDiff = maxCornerChannelDiff
        self.flatAchromaticEdgeStripCount = flatAchromaticEdgeStripCount
    }

    public func toDictionary() -> [String: Any] {
        [
            "width": width,
            "height": height,
            "sampleCount": sampleCount,
            "nonCenterSampleCount": nonCenterSampleCount,
            "uniqueQuantizedColors": uniqueQuantizedColors,
            "modeFraction": (modeFraction * 1000).rounded() / 1000,
            "maxChannelSpread": maxChannelSpread,
            "flatAchromaticCornerCount": flatAchromaticCornerCount,
            "maxCornerChannelDiff": maxCornerChannelDiff,
            "flatAchromaticEdgeStripCount": flatAchromaticEdgeStripCount
        ]
    }
}

/// Result of evaluating whether a captured `QLPreviewPanel` frame finished rendering.
public enum MumboQuickLookReadinessResult: Equatable, Sendable {
    case ready(metrics: MumboQuickLookReadinessMetrics)
    case notReady(reason: MumboQuickLookReadinessReason, metrics: MumboQuickLookReadinessMetrics)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var reason: MumboQuickLookReadinessReason? {
        if case let .notReady(reason, _) = self { return reason }
        return nil
    }

    public var metrics: MumboQuickLookReadinessMetrics {
        switch self {
        case let .ready(metrics), let .notReady(_, metrics):
            return metrics
        }
    }
}

/// Thresholds and timeout parameters for `QLPreviewPanel` content-readiness gating.
public struct MumboQuickLookReadinessConfig: Equatable, Sendable {
    public static let defaultMaxWaitSeconds: TimeInterval = 15.0
    public static let defaultPollIntervalSeconds: TimeInterval = 0.25

    public let minimumWidth: Int
    public let minimumHeight: Int
    public let maxNonCenterModeFraction: Double
    public let minNonCenterUniqueQuantizedColors: Int
    public let minNonCenterMaxChannelSpread: Int
    public let flatPatchMaxSpread: Int
    public let achromaticMaxChroma: Int
    public let marginCornerDiffThreshold: Int

    public init(
        minimumWidth: Int = 64,
        minimumHeight: Int = 64,
        maxNonCenterModeFraction: Double = 0.75,
        minNonCenterUniqueQuantizedColors: Int = 5,
        minNonCenterMaxChannelSpread: Int = 16,
        flatPatchMaxSpread: Int = 6,
        achromaticMaxChroma: Int = 8,
        marginCornerDiffThreshold: Int = 24
    ) {
        self.minimumWidth = minimumWidth
        self.minimumHeight = minimumHeight
        self.maxNonCenterModeFraction = maxNonCenterModeFraction
        self.minNonCenterUniqueQuantizedColors = minNonCenterUniqueQuantizedColors
        self.minNonCenterMaxChannelSpread = minNonCenterMaxChannelSpread
        self.flatPatchMaxSpread = flatPatchMaxSpread
        self.achromaticMaxChroma = achromaticMaxChroma
        self.marginCornerDiffThreshold = marginCornerDiffThreshold
    }
}

/// Evaluates an 8-bit RGBA (`R,G,B,A`) `QLPreviewPanel` screenshot to fail closed on blank
/// placeholder panels, central loading spinners, and mid-resize partial frames with flat margins.
public enum MumboQuickLookCaptureReadiness {
    public static func evaluate(
        rgbaBytes: [UInt8],
        width: Int,
        height: Int,
        bytesPerRow: Int,
        config: MumboQuickLookReadinessConfig = .init()
    ) -> MumboQuickLookReadinessResult {
        let emptyMetrics = MumboQuickLookReadinessMetrics(
            width: width,
            height: height,
            sampleCount: 0,
            nonCenterSampleCount: 0,
            uniqueQuantizedColors: 0,
            modeFraction: 1.0,
            maxChannelSpread: 0,
            flatAchromaticCornerCount: 0,
            maxCornerChannelDiff: 0,
            flatAchromaticEdgeStripCount: 0
        )
        guard width >= config.minimumWidth,
              height >= config.minimumHeight,
              bytesPerRow >= width * 4,
              rgbaBytes.count >= (height - 1) * bytesPerRow + width * 4 else {
            return .notReady(reason: .invalidImageBuffer, metrics: emptyMetrics)
        }

        func rgb(x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
            let clampedX = max(0, min(width - 1, x))
            let clampedY = max(0, min(height - 1, y))
            let offset = clampedY * bytesPerRow + clampedX * 4
            return (Int(rgbaBytes[offset]), Int(rgbaBytes[offset + 1]), Int(rgbaBytes[offset + 2]))
        }

        func rgbNormalized(_ fx: Double, _ fy: Double) -> (r: Int, g: Int, b: Int) {
            rgb(
                x: Int((fx * Double(width - 1)).rounded()),
                y: Int((fy * Double(height - 1)).rounded())
            )
        }

        // Sample an interior grid avoiding the titlebar (~top 10%) and rounded window border (~5%).
        let cols = 24
        let rows = 16
        let minX = 0.06
        let maxX = 0.94
        let minY = 0.14
        let maxY = 0.94

        var sampleCount = 0
        var nonCenterSampleCount = 0
        var quantized5Bit = Set<Int>()
        var bin6BitCounts: [Int: Int] = [:]
        var minR = 255, maxR = 0
        var minG = 255, maxG = 0
        var minB = 255, maxB = 0

        for row in 0..<rows {
            let fy = minY + (maxY - minY) * (Double(row) / Double(rows - 1))
            for col in 0..<cols {
                let fx = minX + (maxX - minX) * (Double(col) / Double(cols - 1))
                sampleCount += 1

                // Exclude the central activity-indicator box so a spinning wheel never fools readiness.
                let inCenterSpinnerBox = (fx >= 0.38 && fx <= 0.62 && fy >= 0.38 && fy <= 0.62)
                if inCenterSpinnerBox {
                    continue
                }

                let pixel = rgbNormalized(fx, fy)
                nonCenterSampleCount += 1

                let q5 = ((pixel.r >> 3) << 10) | ((pixel.g >> 3) << 5) | (pixel.b >> 3)
                quantized5Bit.insert(q5)

                let q6 = ((pixel.r >> 2) << 12) | ((pixel.g >> 2) << 6) | (pixel.b >> 2)
                bin6BitCounts[q6, default: 0] += 1

                if pixel.r < minR { minR = pixel.r }
                if pixel.r > maxR { maxR = pixel.r }
                if pixel.g < minG { minG = pixel.g }
                if pixel.g > maxG { maxG = pixel.g }
                if pixel.b < minB { minB = pixel.b }
                if pixel.b > maxB { maxB = pixel.b }
            }
        }

        let modeCount = bin6BitCounts.values.max() ?? 0
        let modeFraction = nonCenterSampleCount > 0
            ? Double(modeCount) / Double(nonCenterSampleCount)
            : 1.0
        let maxChannelSpread = nonCenterSampleCount > 0
            ? max(maxR - minR, max(maxG - minG, maxB - minB))
            : 0

        // Probe four interior 3x3 corner patches to detect unrendered L-shaped resize margins.
        let cornerCenters: [(Double, Double)] = [
            (0.08, 0.16),
            (0.92, 0.16),
            (0.08, 0.90),
            (0.92, 0.90)
        ]
        let patchOffset = max(1, min(width, height) / 200)
        var cornerMeans: [(r: Int, g: Int, b: Int)] = []
        var flatAchromaticCornerCount = 0

        for (fx, fy) in cornerCenters {
            let cx = Int((fx * Double(width - 1)).rounded())
            let cy = Int((fy * Double(height - 1)).rounded())
            var sumR = 0, sumG = 0, sumB = 0
            var cMinR = 255, cMaxR = 0
            var cMinG = 255, cMaxG = 0
            var cMinB = 255, cMaxB = 0
            var count = 0
            for dy in [-patchOffset, 0, patchOffset] {
                for dx in [-patchOffset, 0, patchOffset] {
                    let p = rgb(x: cx + dx, y: cy + dy)
                    sumR += p.r; sumG += p.g; sumB += p.b
                    if p.r < cMinR { cMinR = p.r }
                    if p.r > cMaxR { cMaxR = p.r }
                    if p.g < cMinG { cMinG = p.g }
                    if p.g > cMaxG { cMaxG = p.g }
                    if p.b < cMinB { cMinB = p.b }
                    if p.b > cMaxB { cMaxB = p.b }
                    count += 1
                }
            }
            let mean = (r: sumR / count, g: sumG / count, b: sumB / count)
            cornerMeans.append(mean)
            let patchSpread = max(cMaxR - cMinR, max(cMaxG - cMinG, cMaxB - cMinB))
            let chroma = max(mean.r, max(mean.g, mean.b)) - min(mean.r, min(mean.g, mean.b))
            if patchSpread <= config.flatPatchMaxSpread && chroma <= config.achromaticMaxChroma {
                flatAchromaticCornerCount += 1
            }
        }

        var maxCornerChannelDiff = 0
        for i in 0..<cornerMeans.count {
            for j in (i + 1)..<cornerMeans.count {
                let diff = max(
                    abs(cornerMeans[i].r - cornerMeans[j].r),
                    max(
                        abs(cornerMeans[i].g - cornerMeans[j].g),
                        abs(cornerMeans[i].b - cornerMeans[j].b)
                    )
                )
                if diff > maxCornerChannelDiff {
                    maxCornerChannelDiff = diff
                }
            }
        }

        // Probe all four interior edge strips against their opposite edge strips to reject single-side margins.
        let stripFractions: [Double] = [0.10, 0.22, 0.34, 0.50, 0.66, 0.78, 0.90]
        let vStripFractions: [Double] = [0.18, 0.30, 0.42, 0.54, 0.66, 0.78, 0.88]
        let topStrip = stripFractions.map { rgbNormalized($0, 0.16) }
        let bottomStrip = stripFractions.map { rgbNormalized($0, 0.90) }
        let leftStrip = vStripFractions.map { rgbNormalized(0.08, $0) }
        let rightStrip = vStripFractions.map { rgbNormalized(0.92, $0) }

        func isFlatAchromaticMarginStrip(
            _ strip: [(r: Int, g: Int, b: Int)],
            opposite: [(r: Int, g: Int, b: Int)]
        ) -> Bool {
            var sMinR = 255, sMaxR = 0
            var sMinG = 255, sMaxG = 0
            var sMinB = 255, sMaxB = 0
            var sumR = 0, sumG = 0, sumB = 0
            for p in strip {
                if p.r < sMinR { sMinR = p.r }
                if p.r > sMaxR { sMaxR = p.r }
                if p.g < sMinG { sMinG = p.g }
                if p.g > sMaxG { sMaxG = p.g }
                if p.b < sMinB { sMinB = p.b }
                if p.b > sMaxB { sMaxB = p.b }
                let chroma = max(p.r, max(p.g, p.b)) - min(p.r, min(p.g, p.b))
                if chroma > config.achromaticMaxChroma {
                    return false
                }
                sumR += p.r; sumG += p.g; sumB += p.b
            }
            let spread = max(sMaxR - sMinR, max(sMaxG - sMinG, sMaxB - sMinB))
            guard spread <= config.flatPatchMaxSpread else { return false }

            let mR = sumR / strip.count
            let mG = sumG / strip.count
            let mB = sumB / strip.count
            let oR = opposite.reduce(0) { $0 + $1.r } / opposite.count
            let oG = opposite.reduce(0) { $0 + $1.g } / opposite.count
            let oB = opposite.reduce(0) { $0 + $1.b } / opposite.count
            let oppositeDiff = max(abs(mR - oR), max(abs(mG - oG), abs(mB - oB)))
            return oppositeDiff >= config.marginCornerDiffThreshold
        }

        var flatAchromaticEdgeStripCount = 0
        if isFlatAchromaticMarginStrip(topStrip, opposite: bottomStrip) { flatAchromaticEdgeStripCount += 1 }
        if isFlatAchromaticMarginStrip(bottomStrip, opposite: topStrip) { flatAchromaticEdgeStripCount += 1 }
        if isFlatAchromaticMarginStrip(leftStrip, opposite: rightStrip) { flatAchromaticEdgeStripCount += 1 }
        if isFlatAchromaticMarginStrip(rightStrip, opposite: leftStrip) { flatAchromaticEdgeStripCount += 1 }

        let metrics = MumboQuickLookReadinessMetrics(
            width: width,
            height: height,
            sampleCount: sampleCount,
            nonCenterSampleCount: nonCenterSampleCount,
            uniqueQuantizedColors: quantized5Bit.count,
            modeFraction: modeFraction,
            maxChannelSpread: maxChannelSpread,
            flatAchromaticCornerCount: flatAchromaticCornerCount,
            maxCornerChannelDiff: maxCornerChannelDiff,
            flatAchromaticEdgeStripCount: flatAchromaticEdgeStripCount
        )

        if nonCenterSampleCount == 0
            || modeFraction > config.maxNonCenterModeFraction
            || quantized5Bit.count < config.minNonCenterUniqueQuantizedColors
            || maxChannelSpread < config.minNonCenterMaxChannelSpread {
            return .notReady(reason: .flatOrSpinnerPanel, metrics: metrics)
        }

        if (flatAchromaticCornerCount >= 2 && maxCornerChannelDiff >= config.marginCornerDiffThreshold)
            || flatAchromaticEdgeStripCount >= 1 {
            return .notReady(reason: .partialOrMarginPanel, metrics: metrics)
        }

        return .ready(metrics: metrics)
    }
}

/// Snapshot produced by a single `QLPreviewPanel` capture attempt during readiness polling.
public struct MumboQuickLookPollAttempt: Equatable, Sendable {
    public let evaluation: MumboQuickLookReadinessResult
    public let frameWidth: Int
    public let frameHeight: Int
    public let bytes: Int

    public init(
        evaluation: MumboQuickLookReadinessResult,
        frameWidth: Int,
        frameHeight: Int,
        bytes: Int
    ) {
        self.evaluation = evaluation
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.bytes = bytes
    }
}

/// Terminal outcome of bounded `QLPreviewPanel` readiness polling.
public enum MumboQuickLookPollOutcome: Equatable, Sendable {
    case ready(
        attempts: Int,
        elapsedSeconds: TimeInterval,
        evaluation: MumboQuickLookReadinessResult,
        frameWidth: Int,
        frameHeight: Int,
        bytes: Int
    )
    case timedOut(
        attempts: Int,
        elapsedSeconds: TimeInterval,
        lastEvaluation: MumboQuickLookReadinessResult,
        frameWidth: Int,
        frameHeight: Int,
        bytes: Int
    )
}

/// Pure bounded polling coordinator that waits for two consecutive ready captures at a stable
/// window size (when `requireConfirmation` is `true`) and fails closed on timeout.
public enum MumboQuickLookReadinessPoller {
    public static func waitUntilReady(
        maxWaitSeconds: TimeInterval = MumboQuickLookReadinessConfig.defaultMaxWaitSeconds,
        pollIntervalSeconds: TimeInterval = MumboQuickLookReadinessConfig.defaultPollIntervalSeconds,
        requireConfirmation: Bool = true,
        now: () -> Date = Date.init,
        sleep: (TimeInterval) async -> Void,
        attempt: () async throws -> MumboQuickLookPollAttempt
    ) async rethrows -> MumboQuickLookPollOutcome {
        let start = now()
        let deadline = start.addingTimeInterval(max(0, maxWaitSeconds))
        var attempts = 0
        var confirmedFrameSize: (Int, Int)?

        while true {
            attempts += 1
            let sample = try await attempt()
            let elapsed = max(0, now().timeIntervalSince(start))

            if case .ready = sample.evaluation {
                let currentSize = (sample.frameWidth, sample.frameHeight)
                if !requireConfirmation || (confirmedFrameSize.map { $0 == currentSize } ?? false) {
                    return .ready(
                        attempts: attempts,
                        elapsedSeconds: elapsed,
                        evaluation: sample.evaluation,
                        frameWidth: sample.frameWidth,
                        frameHeight: sample.frameHeight,
                        bytes: sample.bytes
                    )
                }
                confirmedFrameSize = currentSize
            } else {
                confirmedFrameSize = nil
            }

            if now() >= deadline {
                return .timedOut(
                    attempts: attempts,
                    elapsedSeconds: elapsed,
                    lastEvaluation: sample.evaluation,
                    frameWidth: sample.frameWidth,
                    frameHeight: sample.frameHeight,
                    bytes: sample.bytes
                )
            }

            await sleep(max(0.01, pollIntervalSeconds))
        }
    }
}
