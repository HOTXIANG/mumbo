package com.mumbo.feature.channels

import com.mumbo.core.network.MessageReactionsUpdatedPayload
import com.mumbo.core.network.ReactionSummary

/**
 * Multi-image layout toggle action surfaced in the unified photo long-press menu.
 */
enum class PhotoLayoutToggleAction {
    SHOW_AS_GRID,
    SHOW_AS_STACK,
}

/**
 * Pure, unit-testable inventory of actions rendered by `IMessagePhotoStack`'s unified
 * long-press menu across single images, stacked photo decks, photo grid tiles, captioned
 * images, and expired images.
 *
 * Faithfully replicates Apple's `IMessagePhotoContextMenuItems` contract from
 * `docs/ui-reference/ui-motion-and-chat-polish/README.md` §3.2.
 */
data class UnifiedPhotoContextMenuState(
    val showsCopyImage: Boolean,
    val showsOpenInQuickLook: Boolean,
    val layoutToggle: PhotoLayoutToggleAction?,
    val showsLivePhotoAction: Boolean,
    val copyTextAction: MessageCopyAction,
    val quickReactionEmojis: List<String>,
    val showsMoreEmoji: Boolean,
    val showsReply: Boolean,
    val showsEdit: Boolean,
    val showsReadBy: Boolean,
    val showsDelete: Boolean,
) {
    val hasImageActions: Boolean
        get() = showsCopyImage || showsOpenInQuickLook || layoutToggle != null || showsLivePhotoAction

    val hasMessageActions: Boolean
        get() = copyTextAction.kind != MessageCopyActionKind.NONE ||
            quickReactionEmojis.isNotEmpty() ||
            showsMoreEmoji ||
            showsReply ||
            showsEdit ||
            showsReadBy ||
            showsDelete

    val hasAnyAction: Boolean
        get() = hasImageActions || hasMessageActions
}

/**
 * Pure, Android-framework-free policies for message reactions, quoted replies, deletions,
 * tombstones, and unified image-message context menu composition.
 */
object MessageActionPolicy {
    /** Canonical 6 quick reaction emojis matching Apple `MumboReactionPolicy.quickEmojis`. */
    val QUICK_REACTION_EMOJIS: List<String> = listOf("👍", "❤️", "😂", "🎉", "😮", "😢")

    /** Extended emoji picker catalog for `More Emoji…` without introducing external dependencies. */
    val EXTENDED_PICKER_EMOJIS: List<String> = listOf(
        "👍", "❤️", "😂", "🎉", "😮", "😢",
        "🔥", "👏", "🙌", "💯", "🙏", "😍",
        "🤔", "👀", "🚀", "✨", "🥳", "😎",
        "😭", "😡", "🤯", "🤝", "👌", "💪",
        "🫡", "🫶", "🤩", "😅", "😇", "💀",
    )

    const val MAX_DISTINCT_REACTIONS: Int = 20
    const val MAX_EMOJI_UTF8_BYTES: Int = 64
    const val REPLY_HIGHLIGHT_DURATION_MS: Long = 1_500L

    fun deletedTombstoneLabel(isChinese: Boolean): String =
        if (isChinese) "此消息已删除" else "This message was deleted"

    fun originalMessageDeletedLabel(isChinese: Boolean): String =
        if (isChinese) "原消息已删除" else "Original message was deleted"

    fun originalMessageUnavailableLabel(isChinese: Boolean): String =
        if (isChinese) "原消息不可用" else "Original message unavailable"

    fun canReactToMessage(message: ChannelChatMessage): Boolean =
        !message.isSystem &&
            message.deliveryState == MessageDeliveryState.SENT &&
            message.deletedAt.isNullOrBlank() &&
            message.id.isNotBlank()

    fun canReplyToMessage(message: ChannelChatMessage): Boolean =
        canReactToMessage(message)

    /**
     * Author may delete own messages (channel & DM); moderators with `manage_messages`
     * may delete others' channel messages (**never** DMs).
     */
    fun canDeleteMessage(
        message: ChannelChatMessage,
        localIdentity: String?,
        canManageChannelMessages: Boolean = false,
        isDirectChat: Boolean = false,
    ): Boolean {
        if (!canReactToMessage(message)) return false
        val cleanLocal = localIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        if (message.senderId.trim() == cleanLocal) return true
        return !isDirectChat && canManageChannelMessages
    }

    /**
     * Validates user-entered custom emoji input for `More Emoji…`:
     * non-blank, `<= 64` UTF-8 bytes, no whitespace/control chars, and not plain ASCII text.
     */
    fun isValidEmojiCandidate(raw: String): Boolean {
        val clean = raw.trim()
        if (clean.isEmpty()) return false
        if (clean.toByteArray(Charsets.UTF_8).size > MAX_EMOJI_UTF8_BYTES) return false
        if (clean.any { it.isWhitespace() || it.isISOControl() }) return false
        // Reject plain ASCII alphanumeric words while allowing keycap sequences (containing U+20E3)
        // and non-ASCII Unicode emoji grapheme clusters.
        val hasNonAscii = clean.any { it.code > 0x7F }
        return hasNonAscii
    }

    /**
     * Optimistically toggles [emoji] in [reactions], returning the updated list and whether the
     * toggle added (`true`) or removed (`false`) the local user's reaction.
     */
    fun applyOptimisticReactionToggle(
        reactions: List<ReactionSummary>,
        emoji: String,
    ): Pair<List<ReactionSummary>, Boolean> {
        val cleanEmoji = emoji.trim()
        if (cleanEmoji.isEmpty()) return reactions to false
        val existingIdx = reactions.indexOfFirst { it.emoji == cleanEmoji }
        if (existingIdx >= 0) {
            val current = reactions[existingIdx]
            return if (current.reactedByMe) {
                val nextCount = current.count - 1
                val updated = reactions.toMutableList()
                if (nextCount <= 0) {
                    updated.removeAt(existingIdx)
                } else {
                    updated[existingIdx] = current.copy(count = nextCount, reactedByMe = false)
                }
                updated to false
            } else {
                val updated = reactions.toMutableList()
                updated[existingIdx] = current.copy(count = current.count + 1, reactedByMe = true)
                updated to true
            }
        }
        if (reactions.size >= MAX_DISTINCT_REACTIONS) {
            return reactions to false
        }
        return (reactions + ReactionSummary(emoji = cleanEmoji, count = 1, reactedByMe = true)) to true
    }

    /**
     * Applies an authoritative `message_reactions_updated` SSE payload in place while preserving
     * the viewer's own `reactedByMe` state whenever another user (`actor != localIdentity`) reacted.
     */
    fun applyReactionUpdatedEvent(
        reactions: List<ReactionSummary>,
        payload: MessageReactionsUpdatedPayload,
        localIdentity: String?,
    ): List<ReactionSummary> {
        val cleanEmoji = payload.emoji.trim()
        if (cleanEmoji.isEmpty()) return reactions
        val isSelfActor = !localIdentity.isNullOrBlank() &&
            payload.actor.trim() == localIdentity.trim()
        val existingIdx = reactions.indexOfFirst { it.emoji == cleanEmoji }
        if (payload.count <= 0) {
            if (existingIdx < 0) return reactions
            return reactions.filterIndexed { index, _ -> index != existingIdx }
        }
        val nextReactedByMe = if (isSelfActor) {
            payload.action == "added"
        } else {
            reactions.getOrNull(existingIdx)?.reactedByMe ?: false
        }
        val updated = reactions.toMutableList()
        if (existingIdx >= 0) {
            updated[existingIdx] = ReactionSummary(
                emoji = cleanEmoji,
                count = payload.count,
                reactedByMe = nextReactedByMe,
            )
        } else {
            updated.add(
                ReactionSummary(
                    emoji = cleanEmoji,
                    count = payload.count,
                    reactedByMe = nextReactedByMe,
                ),
            )
        }
        return updated
    }

    /**
     * Fail-closed symmetric peer resolution for DM `message_reactions_updated` SSE events:
     * resolves the peer relative to `actor` and returns `null` for unrelated third-party events.
     */
    fun resolveDirectReactionPeerIdentity(
        payload: MessageReactionsUpdatedPayload,
        localIdentity: String?,
    ): String? {
        if (payload.scope != "direct") return null
        val self = localIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val actor = payload.actor.trim().takeIf { it.isNotEmpty() } ?: return null
        val peer = payload.peerIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        return when {
            actor == self && peer != self -> peer
            peer == self && actor != self -> actor
            else -> null
        }
    }

    /**
     * Single-line preview for a quoted reply card or composer reply banner.
     */
    fun formatReplyPreview(
        target: ChannelChatMessage?,
        isChinese: Boolean,
    ): String {
        if (target == null) return originalMessageUnavailableLabel(isChinese)
        if (!target.deletedAt.isNullOrBlank()) return originalMessageDeletedLabel(isChinese)
        val trimmed = target.body.replace('\n', ' ').replace('\r', ' ').trim()
        if (trimmed.isNotEmpty()) return trimmed
        if (target.attachmentIds.isNotEmpty()) {
            return if (isChinese) {
                if (target.attachmentIds.size == 1) "[图片]" else "[${target.attachmentIds.size} 张图片]"
            } else {
                if (target.attachmentIds.size == 1) "[Image]" else "[${target.attachmentIds.size} images]"
            }
        }
        return originalMessageUnavailableLabel(isChinese)
    }

    /**
     * Resolves the exact unified menu actions shown when long-pressing a single image,
     * stacked photo deck, or grid tile.
     *
     * Rules (matching Apple `#1058` / `#1059` contract):
     * - Empty/blank body omits `Copy Text` while retaining `Copy Image` (when not expired).
     * - Captioned image includes both `Copy` and `Copy Image`.
     * - Expired image omits `Copy Image`, `Open in Quick Look`, and Live Photo playback
     *   while retaining message-level actions (Quick Reactions, `More Emoji…`, `Reply`,
     *   `Read by…`, `Delete`).
     */
    fun resolvePhotoContextMenuState(
        isExpired: Boolean,
        canOpenQuickLook: Boolean,
        layoutToggle: PhotoLayoutToggleAction?,
        showLivePhotoAction: Boolean,
        messageBody: String,
        deletedAt: String?,
        canReact: Boolean,
        canOpenMoreEmoji: Boolean,
        canReply: Boolean,
        canEdit: Boolean,
        canInspectReaders: Boolean,
        canDelete: Boolean,
        isChinese: Boolean,
    ): UnifiedPhotoContextMenuState {
        val isDeleted = !deletedAt.isNullOrBlank()
        val copyText = MessageCopyActionPolicy.resolve(
            body = messageBody,
            deletedAt = deletedAt,
            selectedText = null,
            isChinese = isChinese,
        )
        val allowMessageActions = !isDeleted
        return UnifiedPhotoContextMenuState(
            showsCopyImage = !isExpired,
            showsOpenInQuickLook = !isExpired && canOpenQuickLook,
            layoutToggle = layoutToggle,
            showsLivePhotoAction = !isExpired && showLivePhotoAction,
            copyTextAction = copyText,
            quickReactionEmojis = if (allowMessageActions && canReact) QUICK_REACTION_EMOJIS else emptyList(),
            showsMoreEmoji = allowMessageActions && canReact && canOpenMoreEmoji,
            showsReply = allowMessageActions && canReply,
            showsEdit = allowMessageActions && canEdit,
            showsReadBy = allowMessageActions && canInspectReaders,
            showsDelete = allowMessageActions && canDelete,
        )
    }
}
