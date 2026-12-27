package com.mumbo.feature.channels

/**
 * Resolution kind for the dynamic Copy action in a message bubble's unified menu.
 */
enum class MessageCopyActionKind {
    /** No copy action (deleted tombstone or empty raw message body). */
    NONE,

    /** Copy the full raw message body (`"Copy"` / `"复制"`). */
    COPY_MESSAGE,

    /** Copy only the active non-empty selection inside the bubble (`"Copy Selected Text"` / `"复制所选文本"`). */
    COPY_SELECTED_TEXT,
}

/**
 * Resolved Copy menu action label and payload for a message bubble.
 */
data class MessageCopyAction(
    val kind: MessageCopyActionKind,
    val label: String,
    val text: String,
)

/**
 * Pure, Android-framework-free policy resolving dynamic `Copy` vs `Copy Selected Text`
 * semantics and secondary pointer menu gating, aligned with the Apple benchmark
 * (`docs/ui-reference/message-actions/README.md` §3.1).
 */
object MessageCopyActionPolicy {
    fun copyMessageLabel(isChinese: Boolean): String =
        if (isChinese) "复制" else "Copy"

    fun copySelectedTextLabel(isChinese: Boolean): String =
        if (isChinese) "复制所选文本" else "Copy Selected Text"

    /**
     * Resolves whether a bubble menu shows `Copy Selected Text`, `Copy`, or no copy action.
     *
     * - Returns [MessageCopyActionKind.NONE] when [deletedAt] is non-blank or [body] is empty.
     * - Returns [MessageCopyActionKind.COPY_SELECTED_TEXT] with [selectedText] verbatim when
     *   [selectedText] is non-null and non-empty.
     * - Otherwise returns [MessageCopyActionKind.COPY_MESSAGE] with exact raw [body]
     *   (preserving leading/trailing whitespace and emoji spacing).
     */
    fun resolve(
        body: String,
        deletedAt: String?,
        selectedText: String?,
        isChinese: Boolean,
    ): MessageCopyAction {
        if (!deletedAt.isNullOrBlank() || body.isEmpty()) {
            return MessageCopyAction(
                kind = MessageCopyActionKind.NONE,
                label = "",
                text = "",
            )
        }
        if (!selectedText.isNullOrEmpty()) {
            return MessageCopyAction(
                kind = MessageCopyActionKind.COPY_SELECTED_TEXT,
                label = copySelectedTextLabel(isChinese),
                text = selectedText,
            )
        }
        return MessageCopyAction(
            kind = MessageCopyActionKind.COPY_MESSAGE,
            label = copyMessageLabel(isChinese),
            text = body,
        )
    }

    /**
     * Gating helper for tablet/desktop secondary mouse or trackpad presses on a message bubble.
     */
    fun shouldOpenUnifiedMenuOnSecondaryPress(
        isSecondaryPressed: Boolean,
        isDeleted: Boolean,
        isSystem: Boolean,
        hasCopyOrOtherAction: Boolean,
    ): Boolean = isSecondaryPressed && !isDeleted && !isSystem && hasCopyOrOtherAction
}
