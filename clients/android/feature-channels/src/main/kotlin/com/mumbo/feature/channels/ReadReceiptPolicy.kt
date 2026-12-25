package com.mumbo.feature.channels

import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.core.network.PeerReadReceipt
import com.mumbo.core.network.ReadCursorDto
import com.mumbo.core.network.ReadCursorUpdatedPayload
import java.util.Locale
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
 * Pure Kotlin read-receipt, unread-badge, DM privacy isolation, composer, and gesture-lock
 * helpers aligned with `docs/ui-reference/imessage-chat-v2/README.md` and `protocol/openapi.yaml`.
 *
 * Kept strictly free of Android framework classes so JVM unit tests run fast and offline.
 */
object ReadReceiptPolicy {
    const val MAX_UNREAD_BADGE_DISPLAY: Int = 99
    const val READ_CURSOR_DEBOUNCE_MS: Long = 350L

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
                // Prefer authoritative server record (positive seq / SENT state / non-empty id).
                val merged = if (candidate.seq > 0L || prev.seq <= 0L) {
                    candidate.copy(
                        isLocal = prev.isLocal || candidate.isLocal,
                        clientMsgId = candidate.clientMsgId.ifBlank { prev.clientMsgId },
                        timestampEpochMs = if (candidate.timestampEpochMs > 0L) candidate.timestampEpochMs else prev.timestampEpochMs,
                        timestampLabel = candidate.timestampLabel.ifBlank { prev.timestampLabel },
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
