import Combine
import Foundation

// MARK: - Leaf-Only Audio Telemetry Store

/// High-frequency (~30 Hz) audio level and speaking-state store.
///
/// Bound only by leaf meter and talking-indicator views so 30 Hz metering ticks
/// never trigger `MumboSessionStore.objectWillChange` or invalidate parent
/// `NavigationSplitView`, `MessagesView`, `ChannelTreeView`, or sheet containers.
@MainActor
public final class MumboAudioTelemetryStore: ObservableObject {
    @Published public private(set) var localAudioLevel: Float = 0.0
    @Published public private(set) var localInputMonitorLevel: Float = 0.0
    @Published public private(set) var loopbackAudioLevel: Float = 0.0
    @Published public private(set) var loopbackTelemetry: MumboLoopbackTelemetry?
    @Published public private(set) var participantAudioLevels: [String: Float] = [:]
    @Published public private(set) var speakingParticipantIDs: Set<String> = []

    public var localInputMonitorDBFS: Float {
        MumboAudioDSPHelpers.normalizedToDBFS(localInputMonitorLevel)
    }

    public init() {}

    public func updateLocalAudioLevel(_ level: Float) {
        if localAudioLevel != level {
            localAudioLevel = level
        }
    }

    public func updateLocalInputMonitorLevel(_ level: Float) {
        if localInputMonitorLevel != level {
            localInputMonitorLevel = level
        }
    }

    public func updateLoopbackAudioLevel(_ level: Float) {
        if loopbackAudioLevel != level {
            loopbackAudioLevel = level
        }
    }

    public func updateLoopbackTelemetry(_ telemetry: MumboLoopbackTelemetry?) {
        if loopbackTelemetry != telemetry {
            loopbackTelemetry = telemetry
        }
    }

    public func updateParticipantLevels(_ levels: [String: Float], speakingIDs: Set<String>) {
        if participantAudioLevels != levels {
            participantAudioLevels = levels
        }
        if speakingParticipantIDs != speakingIDs {
            speakingParticipantIDs = speakingIDs
        }
    }

    public func updateParticipants(_ participants: [MumboParticipant]) {
        var nextLevels: [String: Float] = [:]
        nextLevels.reserveCapacity(participants.count)
        var nextSpeaking = Set<String>()
        for participant in participants {
            if participant.audioLevel > 0.0 {
                nextLevels[participant.id] = participant.audioLevel
            }
            if participant.effectiveIsTalking {
                nextSpeaking.insert(participant.id)
            }
        }
        updateParticipantLevels(nextLevels, speakingIDs: nextSpeaking)
    }

    public func audioLevel(for participantID: String) -> Float {
        participantAudioLevels[participantID] ?? 0.0
    }

    public func isSpeaking(_ participantID: String) -> Bool {
        speakingParticipantIDs.contains(participantID)
    }

    public func resetLocalLevels() {
        updateLocalAudioLevel(0.0)
        updateLocalInputMonitorLevel(0.0)
    }

    public func resetLoopback() {
        updateLoopbackAudioLevel(0.0)
        updateLoopbackTelemetry(nil)
    }

    public func resetParticipants() {
        updateParticipantLevels([:], speakingIDs: [])
    }

    public func resetAll() {
        resetLocalLevels()
        resetLoopback()
        resetParticipants()
    }

    /// Compares two `MumboParticipant` values on structural fields only, ignoring
    /// high-frequency `audioLevel` and `talkingState` telemetry fields.
    nonisolated public static func structuralParticipantEqual(
        _ lhs: MumboParticipant,
        _ rhs: MumboParticipant
    ) -> Bool {
        lhs.id == rhs.id
            && lhs.displayName == rhs.displayName
            && lhs.channelID == rhs.channelID
            && lhs.isMuted == rhs.isMuted
            && lhs.isDeafened == rhs.isDeafened
            && lhs.isServerMuted == rhs.isServerMuted
            && lhs.isServerDeafened == rhs.isServerDeafened
            && lhs.isSelf == rhs.isSelf
            && lhs.isLocalMuted == rhs.isLocalMuted
            && lhs.localVolume == rhs.localVolume
            && lhs.attributes == rhs.attributes
            && lhs.isHidden == rhs.isHidden
            && lhs.isAgent == rhs.isAgent
            && lhs.isRecorder == rhs.isRecorder
            && lhs.isPrioritySpeaker == rhs.isPrioritySpeaker
    }

    /// Compares two participant rosters on structural fields only, ignoring
    /// high-frequency `audioLevel` and `talkingState` deltas.
    nonisolated public static func structuralParticipantsEqual(
        _ lhs: [MumboParticipant],
        _ rhs: [MumboParticipant]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices {
            if !structuralParticipantEqual(lhs[index], rhs[index]) {
                return false
            }
        }
        return true
    }

    /// Returns a copy of `participant` with volatile telemetry fields zeroed so
    /// structural storage never retains stale 30 Hz level or speaking snapshots.
    nonisolated public static func stripTelemetry(from participant: MumboParticipant) -> MumboParticipant {
        var copy = participant
        copy.talkingState = .passive
        copy.audioLevel = 0.0
        return copy
    }
}

// MARK: - Leaf-Only Latency Store

/// Isolates server ping tracking and active RTT latency updates from the monolithic
/// `MumboSessionStore` so periodic latency probes only invalidate leaf badges.
@MainActor
public final class MumboLatencyStore: ObservableObject {
    @Published public private(set) var pingTracker = MumboServerPingTracker()
    @Published public private(set) var serverLatencyMs: Int?

    public init() {}

    public func latencyMs(for bookmarkID: UUID) -> Int? {
        pingTracker.latencyMs(for: bookmarkID)
    }

    public func latencyTier(for bookmarkID: UUID) -> MumboLatencyTier {
        pingTracker.latencyTier(for: bookmarkID)
    }

    public func isFailed(for bookmarkID: UUID) -> Bool {
        pingTracker.isFailed(for: bookmarkID)
    }

    public func activeGeneration(for bookmarkID: UUID) -> UInt64? {
        pingTracker.activeGeneration(for: bookmarkID)
    }

    public func cancel(id bookmarkID: UUID) {
        var next = pingTracker
        next.cancel(id: bookmarkID)
        if next != pingTracker {
            pingTracker = next
        }
    }

    @discardableResult
    public func beginPing(for id: UUID, urlKey: String) -> UInt64 {
        var next = pingTracker
        let generation = next.beginPing(for: id, urlKey: urlKey)
        if next != pingTracker {
            pingTracker = next
        }
        return generation
    }

    @discardableResult
    public func completePing(
        id: UUID,
        generation: UInt64,
        latencyMs: Int,
        urlKey: String? = nil
    ) -> Bool {
        var next = pingTracker
        let accepted = next.completePing(
            id: id,
            generation: generation,
            latencyMs: latencyMs,
            urlKey: urlKey
        )
        if next != pingTracker {
            pingTracker = next
        }
        return accepted
    }

    @discardableResult
    public func failPing(
        id: UUID,
        generation: UInt64,
        urlKey: String? = nil
    ) -> Bool {
        var next = pingTracker
        let accepted = next.failPing(
            id: id,
            generation: generation,
            urlKey: urlKey
        )
        if next != pingTracker {
            pingTracker = next
        }
        return accepted
    }

    public func setServerLatencyMs(_ ms: Int?) {
        if serverLatencyMs != ms {
            serverLatencyMs = ms
        }
    }

    public func activeServerLatencyTier(activeBookmarkID: UUID?) -> MumboLatencyTier {
        if let activeID = activeBookmarkID,
           pingTracker.activeGeneration(for: activeID) != nil
            || pingTracker.latencyMs(for: activeID) != nil
            || pingTracker.isFailed(for: activeID) {
            return pingTracker.latencyTier(for: activeID)
        }
        return MumboLatencyTier.classify(latencyMs: serverLatencyMs)
    }

    public func reset() {
        var next = pingTracker
        next.cancelAll()
        if next != pingTracker {
            pingTracker = next
        }
        setServerLatencyMs(nil)
    }
}

// MARK: - Leaf-Only Channel Switch Transition Store

/// Isolates in-flight channel switch progress milestones and failure state from
/// `MumboSessionStore` so switch updates only invalidate leaf overlay, progress bar,
/// status capsule, and target row views.
@MainActor
public final class MumboChannelSwitchStore: ObservableObject {
    @Published public private(set) var transition: ChannelSwitchTransition = .idle

    public init() {}

    public func update(_ next: ChannelSwitchTransition) {
        if transition != next {
            transition = next
        }
    }

    public func reset(keepingGeneration: Bool = false) {
        update(transition.reset(keepingGeneration: keepingGeneration))
    }
}

// MARK: - Bounded Deterministic LRU Cache

/// Value-type bounded LRU cache with deterministic hit/miss/eviction counters.
/// Designed for `@MainActor` UI caches and offline unit verification.
public struct MumboBoundedLRUCache<Key: Hashable, Value> {
    public let capacity: Int
    private var entries: [Key: Value] = [:]
    private var order: [Key] = []
    public private(set) var hits: Int = 0
    public private(set) var misses: Int = 0
    public private(set) var evictions: Int = 0

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    public func contains(_ key: Key) -> Bool {
        entries[key] != nil
    }

    public mutating func value(for key: Key) -> Value? {
        guard let existing = entries[key] else {
            misses += 1
            return nil
        }
        hits += 1
        promoteKey(key)
        return existing
    }

    public mutating func setValue(_ value: Value, for key: Key) {
        if entries[key] != nil {
            entries[key] = value
            promoteKey(key)
            return
        }
        entries[key] = value
        order.append(key)
        evictIfNeeded()
    }

    @discardableResult
    public mutating func removeValue(for key: Key) -> Value? {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        return entries.removeValue(forKey: key)
    }

    public mutating func removeAll() {
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
    }

    public mutating func resetStatistics() {
        hits = 0
        misses = 0
        evictions = 0
    }

    private mutating func promoteKey(_ key: Key) {
        if order.last == key {
            return
        }
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }

    private mutating func evictIfNeeded() {
        while entries.count > capacity, !order.isEmpty {
            let oldest = order.removeFirst()
            if entries.removeValue(forKey: oldest) != nil {
                evictions += 1
            }
        }
    }
}

extension MumboBoundedLRUCache: Sendable where Key: Sendable, Value: Sendable {}

// MARK: - Platform Timeline Policy

/// Centralizes the platform-specific chat timeline scrolling strategy.
/// - iOS / iPadOS uses `LazyVStack` cell recycling and `.scrollDismissesKeyboard(.interactively)`.
/// - macOS strictly preserves its bounded non-lazy `VStack` fixed-length scrollbar guarantee (`#610`).
public enum MumboTimelinePolicy {
    public static func usesLazyTimeline(isIOS: Bool) -> Bool {
        isIOS
    }

    public static var currentPlatformUsesLazyTimeline: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    public static func dismissesKeyboardInteractively(isIOS: Bool) -> Bool {
        isIOS
    }

    public static var currentPlatformDismissesKeyboardInteractively: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }
}
