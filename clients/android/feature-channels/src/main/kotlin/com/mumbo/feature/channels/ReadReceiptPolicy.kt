package com.mumbo.feature.channels

import androidx.compose.runtime.Immutable
import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.core.network.PeerReadReceipt
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.ReadCursorDto
import com.mumbo.core.network.ReadCursorUpdatedPayload
import com.mumbo.core.voice.VoiceParticipant
import java.util.Locale
import java.util.TimeZone
import kotlin.math.abs

/**
 * Axis lock result for Photo Stack drag vs. vertical timeline scroll / timestamp-peek arbitration
 * matching `IMessagePhotoStackGestureLock` in `docs/ui-reference/imessage-chat-v2/README.md` §3.
 */
enum class PhotoStackGestureAxis {
    UNDECIDED,
    HORIZONTAL,
    VERTICAL,
}

/**
 * Resolved reader entry for watermark mini-avatar stacks, inline reader summaries,
 * and the Reader Inspector sheet (`docs/ui-reference/read-receipts-who-read/README.md`).
 */
@Immutable
data class MessageReader(
    val identity: String,
    val displayName: String,
    val hasAvatar: Boolean? = null,
    val avatarEtag: String? = null,
    val readAt: String? = null,
    val lastReadMessageId: String = "",
    val lastReadSeq: Long? = null,
) {
    val readAtEpochMs: Long
        get() = readAt?.let { ReadReceiptPolicy.parseIsoTimestampMillis(it) } ?: 0L
}

/**
 * Present channel participant who has not yet read a message.
 */
@Immutable
data class UnreadMember(
    val identity: String,
    val displayName: String,
)

/**
 * Pure, offline-testable data model for the Reader Inspector bottom sheet.
 */
@Immutable
data class ReaderInspectorModel(
    val readers: List<MessageReader> = emptyList(),
    val unreadParticipants: List<UnreadMember> = emptyList(),
    val isDirectMessage: Boolean = false,
) {
    val isEmpty: Boolean
        get() = readers.isEmpty()
}

/**
 * Non-regressively merged optional profile metadata from read-cursor payloads.
 */
@Immutable
data class ReaderMetadata(
    val displayName: String?,
    val hasAvatar: Boolean?,
    val avatarEtag: String?,
)

/**
 * Bounded avatar-stack slice (`visible` capped at `maxVisible` + `overflowCount` for `+N`).
 */
@Immutable
data class AvatarStackSlice(
    val visible: List<MessageReader>,
    val overflowCount: Int,
)

/**
 * Pure Kotlin read-receipt, unread-badge, DM privacy isolation, composer, and gesture-lock
 * helpers aligned with `docs/ui-reference/imessage-chat-v2/README.md`,
 * `docs/ui-reference/read-receipts-who-read/README.md`, and `protocol/openapi.yaml`.
 *
 * Kept strictly free of Android framework classes so JVM unit tests run fast and offline.
 */
object ReadReceiptPolicy {
    const val MAX_UNREAD_BADGE_DISPLAY: Int = 99
    const val READ_CURSOR_DEBOUNCE_MS: Long = 350L
    const val MAX_VISIBLE_MINI_AVATARS: Int = 5
    const val INITIAL_FALLBACK_PALETTE_SIZE: Int = 6

    private val SUPPORTED_IMAGE_EXTENSIONS: Set<String> = setOf("jpg", "jpeg", "png", "gif", "webp")

    /**
     * Monotonic non-regressing read-cursor check:
     * - When both sequence numbers are positive, advances strictly when `candidateSeq > currentSeq`.
     * - Never regresses when `candidateSeq < currentSeq` or when `candidateMessageId` is blank.
     * - When sequence numbers are missing, advances when `currentMessageId` is blank or differs.
     */
    fun shouldAdvance(
        currentMessageId: String?,
        currentSeq: Long?,
        candidateMessageId: String,
        candidateSeq: Long?,
    ): Boolean {
        val cleanCandidate = candidateMessageId.trim()
        if (cleanCandidate.isEmpty()) return false
        val cleanCurrent = currentMessageId?.trim().orEmpty()
        if (cleanCurrent.isEmpty()) return true
        val curSeq = currentSeq?.takeIf { it > 0L }
        val candSeq = candidateSeq?.takeIf { it > 0L }
        if (curSeq != null && candSeq != null) {
            return candSeq > curSeq
        }
        if (curSeq != null && candSeq == null) {
            return false
        }
        if (curSeq == null && candSeq != null) {
            return true
        }
        return cleanCandidate != cleanCurrent
    }

    /**
     * Fail-closed authorization check for SSE `read_cursor_updated` events with `scope == "direct"`.
     * Rejects any event unless [localIdentity] matches either `identity` or `peer_identity`.
     */
    fun isAuthorizedDirectEvent(
        payload: ReadCursorUpdatedPayload,
        localIdentity: String?,
    ): Boolean {
        if (payload.scope != "direct") return false
        val local = localIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        val actor = payload.identity.trim().takeIf { it.isNotEmpty() } ?: return false
        val peer = payload.peerIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        if (payload.lastReadMessageId.isBlank()) return false
        if (actor == peer) return false
        return actor == local || peer == local
    }

    /**
     * Formats sidebar unread badge count (`1..99`, capped at `"99+"`, `null` when `<= 0`).
     */
    fun formatUnreadBadge(count: Int): String? {
        if (count <= 0) return null
        return if (count > MAX_UNREAD_BADGE_DISPLAY) "${MAX_UNREAD_BADGE_DISPLAY}+" else count.toString()
    }

    /**
     * Counts other participants (strictly excluding [localIdentity]) whose channel read cursor
     * covers the given message.
     */
    fun countOtherChannelReaders(
        cursors: List<ReadCursorDto>,
        localIdentity: String?,
        targetMessageId: String,
        targetSeq: Long?,
    ): Int {
        if (cursors.isEmpty() || targetMessageId.isBlank()) return 0
        val selfId = localIdentity?.trim().orEmpty()
        val msgSeq = targetSeq?.takeIf { it > 0L }
        val seenReaders = HashSet<String>()
        for (cursor in cursors) {
            val reader = cursor.identity.trim()
            if (reader.isEmpty() || (selfId.isNotEmpty() && reader == selfId)) continue
            val cursorSeq = cursor.lastReadSeq?.takeIf { it > 0L }
            val hasRead = when {
                msgSeq != null && cursorSeq != null -> cursorSeq >= msgSeq
                else -> cursor.lastReadMessageId == targetMessageId
            }
            if (hasRead) {
                seenReaders.add(reader)
            }
        }
        return seenReaders.size
    }

    /**
     * Returns whether the DM peer's receipt covers the given outgoing message.
     */
    fun isDirectMessageReadByPeer(
        peerReceipt: PeerReadReceipt?,
        messageId: String,
        messageSeq: Long?,
    ): Boolean {
        val receipt = peerReceipt ?: return false
        if (receipt.lastReadMessageId.isBlank() || messageId.isBlank()) return false
        val msgSeq = messageSeq?.takeIf { it > 0L }
        val peerSeq = receipt.lastReadSeq?.takeIf { it > 0L }
        return if (msgSeq != null && peerSeq != null) {
            peerSeq >= msgSeq
        } else {
            receipt.lastReadMessageId == messageId
        }
    }

    /**
     * Formats lightweight outgoing delivery/read-receipt caption per `docs/ui-reference/imessage-chat-v2/` §6.
     */
    fun formatDeliveryCaption(
        isDirect: Boolean,
        deliveryState: MessageDeliveryState,
        deliveryError: String? = null,
        readerCount: Int = 0,
        isReadByPeer: Boolean = false,
    ): String = when (deliveryState) {
        MessageDeliveryState.SENDING -> "Sending…"
        MessageDeliveryState.FAILED -> deliveryError?.trim()?.takeIf { it.isNotEmpty() } ?: "Not sent"
        MessageDeliveryState.SENT -> when {
            isDirect && isReadByPeer -> "Read"
            !isDirect && readerCount > 0 -> "Read by $readerCount"
            else -> "Delivered"
        }
    }

    /** Returns trimmed [raw] when non-empty, or `null` otherwise. */
    fun nonEmptyTrimmed(raw: String?): String? {
        val cleaned = raw?.trim() ?: return null
        return if (cleaned.isEmpty()) null else cleaned
    }

    /** Returns whether [locale] is Simplified/Traditional Chinese (`zh*`). */
    fun isChineseLocale(locale: Locale = Locale.getDefault()): Boolean =
        locale.language.lowercase(Locale.US).startsWith("zh")

    /**
     * Non-regressively merges optional reader profile metadata.
     * - Preserves existing non-blank `displayName` and `hasAvatar` when omitted by partial payloads.
     * - Explicitly clears `avatarEtag` when `incomingHasAvatar == false`.
     */
    fun mergedMetadata(
        existingDisplayName: String?,
        existingHasAvatar: Boolean?,
        existingAvatarEtag: String?,
        incomingDisplayName: String?,
        incomingHasAvatar: Boolean?,
        incomingAvatarEtag: String?,
    ): ReaderMetadata {
        val displayName = nonEmptyTrimmed(incomingDisplayName) ?: nonEmptyTrimmed(existingDisplayName)
        val hasAvatar = incomingHasAvatar ?: existingHasAvatar
        val avatarEtag = if (incomingHasAvatar == false) {
            null
        } else {
            nonEmptyTrimmed(incomingAvatarEtag) ?: nonEmptyTrimmed(existingAvatarEtag)
        }
        return ReaderMetadata(
            displayName = displayName,
            hasAvatar = hasAvatar,
            avatarEtag = avatarEtag,
        )
    }

    /** Returns `true` when [candidate] ISO-8601 timestamp is strictly newer than [than]. */
    fun isNewerTimestamp(candidate: String?, than: String?): Boolean {
        val candRaw = nonEmptyTrimmed(candidate) ?: return false
        val currRaw = nonEmptyTrimmed(than) ?: return true
        val candMs = parseIsoTimestampMillis(candRaw)
        val currMs = parseIsoTimestampMillis(currRaw)
        return if (candMs > 0L && currMs > 0L) {
            candMs > currMs
        } else {
            candRaw > currRaw
        }
    }

    /** Returns whether a read cursor covers `(messageId, messageSeq)`. */
    fun cursorCoversMessage(
        cursorMessageId: String,
        cursorSeq: Long?,
        messageId: String,
        messageSeq: Long?,
    ): Boolean {
        val cleanCursorId = nonEmptyTrimmed(cursorMessageId) ?: return false
        val cleanMsgId = nonEmptyTrimmed(messageId) ?: return false
        val cSeq = cursorSeq?.takeIf { it > 0L }
        val mSeq = messageSeq?.takeIf { it > 0L }
        return if (cSeq != null && mSeq != null) {
            cSeq >= mSeq
        } else {
            cleanCursorId == cleanMsgId
        }
    }

    /** Builds a lookup of latest non-system sender display names keyed by trimmed identity. */
    fun historySenderNames(messages: List<ChannelChatMessage>): Map<String, String> {
        val result = LinkedHashMap<String, String>()
        for (message in messages) {
            if (message.isSystem) continue
            val id = nonEmptyTrimmed(message.senderId) ?: continue
            val name = nonEmptyTrimmed(message.senderName) ?: continue
            result[id] = name
        }
        return result
    }

    /**
     * Resolves a reader's display name using the exact 5-step fallback chain:
     * 1. Local social alias/note (`socialAliases`)
     * 2. `cursorDisplayName`
     * 3. Live presence participant display name (`presenceParticipants` then `channelParticipants`)
     * 4. History message sender display name (`historySenderNames`)
     * 5. Raw trimmed `identity`
     */
    fun resolveReaderDisplayName(
        identity: String,
        cursorDisplayName: String? = null,
        socialAliases: Map<String, String> = emptyMap(),
        presenceParticipants: List<PresenceParticipant> = emptyList(),
        channelParticipants: List<VoiceParticipant> = emptyList(),
        historySenderNames: Map<String, String> = emptyMap(),
    ): String {
        val trimmedId = identity.trim()
        nonEmptyTrimmed(socialAliases[trimmedId])?.let { return it }
        nonEmptyTrimmed(cursorDisplayName)?.let { return it }
        presenceParticipants
            .firstOrNull { it.identity.trim() == trimmedId }
            ?.let { nonEmptyTrimmed(it.displayName) }
            ?.let { return it }
        channelParticipants
            .firstOrNull { it.id.trim() == trimmedId }
            ?.let { nonEmptyTrimmed(it.displayName) }
            ?.let { return it }
        nonEmptyTrimmed(historySenderNames[trimmedId])?.let { return it }
        return trimmedId
    }

    /**
     * Deterministic reader ordering matching Apple `#562`:
     * `updatedAt` DESC -> `displayName` ASC (case-insensitive, then exact) -> `identity` ASC.
     */
    fun compareReaders(lhs: MessageReader, rhs: MessageReader): Int {
        val lMs = lhs.readAtEpochMs
        val rMs = rhs.readAtEpochMs
        if (lMs > 0L && rMs > 0L && lMs != rMs) {
            return rMs.compareTo(lMs)
        }
        if ((lMs > 0L) != (rMs > 0L)) {
            return if (lMs > 0L) -1 else 1
        }
        val lRaw = lhs.readAt.orEmpty()
        val rRaw = rhs.readAt.orEmpty()
        if (lRaw != rRaw) {
            return rRaw.compareTo(lRaw)
        }
        val ciOrder = lhs.displayName.lowercase(Locale.ROOT).compareTo(rhs.displayName.lowercase(Locale.ROOT))
        if (ciOrder != 0) return ciOrder
        val exactOrder = lhs.displayName.compareTo(rhs.displayName)
        if (exactOrder != 0) return exactOrder
        return lhs.identity.compareTo(rhs.identity)
    }

    /**
     * Returns distinct readers whose cursor covers `(messageId, messageSeq)`, sorted
     * deterministically via [compareReaders].
     */
    fun readersForMessage(
        cursors: List<ReadCursorDto>,
        messageId: String,
        messageSeq: Long?,
        excludingIdentity: String? = null,
        socialAliases: Map<String, String> = emptyMap(),
        presenceParticipants: List<PresenceParticipant> = emptyList(),
        channelParticipants: List<VoiceParticipant> = emptyList(),
        historySenderNames: Map<String, String> = emptyMap(),
    ): List<MessageReader> {
        if (cursors.isEmpty() || messageId.isBlank()) return emptyList()
        val excluded = nonEmptyTrimmed(excludingIdentity)
        val byIdentity = LinkedHashMap<String, MessageReader>()
        for (cursor in cursors) {
            val readerId = nonEmptyTrimmed(cursor.identity) ?: continue
            if (readerId == excluded) continue
            if (!cursorCoversMessage(cursor.lastReadMessageId, cursor.lastReadSeq, messageId, messageSeq)) {
                continue
            }
            val displayName = resolveReaderDisplayName(
                identity = readerId,
                cursorDisplayName = cursor.displayName,
                socialAliases = socialAliases,
                presenceParticipants = presenceParticipants,
                channelParticipants = channelParticipants,
                historySenderNames = historySenderNames,
            )
            val entry = MessageReader(
                identity = readerId,
                displayName = displayName,
                hasAvatar = cursor.hasAvatar,
                avatarEtag = if (cursor.hasAvatar == false) null else nonEmptyTrimmed(cursor.avatarEtag),
                readAt = nonEmptyTrimmed(cursor.updatedAt),
                lastReadMessageId = cursor.lastReadMessageId,
                lastReadSeq = cursor.lastReadSeq,
            )
            val existing = byIdentity[readerId]
            if (existing == null) {
                byIdentity[readerId] = entry
            } else {
                val isFresher = shouldAdvance(
                    currentMessageId = existing.lastReadMessageId,
                    currentSeq = existing.lastReadSeq,
                    candidateMessageId = entry.lastReadMessageId,
                    candidateSeq = entry.lastReadSeq,
                ) || (
                    entry.lastReadMessageId == existing.lastReadMessageId &&
                        isNewerTimestamp(entry.readAt, existing.readAt)
                    )
                val mergedMeta = mergedMetadata(
                    existingDisplayName = existing.displayName,
                    existingHasAvatar = existing.hasAvatar,
                    existingAvatarEtag = existing.avatarEtag,
                    incomingDisplayName = entry.displayName,
                    incomingHasAvatar = entry.hasAvatar,
                    incomingAvatarEtag = entry.avatarEtag,
                )
                val base = if (isFresher) entry else existing
                byIdentity[readerId] = base.copy(
                    displayName = mergedMeta.displayName ?: base.displayName,
                    hasAvatar = mergedMeta.hasAvatar,
                    avatarEtag = mergedMeta.avatarEtag,
                )
            }
        }
        return byIdentity.values.sortedWith(Comparator(::compareReaders))
    }

    /**
     * Maps each non-excluded reader to the latest visible non-system sent message they did not
     * author whose `(id, seq)` is covered by their cursor, keyed by `message.id`.
     */
    fun watermarkReadersByMessage(
        messages: List<ChannelChatMessage>,
        cursors: List<ReadCursorDto>,
        excludingIdentity: String? = null,
        socialAliases: Map<String, String> = emptyMap(),
        presenceParticipants: List<PresenceParticipant> = emptyList(),
        channelParticipants: List<VoiceParticipant> = emptyList(),
        historySenderNames: Map<String, String>? = null,
    ): Map<String, List<MessageReader>> {
        if (messages.isEmpty() || cursors.isEmpty()) return emptyMap()
        val excluded = nonEmptyTrimmed(excludingIdentity)
        val candidateMessages = messages.filter { msg ->
            !msg.isSystem &&
                msg.deliveryState == MessageDeliveryState.SENT &&
                nonEmptyTrimmed(msg.id) != null
        }
        if (candidateMessages.isEmpty()) return emptyMap()
        val resolvedHistory = historySenderNames ?: historySenderNames(messages)

        val latestCursorByReader = LinkedHashMap<String, ReadCursorDto>()
        for (cursor in cursors) {
            val readerId = nonEmptyTrimmed(cursor.identity) ?: continue
            if (readerId == excluded || nonEmptyTrimmed(cursor.lastReadMessageId) == null) continue
            val existing = latestCursorByReader[readerId]
            if (existing == null) {
                latestCursorByReader[readerId] = cursor
            } else {
                val shouldReplace = shouldAdvance(
                    currentMessageId = existing.lastReadMessageId,
                    currentSeq = existing.lastReadSeq,
                    candidateMessageId = cursor.lastReadMessageId,
                    candidateSeq = cursor.lastReadSeq,
                ) || (
                    cursor.lastReadMessageId == existing.lastReadMessageId &&
                        isNewerTimestamp(cursor.updatedAt, existing.updatedAt)
                    )
                val meta = mergedMetadata(
                    existingDisplayName = existing.displayName,
                    existingHasAvatar = existing.hasAvatar,
                    existingAvatarEtag = existing.avatarEtag,
                    incomingDisplayName = cursor.displayName,
                    incomingHasAvatar = cursor.hasAvatar,
                    incomingAvatarEtag = cursor.avatarEtag,
                )
                val winner = if (shouldReplace) cursor else existing
                latestCursorByReader[readerId] = winner.copy(
                    displayName = meta.displayName,
                    hasAvatar = meta.hasAvatar,
                    avatarEtag = meta.avatarEtag,
                )
            }
        }

        val buckets = LinkedHashMap<String, MutableList<MessageReader>>()
        for ((readerId, cursor) in latestCursorByReader) {
            val landingMessage = candidateMessages.lastOrNull { msg ->
                if (msg.senderId.trim() == readerId) return@lastOrNull false
                cursorCoversMessage(
                    cursorMessageId = cursor.lastReadMessageId,
                    cursorSeq = cursor.lastReadSeq,
                    messageId = msg.id,
                    messageSeq = msg.seq,
                )
            } ?: continue
            val displayName = resolveReaderDisplayName(
                identity = readerId,
                cursorDisplayName = cursor.displayName,
                socialAliases = socialAliases,
                presenceParticipants = presenceParticipants,
                channelParticipants = channelParticipants,
                historySenderNames = resolvedHistory,
            )
            val reader = MessageReader(
                identity = readerId,
                displayName = displayName,
                hasAvatar = cursor.hasAvatar,
                avatarEtag = if (cursor.hasAvatar == false) null else nonEmptyTrimmed(cursor.avatarEtag),
                readAt = nonEmptyTrimmed(cursor.updatedAt),
                lastReadMessageId = cursor.lastReadMessageId,
                lastReadSeq = cursor.lastReadSeq,
            )
            buckets.getOrPut(landingMessage.id) { mutableListOf() }.add(reader)
        }

        return buckets.mapValues { (_, list) ->
            list.sortedWith(Comparator(::compareReaders))
        }
    }

    /**
     * Builds a pure [ReaderInspectorModel] for a channel or DM message.
     * Strictly omits `unreadParticipants` for direct messages (fail-closed DM privacy).
     */
    fun buildReaderInspectorModel(
        message: ChannelChatMessage,
        channelReadCursors: List<ReadCursorDto> = emptyList(),
        directPeerReceipt: PeerReadReceipt? = null,
        directPeerDisplayName: String? = null,
        channelParticipants: List<VoiceParticipant> = emptyList(),
        presenceParticipants: List<PresenceParticipant> = emptyList(),
        localIdentity: String? = null,
        socialAliases: Map<String, String> = emptyMap(),
        historySenderNames: Map<String, String> = emptyMap(),
        isDirectMessage: Boolean = false,
    ): ReaderInspectorModel {
        val senderId = message.senderId.trim()
        val localId = nonEmptyTrimmed(localIdentity)
        val msgId = nonEmptyTrimmed(message.id).orEmpty()

        if (isDirectMessage) {
            if (msgId.isEmpty() ||
                directPeerReceipt == null ||
                !isDirectMessageReadByPeer(directPeerReceipt, msgId, message.seq)
            ) {
                return ReaderInspectorModel(
                    readers = emptyList(),
                    unreadParticipants = emptyList(),
                    isDirectMessage = true,
                )
            }
            val peerName = resolveReaderDisplayName(
                identity = directPeerReceipt.identity,
                cursorDisplayName = directPeerReceipt.displayName ?: directPeerDisplayName,
                socialAliases = socialAliases,
                presenceParticipants = presenceParticipants,
                channelParticipants = channelParticipants,
                historySenderNames = historySenderNames,
            )
            val peerReader = MessageReader(
                identity = directPeerReceipt.identity.trim(),
                displayName = peerName,
                hasAvatar = directPeerReceipt.hasAvatar,
                avatarEtag = if (directPeerReceipt.hasAvatar == false) {
                    null
                } else {
                    nonEmptyTrimmed(directPeerReceipt.avatarEtag)
                },
                readAt = nonEmptyTrimmed(directPeerReceipt.updatedAt),
                lastReadMessageId = directPeerReceipt.lastReadMessageId,
                lastReadSeq = directPeerReceipt.lastReadSeq,
            )
            return ReaderInspectorModel(
                readers = listOf(peerReader),
                unreadParticipants = emptyList(),
                isDirectMessage = true,
            )
        }

        val readers = if (msgId.isEmpty()) {
            emptyList()
        } else {
            readersForMessage(
                cursors = channelReadCursors,
                messageId = msgId,
                messageSeq = message.seq,
                excludingIdentity = senderId,
                socialAliases = socialAliases,
                presenceParticipants = presenceParticipants,
                channelParticipants = channelParticipants,
                historySenderNames = historySenderNames,
            )
        }

        val readerIds = readers.mapTo(HashSet()) { it.identity }
        val seenUnread = HashSet<String>()
        val unread = mutableListOf<UnreadMember>()
        for (participant in channelParticipants) {
            val pid = nonEmptyTrimmed(participant.id) ?: continue
            if (pid == senderId) continue
            if (senderId == localId && pid == localId) continue
            if (pid in readerIds || !seenUnread.add(pid)) continue
            val resolvedName = resolveReaderDisplayName(
                identity = pid,
                cursorDisplayName = null,
                socialAliases = socialAliases,
                presenceParticipants = presenceParticipants,
                channelParticipants = channelParticipants,
                historySenderNames = historySenderNames,
            )
            unread.add(UnreadMember(identity = pid, displayName = resolvedName))
        }
        unread.sortWith(
            compareBy<UnreadMember>(
                { it.displayName.lowercase(Locale.ROOT) },
                { it.displayName },
                { it.identity },
            ),
        )

        return ReaderInspectorModel(
            readers = readers,
            unreadParticipants = unread,
            isDirectMessage = false,
        )
    }

    /** Caps visible mini-avatars to [maxVisible] and computes the `+N` overflow count. */
    fun sliceAvatarStack(
        readers: List<MessageReader>,
        maxVisible: Int = MAX_VISIBLE_MINI_AVATARS,
    ): AvatarStackSlice {
        val cap = maxVisible.coerceAtLeast(1)
        return if (readers.size <= cap) {
            AvatarStackSlice(visible = readers, overflowCount = 0)
        } else {
            AvatarStackSlice(
                visible = readers.take(cap),
                overflowCount = readers.size - cap,
            )
        }
    }

    /**
     * Compact localized inline reader summary matching Apple `#562`:
     * - EN: `"Read by Alice"`, `"Read by Alice, Bob"`, `"Read by Alice, Bob +2"`
     * - zh-Hans: `"Alice 已读"`, `"Alice、Bob 已读"`, `"Alice、Bob 等 4 人已读"`
     */
    fun formatReaderSummary(
        readers: List<MessageReader>,
        locale: Locale = Locale.getDefault(),
    ): String {
        if (readers.isEmpty()) return ""
        val chinese = isChineseLocale(locale)
        return when (readers.size) {
            1 -> {
                val first = readers[0].displayName
                if (chinese) "$first 已读" else "Read by $first"
            }
            2 -> {
                val first = readers[0].displayName
                val second = readers[1].displayName
                if (chinese) "$first、$second 已读" else "Read by $first, $second"
            }
            else -> {
                val first = readers[0].displayName
                val second = readers[1].displayName
                if (chinese) {
                    "$first、$second 等 ${readers.size} 人已读"
                } else {
                    "Read by $first, $second +${readers.size - 2}"
                }
            }
        }
    }

    /**
     * Formats an ISO-8601 UTC read timestamp as `HH:mm` in [timeZone].
     * Returns `null` when absent or unparseable (no stray separator dot in UI).
     */
    fun formatReadTimestamp(
        raw: String?,
        timeZone: TimeZone = TimeZone.getDefault(),
    ): String? {
        val cleaned = nonEmptyTrimmed(raw) ?: return null
        val epochMs = parseIsoTimestampMillis(cleaned)
        if (epochMs <= 0L) return null
        return runCatching {
            java.text.SimpleDateFormat("HH:mm", Locale.US).apply {
                this.timeZone = timeZone
            }.format(java.util.Date(epochMs))
        }.getOrNull()
    }

    /**
     * Formats DM receipt label: `"Read · HH:mm"` / `"已读 · HH:mm"`, or plain `"Read"` / `"已读"`
     * when timestamp is absent or unparseable.
     */
    fun formatDirectReadCaption(
        readAt: String?,
        locale: Locale = Locale.getDefault(),
        timeZone: TimeZone = TimeZone.getDefault(),
    ): String {
        val word = if (isChineseLocale(locale)) "已读" else "Read"
        val timeText = formatReadTimestamp(readAt, timeZone)
        return if (timeText != null) "$word · $timeText" else word
    }

    /** Extracts the uppercase initial character matching Apple's `MumboAvatarView.initialCharacter`. */
    fun initialCharacter(displayName: String, fallback: String = ""): String {
        val trimmed = displayName.trim()
        if (trimmed.isNotEmpty()) {
            val firstCodePoint = trimmed.codePointAt(0)
            return String(Character.toChars(firstCodePoint)).uppercase(Locale.ROOT)
        }
        val trimmedFallback = fallback.trim()
        if (trimmedFallback.isNotEmpty()) {
            val firstCodePoint = trimmedFallback.codePointAt(0)
            return String(Character.toChars(firstCodePoint)).uppercase(Locale.ROOT)
        }
        return "?"
    }

    /**
     * Deterministic FNV-1a 64-bit hash bucket (`0 until INITIAL_FALLBACK_PALETTE_SIZE`)
     * matching Apple `MumboAvatarView.initialFallbackColor`.
     */
    fun initialFallbackColorIndex(seed: String): Int {
        var hash: ULong = 1469598103934665603uL
        val prime: ULong = 1099511628211uL
        for (byte in seed.toByteArray(Charsets.UTF_8)) {
            hash = hash xor byte.toUByte().toULong()
            hash *= prime
        }
        return (hash % INITIAL_FALLBACK_PALETTE_SIZE.toULong()).toInt()
    }

    /**
     * iMessage v2 composer rule: embedded right-edge Send (`↑`) button is visible only when
     * trimmed text is non-empty or at least one ready/pending attachment exists.
     */
    fun shouldShowComposerSendButton(
        draftText: String,
        hasReadyAttachment: Boolean,
        hasPendingAttachment: Boolean = false,
    ): Boolean = draftText.trim().isNotEmpty() || hasReadyAttachment || hasPendingAttachment

    /**
     * Resolves drag direction lock inside `IMessagePhotoStack`:
     * once `max(|dx|, |dy|) >= touchSlopPx`, horizontal wins when `|dx| >= |dy| * 0.9f`.
     */
    fun resolvePhotoStackGestureLock(
        totalDx: Float,
        totalDy: Float,
        touchSlopPx: Float,
    ): PhotoStackGestureAxis {
        val absDx = abs(totalDx)
        val absDy = abs(totalDy)
        val threshold = touchSlopPx.coerceAtLeast(1f)
        if (maxOf(absDx, absDy) < threshold) {
            return PhotoStackGestureAxis.UNDECIDED
        }
        return if (absDx >= absDy * 0.9f) {
            PhotoStackGestureAxis.HORIZONTAL
        } else {
            PhotoStackGestureAxis.VERTICAL
        }
    }

    /**
     * Checks whether a pointer start coordinate falls inside any registered Photo Stack rect.
     */
    fun isPointInsideAnyRect(
        x: Float,
        y: Float,
        leftTopRightBottoms: Iterable<FloatArray>,
    ): Boolean {
        for (rect in leftTopRightBottoms) {
            if (rect.size == 4 && x >= rect[0] && x <= rect[2] && y >= rect[1] && y <= rect[3]) {
                return true
            }
        }
        return false
    }

    /**
     * Validates a file selected via `"Send File"` against the server's supported attachment MIME
     * types (raster images only today) so non-image files surface clear error feedback.
     */
    fun isSupportedFileAttachment(
        displayName: String,
        mimeType: String?,
    ): Boolean {
        val normalizedMime = mimeType?.substringBefore(';')?.trim()?.lowercase(Locale.US)
        if (!normalizedMime.isNullOrEmpty()) {
            return normalizedMime in AttachmentUploadLimits.ALLOWED_MIME_TYPES
        }
        val ext = displayName.substringAfterLast('.', missingDelimiterValue = "").trim().lowercase(Locale.US)
        return ext in SUPPORTED_IMAGE_EXTENSIONS
    }

    /**
     * Deduplicates and sorts channel messages stably by `(seq if > 0 else Long.MAX_VALUE, epochMs, id)`.
     * Matches server-confirmed messages to optimistic locals via either `id` or non-blank `clientMsgId`.
     */
    fun mergeChannelMessages(
        existing: List<ChannelChatMessage>,
        incoming: List<ChannelChatMessage>,
    ): List<ChannelChatMessage> {
        if (incoming.isEmpty()) return existing
        val result = existing.toMutableList()
        for (candidate in incoming) {
            val matchIndex = result.indexOfFirst { current ->
                current.id == candidate.id ||
                    (candidate.clientMsgId.isNotBlank() &&
                        (current.clientMsgId == candidate.clientMsgId || current.id == candidate.clientMsgId)) ||
                    (current.clientMsgId.isNotBlank() && current.clientMsgId == candidate.id)
            }
            if (matchIndex >= 0) {
                val prev = result[matchIndex]
                // Prefer authoritative server record, and on equal id/seq prefer newer editedAt or newly set deletedAt.
                val shouldReplace = shouldIncomingReplaceExisting(prev, candidate)
                val merged = if (shouldReplace) {
                    val isCandidateDeleted = !candidate.deletedAt.isNullOrBlank()
                    val resolvedReactions = when {
                        isCandidateDeleted -> emptyList()
                        candidate.reactions.isNotEmpty() -> candidate.reactions
                        prev.reactions.isNotEmpty() && candidate.editedAt != prev.editedAt -> prev.reactions
                        else -> candidate.reactions
                    }
                    candidate.copy(
                        isLocal = prev.isLocal || candidate.isLocal,
                        clientMsgId = candidate.clientMsgId.ifBlank { prev.clientMsgId },
                        timestampEpochMs = if (candidate.timestampEpochMs > 0L) candidate.timestampEpochMs else prev.timestampEpochMs,
                        timestampLabel = candidate.timestampLabel.ifBlank { prev.timestampLabel },
                        replyToId = candidate.replyToId ?: prev.replyToId,
                        reactions = resolvedReactions,
                        deliveryState = if (candidate.deliveryState == MessageDeliveryState.FAILED) {
                            candidate.deliveryState
                        } else {
                            MessageDeliveryState.SENT
                        },
                        deliveryError = if (candidate.deliveryState == MessageDeliveryState.FAILED) {
                            candidate.deliveryError
                        } else {
                            null
                        },
                    )
                } else {
                    prev
                }
                result[matchIndex] = merged
            } else {
                result.add(candidate)
            }
        }
        return result.sortedWith(
            compareBy<ChannelChatMessage>(
                { if (it.id.startsWith("system-welcome-")) 0 else 1 },
                { it.timestampEpochMs },
                { if (it.seq > 0L) 0 else 1 },
                { if (it.seq > 0L) it.seq else 0L },
                { it.id },
            ),
        )
    }

    private fun shouldIncomingReplaceExisting(
        prev: ChannelChatMessage,
        candidate: ChannelChatMessage,
    ): Boolean {
        if (prev.seq <= 0L && candidate.seq > 0L) return true
        if (prev.seq > 0L && candidate.seq <= 0L) return false
        if (prev.seq <= 0L && candidate.seq <= 0L) return true

        val prevDeleted = !prev.deletedAt.isNullOrBlank()
        val candDeleted = !candidate.deletedAt.isNullOrBlank()
        if (candDeleted && !prevDeleted) return true
        if (prevDeleted && !candDeleted) return false

        val prevEdited = prev.editedAt?.trim()?.takeIf { it.isNotEmpty() }
        val candEdited = candidate.editedAt?.trim()?.takeIf { it.isNotEmpty() }
        if (candEdited != null && prevEdited == null) return true
        if (candEdited == null && prevEdited != null) return false
        if (candEdited != null && prevEdited != null) {
            val cmp = compareIsoTimestamps(candEdited, prevEdited)
            if (cmp > 0) return true
            if (cmp < 0) return false
            return false
        }
        return true
    }

    /**
     * Compares two ISO-8601 UTC timestamps including optional fractional milliseconds without
     * requiring `java.time` (`minSdk = 24`).
     */
    internal fun compareIsoTimestamps(a: String, b: String): Int {
        val aBase = parseIsoTimestampMillis(a)
        val bBase = parseIsoTimestampMillis(b)
        if (aBase != bBase) return aBase.compareTo(bBase)
        val aFrac = extractIsoSubSecondMicros(a)
        val bFrac = extractIsoSubSecondMicros(b)
        return aFrac.compareTo(bFrac)
    }

    private fun extractIsoSubSecondMicros(raw: String): Long {
        val match = Regex("\\.(\\d+)(?=Z|[+-]\\d{2}:?\\d{2}$)").find(raw.trim()) ?: return 0L
        val digits = match.groupValues[1]
        val normalized = if (digits.length >= 6) digits.substring(0, 6) else digits.padEnd(6, '0')
        return normalized.toLongOrNull() ?: 0L
    }

    /**
     * Parses a minimal ISO-8601 UTC timestamp (`yyyy-MM-dd'T'HH:mm:ss(.SSS)?Z`) without requiring
     * `java.time` (keeps compatibility with Android `minSdk = 24`).
     */
    fun parseIsoTimestampMillis(raw: String): Long {
        val cleaned = raw.trim()
        if (cleaned.isEmpty()) return 0L
        return runCatching {
            val normalized = cleaned
                .replace(Regex("\\.\\d+(?=Z|[+-]\\d{2}:?\\d{2}$)"), "")
                .replace(Regex("([+-]\\d{2}):(\\d{2})$"), "$1$2")
            val pattern = if (normalized.endsWith("Z")) {
                "yyyy-MM-dd'T'HH:mm:ss'Z'"
            } else {
                "yyyy-MM-dd'T'HH:mm:ssZ"
            }
            java.text.SimpleDateFormat(pattern, Locale.US).apply {
                timeZone = java.util.TimeZone.getTimeZone("UTC")
            }.parse(normalized)?.time ?: 0L
        }.getOrDefault(0L)
    }
}
