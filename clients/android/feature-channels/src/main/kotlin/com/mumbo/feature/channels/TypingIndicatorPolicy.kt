package com.mumbo.feature.channels

import androidx.compose.runtime.Immutable
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.TypingUpdatedPayload
import com.mumbo.core.voice.VoiceParticipant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.util.Locale

/**
 * Resolved active typing entry for channel and 1:1 DM typing indicator capsules.
 * [toString] redacts identifying fields so accidental logging never leaks DM metadata.
 */
@Immutable
data class TypingIndicatorEntry(
    val identity: String,
    val displayName: String,
    val hasAvatar: Boolean? = null,
    val avatarEtag: String? = null,
    val updatedAt: String = "",
    val expiresAtMs: Long,
) {
    val updatedAtEpochMs: Long
        get() = if (updatedAt.isNotBlank()) ReadReceiptPolicy.parseIsoTimestampMillis(updatedAt) else 0L

    override fun toString(): String = "TypingIndicatorEntry(<redacted>)"
}

/**
 * Bounded mini-avatar stack slice (`visible` capped at [TypingIndicatorPolicy.MAX_VISIBLE_AVATARS]).
 */
@Immutable
data class TypingAvatarStackSlice(
    val visible: List<TypingIndicatorEntry>,
    val overflowCount: Int,
)

/**
 * Target conversation for outbound composer typing notifications.
 */
@Immutable
data class TypingTarget(
    val isDirect: Boolean,
    val targetId: String,
) {
    override fun toString(): String =
        if (isDirect) "TypingTarget(isDirect=true, targetId=<redacted>)" else "TypingTarget(isDirect=false, targetId=$targetId)"
}

/**
 * Pure Kotlin typing-indicator TTL, privacy guard, sorting, avatar-stack slicing, and
 * localized caption formatter aligned with `typ-1` (`protocol/openapi.yaml`) and Apple `#628`.
 *
 * Strictly free of Android framework dependencies for fast offline JVM unit tests.
 */
object TypingIndicatorPolicy {
    const val DEFAULT_TTL_MS: Long = 6_000L
    const val MIN_TTL_MS: Long = 2_000L
    const val MAX_TTL_MS: Long = 10_000L
    const val HEARTBEAT_INTERVAL_MS: Long = 3_000L
    const val IDLE_TIMEOUT_MS: Long = 4_000L
    const val MAX_VISIBLE_AVATARS: Int = 3

    /**
     * Computes a clamped local expiry epoch-ms for an incoming `typing_updated` payload.
     * - If [expiresAtRaw] parses to a positive timestamp `<= nowMs`, returns `null` so already-expired
     *   payloads are dropped immediately rather than extended.
     * - Otherwise clamps remaining TTL to `[MIN_TTL_MS, MAX_TTL_MS]` (defaulting to [DEFAULT_TTL_MS]
     *   when [expiresAtRaw] is missing or unparseable).
     */
    fun clampExpiryMs(expiresAtRaw: String?, nowMs: Long): Long? {
        val trimmed = ReadReceiptPolicy.nonEmptyTrimmed(expiresAtRaw)
            ?: return nowMs + DEFAULT_TTL_MS
        val parsed = ReadReceiptPolicy.parseIsoTimestampMillis(trimmed)
        if (parsed <= 0L) {
            return nowMs + DEFAULT_TTL_MS
        }
        if (parsed <= nowMs) {
            return null
        }
        val remaining = (parsed - nowMs).coerceIn(MIN_TTL_MS, MAX_TTL_MS)
        return nowMs + remaining
    }

    /**
     * Fail-closed bidirectional DM authorization guard for `typing_updated` (`scope == "direct"`).
     * Requires non-blank `localIdentity`, `identity`, and `peer_identity`, rejects self-DMs, and
     * requires `localIdentity` to match either `identity` or `peer_identity`.
     */
    fun isAuthorizedDirectTypingEvent(
        payload: TypingUpdatedPayload,
        localIdentity: String?,
    ): Boolean {
        val self = ReadReceiptPolicy.nonEmptyTrimmed(localIdentity) ?: return false
        if (payload.scope != "direct") return false
        val sender = ReadReceiptPolicy.nonEmptyTrimmed(payload.identity) ?: return false
        val peer = ReadReceiptPolicy.nonEmptyTrimmed(payload.peerIdentity) ?: return false
        if (sender == peer) return false
        return sender == self || peer == self
    }

    /**
     * Returns the peer conversation key for an authorized direct typing payload, or `null`
     * when unauthorized (fail-closed).
     */
    fun resolveDirectPeerIdentity(
        payload: TypingUpdatedPayload,
        localIdentity: String?,
    ): String? {
        if (!isAuthorizedDirectTypingEvent(payload, localIdentity)) return null
        val self = localIdentity!!.trim()
        val sender = payload.identity.trim()
        val peer = payload.peerIdentity!!.trim()
        return if (sender == self) peer else sender
    }

    /**
     * Deterministic ordering: `updatedAt` DESC -> effective `displayName` ASC
     * (case-insensitive, then exact) -> `identity` ASC.
     */
    fun compareEntries(lhs: TypingIndicatorEntry, rhs: TypingIndicatorEntry): Int {
        val lMs = lhs.updatedAtEpochMs
        val rMs = rhs.updatedAtEpochMs
        if (lMs > 0L && rMs > 0L && lMs != rMs) {
            return rMs.compareTo(lMs)
        }
        if ((lMs > 0L) != (rMs > 0L)) {
            return if (lMs > 0L) -1 else 1
        }
        if (lhs.updatedAt != rhs.updatedAt) {
            return rhs.updatedAt.compareTo(lhs.updatedAt)
        }
        val ciOrder = lhs.displayName.lowercase(Locale.ROOT)
            .compareTo(rhs.displayName.lowercase(Locale.ROOT))
        if (ciOrder != 0) return ciOrder
        val exactOrder = lhs.displayName.compareTo(rhs.displayName)
        if (exactOrder != 0) return exactOrder
        return lhs.identity.compareTo(rhs.identity)
    }

    /** Slices [entries] to at most [maxVisible] avatars and reports the overflow count. */
    fun sliceAvatarStack(
        entries: List<TypingIndicatorEntry>,
        maxVisible: Int = MAX_VISIBLE_AVATARS,
    ): TypingAvatarStackSlice {
        val bound = maxVisible.coerceAtLeast(1)
        if (entries.size <= bound) {
            return TypingAvatarStackSlice(visible = entries, overflowCount = 0)
        }
        return TypingAvatarStackSlice(
            visible = entries.subList(0, bound),
            overflowCount = entries.size - bound,
        )
    }

    /** Returns `true` when [locale] uses Chinese (`zh`). */
    fun isChineseLocale(locale: Locale = Locale.getDefault()): Boolean =
        ReadReceiptPolicy.isChineseLocale(locale)

    /**
     * Formats the localized who-is-typing caption matching Apple `#628` (`docs/ui-reference/typing-indicator/`):
     * - ZH: `Alice 正在输入…` / `Alice、Bob 正在输入…` / `Alice、Bob 等 4 人正在输入…`
     * - EN: `Alice is typing…` / `Alice and Bob are typing…` / `Alice, Bob, and 2 more are typing…`
     */
    fun formatTypingSummary(
        names: List<String>,
        isChinese: Boolean = isChineseLocale(),
    ): String {
        val cleaned = names.mapNotNull { ReadReceiptPolicy.nonEmptyTrimmed(it) }
        return when (cleaned.size) {
            0 -> ""
            1 -> if (isChinese) {
                "${cleaned[0]} 正在输入…"
            } else {
                "${cleaned[0]} is typing…"
            }
            2 -> if (isChinese) {
                "${cleaned[0]}、${cleaned[1]} 正在输入…"
            } else {
                "${cleaned[0]} and ${cleaned[1]} are typing…"
            }
            else -> if (isChinese) {
                "${cleaned[0]}、${cleaned[1]} 等 ${cleaned.size} 人正在输入…"
            } else {
                "${cleaned[0]}, ${cleaned[1]}, and ${cleaned.size - 2} more are typing…"
            }
        }
    }

    /** Formats the localized who-is-typing caption from resolved [TypingIndicatorEntry] items. */
    fun formatTypingSummaryForEntries(
        entries: List<TypingIndicatorEntry>,
        isChinese: Boolean = isChineseLocale(),
    ): String = formatTypingSummary(
        names = entries.map { entry ->
            ReadReceiptPolicy.nonEmptyTrimmed(entry.displayName) ?: entry.identity
        },
        isChinese = isChinese,
    )
}

/**
 * Pure in-memory tracker for active channel and 1:1 DM typers with clamped TTL expiry,
 * fail-closed DM privacy isolation, ignore/self filtering, and display-name fallback resolution.
 */
class TypingIndicatorTracker(
    private val nowMs: () -> Long = { System.currentTimeMillis() },
) {
    private val channels = LinkedHashMap<String, LinkedHashMap<String, TypingIndicatorEntry>>()
    private val direct = LinkedHashMap<String, LinkedHashMap<String, TypingIndicatorEntry>>()

    /**
     * Applies an incoming `typing_updated` payload. Returns `true` if tracked state changed.
     */
    fun applyEvent(
        eventChannelId: String?,
        payload: TypingUpdatedPayload,
        selfIdentity: String?,
        ignoredIdentities: Set<String> = emptySet(),
        socialAliases: Map<String, String> = emptyMap(),
        presenceParticipants: List<PresenceParticipant> = emptyList(),
        channelParticipants: List<VoiceParticipant> = emptyList(),
        historySenderNames: Map<String, String> = emptyMap(),
    ): Boolean {
        val now = nowMs()
        val self = ReadReceiptPolicy.nonEmptyTrimmed(selfIdentity)
        val sender = ReadReceiptPolicy.nonEmptyTrimmed(payload.identity) ?: return false

        val bucketMap: LinkedHashMap<String, LinkedHashMap<String, TypingIndicatorEntry>>
        val bucketKey: String

        when (payload.scope) {
            "channel" -> {
                val chId = ReadReceiptPolicy.nonEmptyTrimmed(payload.channelId)
                    ?: ReadReceiptPolicy.nonEmptyTrimmed(eventChannelId)
                    ?: return false
                bucketMap = channels
                bucketKey = chId
            }
            "direct" -> {
                // Fail-closed bidirectional DM authorization guard.
                val peerKey = TypingIndicatorPolicy.resolveDirectPeerIdentity(payload, self)
                    ?: return false
                bucketMap = direct
                bucketKey = peerKey
            }
            else -> return false
        }

        var changed = pruneBucket(bucketMap, bucketKey, now)

        if (sender == self || sender in ignoredIdentities) {
            val removed = removeEntry(bucketMap, bucketKey, sender)
            return changed || removed
        }

        if (!payload.isTyping) {
            val removed = removeEntry(bucketMap, bucketKey, sender)
            return changed || removed
        }

        val expiresAtMs = TypingIndicatorPolicy.clampExpiryMs(payload.expiresAt, now)
        if (expiresAtMs == null) {
            // Already expired (`expires_at <= nowMs`): drop immediately rather than extending.
            val removed = removeEntry(bucketMap, bucketKey, sender)
            return changed || removed
        }

        val displayName = ReadReceiptPolicy.resolveReaderDisplayName(
            identity = sender,
            cursorDisplayName = payload.displayName,
            socialAliases = socialAliases,
            presenceParticipants = presenceParticipants,
            channelParticipants = channelParticipants,
            historySenderNames = historySenderNames,
        )
        val hasAvatar = payload.hasAvatar
        val avatarEtag = if (hasAvatar == false) {
            null
        } else {
            ReadReceiptPolicy.nonEmptyTrimmed(payload.avatarEtag)
        }
        val entry = TypingIndicatorEntry(
            identity = sender,
            displayName = displayName,
            hasAvatar = hasAvatar,
            avatarEtag = avatarEtag,
            updatedAt = ReadReceiptPolicy.nonEmptyTrimmed(payload.updatedAt).orEmpty(),
            expiresAtMs = expiresAtMs,
        )

        val bucket = bucketMap.getOrPut(bucketKey) { LinkedHashMap() }
        val previous = bucket[sender]
        bucket[sender] = entry
        if (previous != entry) {
            changed = true
        }
        return changed
    }

    /** Clears [senderIdentity]'s typing indicator in [channelId] upon receiving their message. */
    fun clearSenderOnChannelMessage(channelId: String, senderIdentity: String): Boolean {
        val chId = ReadReceiptPolicy.nonEmptyTrimmed(channelId) ?: return false
        val sender = ReadReceiptPolicy.nonEmptyTrimmed(senderIdentity) ?: return false
        return removeEntry(channels, chId, sender)
    }

    /** Clears [senderIdentity]'s typing indicator in [peerIdentity] DM thread upon receiving their message. */
    fun clearSenderOnDirectMessage(peerIdentity: String, senderIdentity: String): Boolean {
        val peer = ReadReceiptPolicy.nonEmptyTrimmed(peerIdentity) ?: return false
        val sender = ReadReceiptPolicy.nonEmptyTrimmed(senderIdentity) ?: return false
        return removeEntry(direct, peer, sender)
    }

    /** Prunes all expired entries across both channel and direct buckets. */
    fun pruneExpired(now: Long = nowMs()): Boolean {
        var changed = false
        for (key in channels.keys.toList()) {
            if (pruneBucket(channels, key, now)) changed = true
        }
        for (key in direct.keys.toList()) {
            if (pruneBucket(direct, key, now)) changed = true
        }
        return changed
    }

    /** Returns the earliest upcoming `expiresAtMs` across all tracked entries, or `null` if empty. */
    fun earliestExpiryMs(): Long? {
        var earliest: Long? = null
        for (bucket in channels.values) {
            for (entry in bucket.values) {
                if (earliest == null || entry.expiresAtMs < earliest) {
                    earliest = entry.expiresAtMs
                }
            }
        }
        for (bucket in direct.values) {
            for (entry in bucket.values) {
                if (earliest == null || entry.expiresAtMs < earliest) {
                    earliest = entry.expiresAtMs
                }
            }
        }
        return earliest
    }

    fun channelSnapshot(
        channelId: String,
        ignoredIdentities: Set<String> = emptySet(),
    ): List<TypingIndicatorEntry> {
        val now = nowMs()
        pruneBucket(channels, channelId, now)
        val bucket = channels[channelId] ?: return emptyList()
        return bucket.values
            .filter { it.expiresAtMs > now && it.identity !in ignoredIdentities }
            .sortedWith(Comparator(TypingIndicatorPolicy::compareEntries))
    }

    fun directSnapshot(
        peerIdentity: String,
        ignoredIdentities: Set<String> = emptySet(),
    ): List<TypingIndicatorEntry> {
        val now = nowMs()
        pruneBucket(direct, peerIdentity, now)
        val bucket = direct[peerIdentity] ?: return emptyList()
        return bucket.values
            .filter { it.expiresAtMs > now && it.identity !in ignoredIdentities }
            .sortedWith(Comparator(TypingIndicatorPolicy::compareEntries))
    }

    fun allChannelSnapshots(
        ignoredIdentities: Set<String> = emptySet(),
    ): Map<String, List<TypingIndicatorEntry>> {
        val now = nowMs()
        val result = LinkedHashMap<String, List<TypingIndicatorEntry>>()
        for (key in channels.keys.toList()) {
            pruneBucket(channels, key, now)
            val entries = channels[key]?.values
                ?.filter { it.expiresAtMs > now && it.identity !in ignoredIdentities }
                ?.sortedWith(Comparator(TypingIndicatorPolicy::compareEntries))
                .orEmpty()
            if (entries.isNotEmpty()) {
                result[key] = entries
            }
        }
        return result
    }

    fun allDirectSnapshots(
        ignoredIdentities: Set<String> = emptySet(),
    ): Map<String, List<TypingIndicatorEntry>> {
        val now = nowMs()
        val result = LinkedHashMap<String, List<TypingIndicatorEntry>>()
        for (key in direct.keys.toList()) {
            pruneBucket(direct, key, now)
            val entries = direct[key]?.values
                ?.filter { it.expiresAtMs > now && it.identity !in ignoredIdentities }
                ?.sortedWith(Comparator(TypingIndicatorPolicy::compareEntries))
                .orEmpty()
            if (entries.isNotEmpty()) {
                result[key] = entries
            }
        }
        return result
    }

    /** Wipes all tracked channel and DM typing state (for disconnect/server switch). */
    fun clearAll() {
        channels.clear()
        direct.clear()
    }

    private fun pruneBucket(
        map: LinkedHashMap<String, LinkedHashMap<String, TypingIndicatorEntry>>,
        key: String,
        now: Long,
    ): Boolean {
        val bucket = map[key] ?: return false
        var changed = false
        val iter = bucket.entries.iterator()
        while (iter.hasNext()) {
            if (iter.next().value.expiresAtMs <= now) {
                iter.remove()
                changed = true
            }
        }
        if (bucket.isEmpty()) {
            map.remove(key)
        }
        return changed
    }

    private fun removeEntry(
        map: LinkedHashMap<String, LinkedHashMap<String, TypingIndicatorEntry>>,
        key: String,
        identity: String,
    ): Boolean {
        val bucket = map[key] ?: return false
        val removed = bucket.remove(identity) != null
        if (bucket.isEmpty()) {
            map.remove(key)
        }
        return removed
    }
}

/**
 * Outbound composer typing lifecycle controller:
 * - Emits immediate `is_typing: true` on first non-empty edit.
 * - Refreshes via [heartbeatIntervalMs] (`3_000L` ms) while draft remains non-empty and actively edited.
 * - Emits immediate `is_typing: false` on send, clearing to empty, target switch, focus blur,
 *   or [idleTimeoutMs] (`4_000L` ms) idle without duplicate stop calls.
 */
class TypingComposerEmitter(
    private val scope: CoroutineScope,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
    private val heartbeatIntervalMs: Long = TypingIndicatorPolicy.HEARTBEAT_INTERVAL_MS,
    private val idleTimeoutMs: Long = TypingIndicatorPolicy.IDLE_TIMEOUT_MS,
    private val sendTyping: suspend (target: TypingTarget, isTyping: Boolean) -> Unit,
) {
    private var activeTarget: TypingTarget? = null
    private var lastEditMs: Long = 0L
    private var lastSentStartMs: Long = 0L
    private var idleJob: Job? = null
    private var heartbeatJob: Job? = null

    val currentActiveTarget: TypingTarget?
        get() = activeTarget

    fun onTextChanged(
        text: String,
        isDirect: Boolean,
        targetId: String?,
        isFocused: Boolean = true,
    ) {
        val cleanTargetId = ReadReceiptPolicy.nonEmptyTrimmed(targetId)
        if (!isFocused || cleanTargetId == null || text.isBlank()) {
            stop()
            return
        }

        val nextTarget = TypingTarget(isDirect = isDirect, targetId = cleanTargetId)
        val previous = activeTarget
        if (previous != null && previous != nextTarget) {
            stop()
        }

        val now = nowMs()
        lastEditMs = now

        if (activeTarget == null) {
            activeTarget = nextTarget
            lastSentStartMs = now
            dispatchTyping(nextTarget, isTyping = true)
            scheduleIdle(nextTarget)
            return
        }

        val elapsedSinceStart = now - lastSentStartMs
        if (elapsedSinceStart >= heartbeatIntervalMs) {
            heartbeatJob?.cancel()
            heartbeatJob = null
            lastSentStartMs = now
            dispatchTyping(nextTarget, isTyping = true)
        } else {
            scheduleHeartbeat(nextTarget, heartbeatIntervalMs - elapsedSinceStart)
        }
        scheduleIdle(nextTarget)
    }

    /** Stops the active typing indicator immediately (strict no-op if already inactive). */
    fun stop() {
        idleJob?.cancel()
        idleJob = null
        heartbeatJob?.cancel()
        heartbeatJob = null
        val target = activeTarget ?: return
        activeTarget = null
        lastEditMs = 0L
        lastSentStartMs = 0L
        dispatchTyping(target, isTyping = false)
    }

    /** Cancels timers and drops active state without emitting a network call (e.g. on teardown). */
    fun cancel() {
        idleJob?.cancel()
        idleJob = null
        heartbeatJob?.cancel()
        heartbeatJob = null
        activeTarget = null
        lastEditMs = 0L
        lastSentStartMs = 0L
    }

    private fun scheduleIdle(target: TypingTarget) {
        idleJob?.cancel()
        idleJob = scope.launch {
            delay(idleTimeoutMs)
            if (activeTarget == target) {
                stop()
            }
        }
    }

    private fun scheduleHeartbeat(target: TypingTarget, delayMs: Long) {
        if (heartbeatJob?.isActive == true) return
        heartbeatJob = scope.launch {
            delay(delayMs.coerceAtLeast(0L))
            val now = nowMs()
            if (activeTarget == target && lastEditMs > lastSentStartMs && (now - lastEditMs) < idleTimeoutMs) {
                lastSentStartMs = now
                dispatchTyping(target, isTyping = true)
            }
        }
    }

    private fun dispatchTyping(target: TypingTarget, isTyping: Boolean) {
        scope.launch {
            try {
                sendTyping(target, isTyping)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Throwable) {
                // Non-fatal; never surface toast or log DM typing state.
            }
        }
    }
}
