import Foundation

/// Sequential phases of a channel switch transition used to drive 0ms optimistic UI feedback.
public enum ChannelSwitchPhase: String, CaseIterable, Equatable, Hashable, Sendable {
    case requestingToken = "requesting_token"
    case connectingMedia = "connecting_media"
    case finalizing = "finalizing"

    /// Canonical normalized progress fraction for this phase (`0.0...1.0`).
    public var defaultProgress: Double {
        switch self {
        case .requestingToken:
            return 0.15
        case .connectingMedia:
            return 0.55
        case .finalizing:
            return 0.90
        }
    }

    /// Concise user-facing status label displayed in the switch status capsule.
    public var statusLabel: String {
        switch self {
        case .requestingToken:
            return "Preparing…"
        case .connectingMedia:
            return "Connecting…"
        case .finalizing:
            return "Finalizing…"
        }
    }

    /// Screen-reader announcement phrase for VoiceOver updates.
    public var accessibilityLabel: String {
        switch self {
        case .requestingToken:
            return "Preparing channel switch"
        case .connectingMedia:
            return "Connecting voice audio"
        case .finalizing:
            return "Finalizing channel switch"
        }
    }
}

/// High-level lifecycle state of a voice channel switch.
public enum ChannelSwitchStatus: String, Equatable, Hashable, Sendable {
    case idle
    case switching
    case failed
}

/// Pure, monotonic-generation-guarded state model describing an in-flight or failed channel switch.
///
/// Strictly redacted: `failureMessage` and accessibility strings never carry raw LiveKit JWTs,
/// refresh tokens, API secrets, or raw room slugs.
public struct ChannelSwitchTransition: Equatable, Hashable, Sendable {
    public static let maxFailureMessageLength = 240
    public static let idle = ChannelSwitchTransition()

    private static let urlQueryFragmentRegex = try? NSRegularExpression(
        pattern: #"(https?|wss?)://([^\s/?#]+)(/[^\s?#]*)?[?#][^\s\"'<>]+"#,
        options: [.caseInsensitive]
    )

    public let status: ChannelSwitchStatus
    public let generation: UInt64
    public let sourceChannelID: String?
    public let targetChannelID: String?
    public let targetChannelName: String?
    public let phase: ChannelSwitchPhase?
    public let progress: Double
    public let startedAtUptimeNs: UInt64?
    public let failureMessage: String?

    public init(
        status: ChannelSwitchStatus = .idle,
        generation: UInt64 = 0,
        sourceChannelID: String? = nil,
        targetChannelID: String? = nil,
        targetChannelName: String? = nil,
        phase: ChannelSwitchPhase? = nil,
        progress: Double = 0.0,
        startedAtUptimeNs: UInt64? = nil,
        failureMessage: String? = nil
    ) {
        self.status = status
        self.generation = generation
        self.sourceChannelID = sourceChannelID
        self.targetChannelID = targetChannelID
        self.targetChannelName = targetChannelName.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        self.phase = phase
        self.progress = Self.clampProgress(progress)
        self.startedAtUptimeNs = startedAtUptimeNs
        self.failureMessage = failureMessage.map(Self.sanitizeFailureMessage)
    }

    public var isIdle: Bool { status == .idle }
    public var isSwitching: Bool { status == .switching }
    public var isFailed: Bool { status == .failed }

    /// Trimmed user-facing target channel name, falling back to `nil` when empty.
    public var displayChannelName: String? {
        guard let name = targetChannelName, !name.isEmpty else { return nil }
        return name
    }

    /// Returns `true` when an in-flight switch is actively targeting `channelID`.
    public func isTargeting(channelID: String) -> Bool {
        status == .switching && targetChannelID == channelID
    }

    /// Concise VoiceOver announcement for the current transition state.
    public var accessibilityAnnouncement: String? {
        switch status {
        case .idle:
            return nil
        case .switching:
            let phaseText = phase?.accessibilityLabel ?? "Switching channel"
            if let displayChannelName {
                return "\(phaseText) to \(displayChannelName)"
            }
            return phaseText
        case .failed:
            let target = displayChannelName.map { " to \($0)" } ?? ""
            if let failureMessage, !failureMessage.isEmpty {
                return "Channel switch\(target) failed: \(failureMessage)"
            }
            return "Channel switch\(target) failed"
        }
    }

    // MARK: - Pure Generation-Guarded Transitions

    /// Creates a new `.switching` transition starting in `.requestingToken`.
    public static func begin(
        generation: UInt64,
        sourceChannelID: String?,
        targetChannelID: String,
        targetChannelName: String,
        nowUptimeNs: UInt64 = mumboMonotonicNowNs()
    ) -> ChannelSwitchTransition {
        ChannelSwitchTransition(
            status: .switching,
            generation: generation,
            sourceChannelID: sourceChannelID,
            targetChannelID: targetChannelID,
            targetChannelName: targetChannelName,
            phase: .requestingToken,
            progress: ChannelSwitchPhase.requestingToken.defaultProgress,
            startedAtUptimeNs: nowUptimeNs,
            failureMessage: nil
        )
    }

    /// Starts a superseding switch when `generation` is strictly newer than the current state
    /// (or both are `0` on initial `.idle`). Stale generations are ignored.
    public func begin(
        generation: UInt64,
        sourceChannelID: String?,
        targetChannelID: String,
        targetChannelName: String,
        nowUptimeNs: UInt64 = mumboMonotonicNowNs()
    ) -> ChannelSwitchTransition {
        guard generation > self.generation || (self.status == .idle && self.generation == 0 && generation == 0) else {
            return self
        }
        return Self.begin(
            generation: generation,
            sourceChannelID: sourceChannelID,
            targetChannelID: targetChannelID,
            targetChannelName: targetChannelName,
            nowUptimeNs: nowUptimeNs
        )
    }

    /// Advances the active switch to `nextPhase`. Ignored if `generation` does not match
    /// or the transition is no longer `.switching`. Progress never regresses within a generation.
    public func advance(
        to nextPhase: ChannelSwitchPhase,
        progress overrideProgress: Double? = nil,
        generation: UInt64
    ) -> ChannelSwitchTransition {
        guard status == .switching, generation == self.generation else {
            return self
        }
        let requested = Self.clampProgress(overrideProgress ?? nextPhase.defaultProgress)
        let monotonicProgress = max(self.progress, requested)
        return ChannelSwitchTransition(
            status: .switching,
            generation: self.generation,
            sourceChannelID: self.sourceChannelID,
            targetChannelID: self.targetChannelID,
            targetChannelName: self.targetChannelName,
            phase: nextPhase,
            progress: monotonicProgress,
            startedAtUptimeNs: self.startedAtUptimeNs,
            failureMessage: nil
        )
    }

    /// Marks the active switch complete and settles to `.idle` with progress `1.0`.
    /// Preserves `generation` as a high-water mark so late callbacks cannot mutate state.
    public func complete(generation: UInt64) -> ChannelSwitchTransition {
        guard generation == self.generation else {
            return self
        }
        return ChannelSwitchTransition(
            status: .idle,
            generation: self.generation,
            sourceChannelID: nil,
            targetChannelID: nil,
            targetChannelName: nil,
            phase: nil,
            progress: 1.0,
            startedAtUptimeNs: nil,
            failureMessage: nil
        )
    }

    /// Records a redacted failure message for the matching switch generation.
    public func fail(message: String, generation: UInt64) -> ChannelSwitchTransition {
        guard generation == self.generation else {
            return self
        }
        return ChannelSwitchTransition(
            status: .failed,
            generation: self.generation,
            sourceChannelID: self.sourceChannelID,
            targetChannelID: self.targetChannelID,
            targetChannelName: self.targetChannelName,
            phase: nil,
            progress: self.progress,
            startedAtUptimeNs: self.startedAtUptimeNs,
            failureMessage: Self.sanitizeFailureMessage(message)
        )
    }

    /// Resets the transition back to `.idle`. Pass `keepingGeneration: true` when cancelling
    /// inside a stateful store so stale generation callbacks remain rejected.
    public func reset(keepingGeneration: Bool = false) -> ChannelSwitchTransition {
        if keepingGeneration {
            return ChannelSwitchTransition(
                status: .idle,
                generation: self.generation,
                sourceChannelID: nil,
                targetChannelID: nil,
                targetChannelName: nil,
                phase: nil,
                progress: 0.0,
                startedAtUptimeNs: nil,
                failureMessage: nil
            )
        }
        return .idle
    }

    // MARK: - Normalization & Redaction Helpers

    public static func clampProgress(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(1.0, max(0.0, value))
    }

    public static func sanitizeFailureMessage(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Unable to switch channels." }
        var redacted = MumboClientError.redactSecrets(trimmed)
        if let regex = urlQueryFragmentRegex {
            let range = NSRange(redacted.startIndex..<redacted.endIndex, in: redacted)
            redacted = regex.stringByReplacingMatches(
                in: redacted,
                options: [],
                range: range,
                withTemplate: "$1://$2$3"
            )
        }
        let collapsed = redacted
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count <= maxFailureMessageLength {
            return collapsed
        }
        let endIdx = collapsed.index(collapsed.startIndex, offsetBy: maxFailureMessageLength - 1)
        return String(collapsed[..<endIdx]) + "…"
    }

    /// Returns a normalized `scheme://host:port` origin key for comparing LiveKit server URLs
    /// when determining whether a same-server warm channel switch is safe.
    /// Fails closed on userinfo (including empty `@`), backslashes, whitespace/control characters,
    /// non-HTTP(S)/WS(S) schemes, or invalid/zero ports.
    public static func normalizedServerOriginKey(for urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\\"),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              let schemeEnd = trimmed.range(of: "://") else {
            return nil
        }
        // Reject any '@' (including empty userinfo like wss://@host) inside the authority component.
        let afterScheme = trimmed[schemeEnd.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        guard !authority.contains("@") else {
            return nil
        }
        guard let components = URLComponents(string: trimmed),
              components.user == nil,
              components.password == nil,
              let scheme = components.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss" || scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if let explicitPort = components.port, !(1...65535).contains(explicitPort) {
            return nil
        }
        let defaultPort: Int
        switch scheme {
        case "wss", "https":
            defaultPort = 443
        default:
            defaultPort = 80
        }
        let port = components.port ?? defaultPort
        return "\(scheme)://\(host):\(port)"
    }

    /// Returns `true` when both URLs resolve to the exact same normalized `scheme://host:port` origin.
    public static func isSameServerOrigin(_ lhs: String, _ rhs: String) -> Bool {
        guard let lhsKey = normalizedServerOriginKey(for: lhs),
              let rhsKey = normalizedServerOriginKey(for: rhs) else {
            return false
        }
        return lhsKey == rhsKey
    }
}
