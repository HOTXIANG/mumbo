package com.mumbo.feature.channels

import androidx.compose.runtime.Immutable
import com.mumbo.core.network.DirectConversation
import com.mumbo.core.network.MessageDto
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import java.util.Locale

/**
 * Active `@` mention token located immediately before the composer caret (UTF-16 offsets).
 */
@Immutable
data class ActiveMentionQuery(
    val query: String,
    val startIndex: Int,
    val endIndex: Int,
)

/**
 * Unified autocomplete candidate row for `@user` / `@all` mentions.
 */
@Immutable
data class MentionCandidate(
    val identity: String,
    val displayName: String,
    val alias: String? = null,
    val isAll: Boolean = false,
    val isInActiveChannel: Boolean = false,
    val isOnline: Boolean = false,
    val isRecentSender: Boolean = false,
    val isIgnored: Boolean = false,
    val hasAvatar: Boolean? = null,
    val avatarEtag: String? = null,
) {
    companion object {
        const val ALL_IDENTITY: String = "all"

        fun everyone(isChinese: Boolean = false): MentionCandidate = MentionCandidate(
            identity = ALL_IDENTITY,
            displayName = if (isChinese) "所有人" else "all",
            isAll = true,
            isInActiveChannel = true,
            isOnline = true,
        )
    }
}

/**
 * Exact-reconstruction mention segment emitted by [MentionsAndDmPolicy.tokenizeMessageMentions].
 */
sealed class MentionToken {
    abstract val raw: String

    data class PlainText(override val raw: String) : MentionToken()
    data class MentionAll(override val raw: String) : MentionToken()
    data class MentionUser(
        override val raw: String,
        val identity: String,
        val label: String,
    ) : MentionToken()
}

/**
 * Searchable entry inside the `+ New Direct Message` picker.
 */
@Immutable
data class DirectPickerPerson(
    val identity: String,
    val displayName: String,
    val isOnline: Boolean,
    val isIgnored: Boolean,
    val hasAvatar: Boolean? = null,
    val avatarEtag: String? = null,
)

/**
 * Hardware-keyboard key normalized for composer quick-edit precedence decisions.
 */
enum class ComposerQuickEditKey {
    DIRECTION_UP,
    DIRECTION_DOWN,
    ESCAPE,
    OTHER,
}

/**
 * Deterministic action returned by [MentionsAndDmPolicy.resolveComposerQuickEditKeyAction].
 */
enum class ComposerQuickEditKeyAction {
    PASS_THROUGH,
    MENTION_POPOVER_UP,
    MENTION_POPOVER_DOWN,
    MENTION_POPOVER_DISMISS,
    START_QUICK_EDIT,
    CANCEL_EDIT_KEEP_FOCUS,
}

/**
 * Pure Kotlin `@user`/`@all` mention parsing, ranking, tokenization, DM authorization,
 * preview formatting, and inbox sorting policy aligned with:
 * - `docs/ui-reference/mentions-and-direct-messages/README.md` (`#570`, `#572`)
 * - `protocol/openapi.yaml` (`#568`, `#569`)
 *
 * Strictly zero Android framework imports so JVM unit tests execute fast and offline.
 */
object MentionsAndDmPolicy {
    const val MAX_MENTION_IDENTITIES: Int = 50
    const val MAX_MENTION_IDENTITY_LENGTH: Int = 128
    const val MAX_DM_PREVIEW_CODE_POINTS: Int = 120
    const val IMAGE_PREVIEW_PLACEHOLDER: String = "[Image]"
    const val GENERIC_DM_SEND_ERROR: String = "Direct message could not be sent."
    const val ACCOUNT_REQUIRED_DM_ERROR: String =
        com.mumbo.core.network.AccountAuthCopy.DIRECT_MESSAGES_REQUIRE_ACCOUNT
    const val SIGN_IN_REQUIRED_REASON: String =
        com.mumbo.core.network.AccountAuthCopy.DIRECT_MESSAGE_FAILURE_REASON_SIGN_IN_REQUIRED

    private val ALL_ALIASES_LOWER: Set<String> = setOf("all", "所有人")

    /**
     * Returns whether an incoming SSE event may advance the public `Last-Event-ID` cursor.
     * Ephemeral private events (`direct_message_created`, `read_cursor_updated` with
     * `scope == "direct"`) strictly return `false`.
     */
    fun shouldAdvancePublicEventId(
        eventType: String,
        readCursorScope: String? = null,
        frameId: String? = null,
        eventId: Long = 0L,
    ): Boolean {
        if (eventType == PublicEvent.TYPE_DIRECT_MESSAGE_CREATED) return false
        if (eventType == PublicEvent.TYPE_DIRECT_MESSAGE_UPDATED) return false
        if (eventType == PublicEvent.TYPE_DIRECT_MESSAGE_EDITED) return false
        if (eventType == PublicEvent.TYPE_DIRECT_MESSAGE_DELETED) return false
        if (eventType == PublicEvent.TYPE_TYPING_UPDATED) return false
        if (eventType == PublicEvent.TYPE_READ_CURSOR_UPDATED && readCursorScope == "direct") {
            return false
        }
        if (eventType == PublicEvent.TYPE_MESSAGE_REACTIONS_UPDATED && readCursorScope == "direct") {
            return false
        }
        val cleanFrame = frameId?.trim()
        if (!cleanFrame.isNullOrEmpty() && cleanFrame != "0") {
            return true
        }
        return eventId > 0L
    }

    /**
     * Fail-closed bidirectional participant guard for `direct_message_created` SSE events.
     * Drops any event unless `scope == "direct"`, both participants are non-blank and distinct,
     * and [localIdentity] matches either `sender_identity` or `recipient_identity`.
     */
    fun isAuthorizedDirectMessageEvent(
        message: MessageDto,
        localIdentity: String?,
    ): Boolean {
        if (message.scope != "direct") return false
        val local = localIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        val sender = message.senderIdentity.trim().takeIf { it.isNotEmpty() } ?: return false
        val recipient = message.recipientIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        if (sender == recipient) return false
        return local == sender || local == recipient
    }

    /**
     * Returns the peer identity for an authorized direct message, or `null` when unauthorized.
     */
    fun resolveDirectPeerIdentity(
        message: MessageDto,
        localIdentity: String?,
    ): String? {
        if (message.scope != "direct") return null
        val local = localIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val sender = message.senderIdentity.trim().takeIf { it.isNotEmpty() } ?: return null
        val recipient = message.recipientIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        if (sender == recipient) return null
        if (local != sender && local != recipient) return null
        return if (sender == local) recipient else sender
    }

    /**
     * Returns `true` when `@` at [atIndex] is positioned at a valid mention trigger boundary.
     * - Allows start-of-string, whitespace/newline, ASCII/CJK opening punctuation, or CJK letters
     *   (e.g., `"你好@小明"`).
     * - Strictly rejects email-like prefixes (`alice@example.com`, `foo.bar@baz`, `user_1@host`)
     *   where `@` is preceded by ASCII letter/digit, `.`, `_`, `%`, or `+`.
     */
    fun isValidMentionTriggerBoundary(text: String, atIndex: Int): Boolean {
        if (atIndex < 0 || atIndex >= text.length || text[atIndex] != '@') return false
        if (atIndex == 0) return true
        val prevCodePoint = text.codePointBefore(atIndex)
        if (prevCodePoint <= 0x7F) {
            val ch = prevCodePoint.toChar()
            if (ch.isLetterOrDigit() || ch == '.' || ch == '_' || ch == '%' || ch == '+') {
                return false
            }
            return true
        }
        // Non-ASCII: whitespace, punctuation, symbols, and CJK ideographs/kana/hangul are valid boundaries.
        return Character.isWhitespace(prevCodePoint) ||
            isCjkCodePoint(prevCodePoint) ||
            isPunctuationOrSymbol(prevCodePoint)
    }

    /**
     * Scans backward from UTF-16 [cursorIndex] in [text] for an active `@query` mention token.
     * Safely handles surrogate pairs / emoji and CJK characters without splitting mid-code-point.
     */
    fun extractActiveMentionQuery(text: String, cursorIndex: Int): ActiveMentionQuery? {
        if (text.isEmpty()) return null
        val safeCursor = cursorIndex.coerceIn(0, text.length)
        if (safeCursor == 0) return null
        // Snap away from low surrogate if caller passed a mid-pair index.
        val endIndex = if (
            safeCursor < text.length &&
            Character.isLowSurrogate(text[safeCursor]) &&
            Character.isHighSurrogate(text[safeCursor - 1])
        ) {
            safeCursor - 1
        } else {
            safeCursor
        }
        if (endIndex <= 0) return null

        var i = endIndex
        while (i > 0) {
            val cp = text.codePointBefore(i)
            val charCount = Character.charCount(cp)
            val cpStart = i - charCount
            if (cp == '@'.code) {
                return if (isValidMentionTriggerBoundary(text, cpStart)) {
                    val query = text.substring(i, endIndex)
                    ActiveMentionQuery(
                        query = query,
                        startIndex = cpStart,
                        endIndex = endIndex,
                    )
                } else {
                    null
                }
            }
            if (Character.isWhitespace(cp) || cp == '\n'.code || cp == '\r'.code) {
                return null
            }
            // Stop scanning past punctuation commonly delimiting mentions.
            if (cp == ','.code || cp == ';'.code || cp == ':'.code || cp == '('.code || cp == ')'.code ||
                cp == '['.code || cp == ']'.code || cp == '{'.code || cp == '}'.code || cp == '<'.code ||
                cp == '>'.code || cp == '"'.code || cp == '\''.code || cp == '!'.code || cp == '?'.code
            ) {
                return null
            }
            i = cpStart
        }
        return null
    }

    /**
     * Replaces [activeQuery] in [text] with `@<identity> ` (or `@all `) and returns the updated
     * text alongside its new UTF-16 caret position.
     */
    fun replaceActiveMentionQuery(
        text: String,
        activeQuery: ActiveMentionQuery,
        candidate: MentionCandidate,
    ): Pair<String, Int> {
        val safeStart = activeQuery.startIndex.coerceIn(0, text.length)
        val safeEnd = activeQuery.endIndex.coerceIn(safeStart, text.length)
        val token = if (candidate.isAll) "@all " else "@${candidate.identity.trim()} "
        val replaced = buildString(text.length + token.length) {
            append(text, 0, safeStart)
            append(token)
            append(text, safeEnd, text.length)
        }
        return replaced to (safeStart + token.length)
    }

    /**
     * Filters and ranks `@` autocomplete candidates per Apple `#570` rules:
     * 1. `@all` / `@所有人` pinned first in channels (strictly hidden when `includeAll == false`).
     * 2. Self identity strictly excluded.
     * 3. Active channel participants -> online users -> recent history senders.
     * 4. Prefix matches before substring matches against `displayName`, `alias`, and `identity`.
     */
    fun filterMentionCandidates(
        candidates: List<MentionCandidate>,
        query: String,
        includeAll: Boolean,
        selfIdentity: String?,
        limit: Int = 20,
        isChineseLocale: Boolean = ReadReceiptPolicy.isChineseLocale(),
    ): List<MentionCandidate> {
        val safeLimit = limit.coerceAtLeast(1)
        val self = selfIdentity?.trim().orEmpty()
        val normalizedQuery = query.trim().lowercase(Locale.ROOT)
        val results = mutableListOf<MentionCandidate>()

        if (includeAll && matchesAllQuery(normalizedQuery)) {
            results.add(MentionCandidate.everyone(isChinese = isChineseLocale))
        }

        val seenIdentities = HashSet<String>()
        data class RankedCandidate(
            val candidate: MentionCandidate,
            val tier: Int,
            val matchQuality: Int,
            val sortName: String,
        )

        val ranked = mutableListOf<RankedCandidate>()
        for (candidate in candidates) {
            if (candidate.isAll) continue
            val id = candidate.identity.trim()
            if (id.isEmpty()) continue
            if (self.isNotEmpty() && id == self) continue
            if (!seenIdentities.add(id)) continue

            val matchQuality = matchQuality(candidate, normalizedQuery) ?: continue
            val tier = when {
                candidate.isInActiveChannel -> 0
                candidate.isOnline -> 1
                candidate.isRecentSender -> 2
                else -> 3
            }
            ranked.add(
                RankedCandidate(
                    candidate = candidate.copy(identity = id),
                    tier = tier,
                    matchQuality = matchQuality,
                    sortName = (candidate.alias?.trim()?.takeIf { it.isNotEmpty() } ?: candidate.displayName)
                        .lowercase(Locale.ROOT),
                ),
            )
        }

        ranked.sortWith(
            compareBy<RankedCandidate>(
                { it.tier },
                { it.matchQuality },
                { it.sortName },
                { it.candidate.identity },
            ),
        )

        for (entry in ranked) {
            if (results.size >= safeLimit) break
            results.add(entry.candidate)
        }
        return results
    }

    /**
     * Validates structured mentions against the submitted [body] to prevent phantom mentions.
     * - Coerces `mention_all` to `false` unconditionally when [isDirectMessage] is `true`.
     * - Retains only identities whose `@<identity>` token appears at a valid boundary in [body].
     */
    fun extractSubmittedMentions(
        body: String,
        selectedIdentities: Collection<String> = emptyList(),
        isDirectMessage: Boolean = false,
    ): Pair<List<String>, Boolean> {
        val cleaned = mutableListOf<String>()
        val seen = HashSet<String>()
        for (raw in selectedIdentities) {
            val id = sanitizeMentionIdentity(raw) ?: continue
            if (id.lowercase(Locale.ROOT) in ALL_ALIASES_LOWER) continue
            if (!containsBoundaryMention(body, id)) continue
            if (seen.add(id)) {
                cleaned.add(id)
                if (cleaned.size >= MAX_MENTION_IDENTITIES) break
            }
        }
        val mentionAll = if (isDirectMessage) {
            false
        } else {
            containsBoundaryMention(body, "all") || containsBoundaryMention(body, "所有人")
        }
        return cleaned to mentionAll
    }

    /**
     * Sanitizes a single mention identity matching server OpenAPI rules (trimmed, non-empty,
     * no control characters, `<= 128` chars).
     */
    fun sanitizeMentionIdentity(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || trimmed.length > MAX_MENTION_IDENTITY_LENGTH) return null
        if (trimmed.any { it.code < 0x20 || it.code == 0x7F }) return null
        return trimmed
    }

    /**
     * Tokenizes [body] into plain text and structured mention chips while guaranteeing the exact
     * reconstruction invariant: `tokens.joinToString("") { it.raw } == body`.
     *
     * - Uses longest-prefix matching across [mentionIdentities].
     * - Gates `@all` / `@所有人` strictly on [mentionAll].
     * - Strictly rejects email addresses (`alice@example.com`).
     */
    fun tokenizeMessageMentions(
        body: String,
        mentionIdentities: List<String>,
        mentionAll: Boolean,
        displayNameLookup: (String) -> String? = { null },
    ): List<MentionToken> {
        if (body.isEmpty()) return emptyList()
        val sortedIdentities = mentionIdentities
            .mapNotNull { sanitizeMentionIdentity(it) }
            .distinct()
            .sortedByDescending { it.length }

        if (!mentionAll && sortedIdentities.isEmpty()) {
            return listOf(MentionToken.PlainText(body))
        }

        val tokens = mutableListOf<MentionToken>()
        var plainStart = 0
        var i = 0
        while (i < body.length) {
            if (body[i] == '@' && isValidMentionTriggerBoundary(body, i)) {
                val afterAt = i + 1
                var matched: MentionToken? = null

                if (mentionAll) {
                    val allToken = when {
                        matchesCaseInsensitiveAt(body, afterAt, "all") &&
                            isValidMentionEndBoundary(body, afterAt + 3) -> body.substring(i, afterAt + 3)
                        body.startsWith("所有人", startIndex = afterAt) &&
                            isValidMentionEndBoundary(body, afterAt + 3) -> body.substring(i, afterAt + 3)
                        else -> null
                    }
                    if (allToken != null) {
                        matched = MentionToken.MentionAll(raw = allToken)
                    }
                }

                if (matched == null) {
                    for (identity in sortedIdentities) {
                        val end = afterAt + identity.length
                        if (end <= body.length &&
                            body.regionMatches(afterAt, identity, 0, identity.length, ignoreCase = false) &&
                            isValidMentionEndBoundary(body, end)
                        ) {
                            val raw = body.substring(i, end)
                            val resolvedLabel = displayNameLookup(identity)?.trim()?.takeIf { it.isNotEmpty() }
                            matched = MentionToken.MentionUser(
                                raw = raw,
                                identity = identity,
                                label = resolvedLabel ?: identity,
                            )
                            break
                        }
                    }
                }

                if (matched != null) {
                    if (i > plainStart) {
                        tokens.add(MentionToken.PlainText(body.substring(plainStart, i)))
                    }
                    tokens.add(matched)
                    i += matched.raw.length
                    plainStart = i
                    continue
                }
            }
            i += Character.charCount(body.codePointAt(i))
        }

        if (plainStart < body.length) {
            tokens.add(MentionToken.PlainText(body.substring(plainStart)))
        }
        return tokens
    }

    /**
     * Returns whether [message] mentions [localIdentity] (or `@all` on non-DM channel messages).
     * Excludes system messages, self-sent messages, and ignored senders.
     */
    fun isMessageMentioningUser(
        message: ChannelChatMessage,
        localIdentity: String?,
        ignoredIdentities: Set<String> = emptySet(),
        isDirectMessage: Boolean = false,
    ): Boolean {
        if (message.isSystem || message.isLocal) return false
        val self = localIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        val sender = message.senderId.trim()
        if (sender == self) return false
        if (sender in ignoredIdentities) return false
        if (!isDirectMessage && message.mentionAll) return true
        return message.mentionIdentities.any { it.trim() == self }
    }

    /**
     * Returns `"@"` when a channel has one or more unread mentions, otherwise `null`.
     */
    fun formatMentionBadge(count: Int): String? = if (count > 0) "@" else null

    /**
     * Collapses whitespace and truncates a DM preview safely to 120 Unicode code points,
     * falling back to `"[Image]"` for attachment-only messages.
     */
    fun formatDirectMessagePreview(body: String, attachmentCount: Int): String {
        val collapsed = body.replace(Regex("\\s+"), " ").trim()
        if (collapsed.isEmpty()) {
            return if (attachmentCount > 0) IMAGE_PREVIEW_PLACEHOLDER else ""
        }
        val codePoints = collapsed.codePointCount(0, collapsed.length)
        if (codePoints <= MAX_DM_PREVIEW_CODE_POINTS) return collapsed
        val endOffset = collapsed.offsetByCodePoints(0, MAX_DM_PREVIEW_CODE_POINTS)
        return collapsed.substring(0, endOffset)
    }

    /**
     * Sorts DM inbox conversations by `last_message_at` DESC, then `peer_identity` ASC.
     */
    fun sortDirectConversations(conversations: List<DirectConversation>): List<DirectConversation> =
        conversations.sortedWith(
            Comparator { lhs, rhs ->
                val lMs = ReadReceiptPolicy.parseIsoTimestampMillis(lhs.lastMessageAt)
                val rMs = ReadReceiptPolicy.parseIsoTimestampMillis(rhs.lastMessageAt)
                if (lMs > 0L && rMs > 0L && lMs != rMs) {
                    return@Comparator rMs.compareTo(lMs)
                }
                if ((lMs > 0L) != (rMs > 0L)) {
                    return@Comparator if (lMs > 0L) -1 else 1
                }
                if (lhs.lastMessageAt != rhs.lastMessageAt) {
                    return@Comparator rhs.lastMessageAt.compareTo(lhs.lastMessageAt)
                }
                lhs.peerIdentity.compareTo(rhs.peerIdentity)
            },
        )

    /**
     * Formats an ISO-8601 UTC timestamp as a concise relative age (`"now"`, `"2m"`, `"1h"`, `"3d"`).
     * Returns `""` when missing or unparseable.
     */
    fun formatRelativeTime(
        isoTimestamp: String?,
        nowEpochMs: Long = System.currentTimeMillis(),
        isChineseLocale: Boolean = ReadReceiptPolicy.isChineseLocale(),
    ): String {
        val cleaned = isoTimestamp?.trim()?.takeIf { it.isNotEmpty() } ?: return ""
        val epochMs = ReadReceiptPolicy.parseIsoTimestampMillis(cleaned)
        if (epochMs <= 0L) return ""
        val diffSeconds = ((nowEpochMs - epochMs) / 1000L).coerceAtLeast(0L)
        return when {
            diffSeconds < 60L -> if (isChineseLocale) "刚刚" else "now"
            diffSeconds < 3_600L -> {
                val mins = diffSeconds / 60L
                if (isChineseLocale) "${mins}分钟前" else "${mins}m"
            }
            diffSeconds < 86_400L -> {
                val hours = diffSeconds / 3_600L
                if (isChineseLocale) "${hours}小时前" else "${hours}h"
            }
            else -> {
                val days = diffSeconds / 86_400L
                if (isChineseLocale) "${days}天前" else "${days}d"
            }
        }
    }

    /**
     * Builds the searchable `+ New Direct Message` picker list:
     * excludes self, flags ignored users, ranks online users first then alphabetical.
     */
    fun filterDirectPickerPeople(
        participants: List<PresenceParticipant>,
        existingConversations: List<DirectConversation>,
        query: String,
        selfIdentity: String?,
        ignoredIdentities: Set<String> = emptySet(),
    ): List<DirectPickerPerson> {
        val self = selfIdentity?.trim().orEmpty()
        val normalizedQuery = query.trim().lowercase(Locale.ROOT)
        val byIdentity = LinkedHashMap<String, DirectPickerPerson>()

        for (p in participants) {
            val id = p.identity.trim()
            if (id.isEmpty() || (self.isNotEmpty() && id == self)) continue
            val existing = byIdentity[id]
            val name = p.displayName.trim().ifEmpty { existing?.displayName ?: id }
            byIdentity[id] = DirectPickerPerson(
                identity = id,
                displayName = name,
                isOnline = true,
                isIgnored = id in ignoredIdentities,
                hasAvatar = existing?.hasAvatar,
                avatarEtag = existing?.avatarEtag,
            )
        }

        for (conv in existingConversations) {
            val id = conv.peerIdentity.trim()
            if (id.isEmpty() || (self.isNotEmpty() && id == self)) continue
            val existing = byIdentity[id]
            if (existing == null) {
                byIdentity[id] = DirectPickerPerson(
                    identity = id,
                    displayName = conv.peerDisplayName?.trim()?.takeIf { it.isNotEmpty() } ?: id,
                    isOnline = false,
                    isIgnored = id in ignoredIdentities,
                    hasAvatar = conv.peerHasAvatar,
                    avatarEtag = conv.peerAvatarEtag,
                )
            } else {
                byIdentity[id] = existing.copy(
                    hasAvatar = existing.hasAvatar ?: conv.peerHasAvatar,
                    avatarEtag = existing.avatarEtag ?: conv.peerAvatarEtag,
                )
            }
        }

        return byIdentity.values
            .filter { person ->
                if (normalizedQuery.isEmpty()) {
                    true
                } else {
                    person.displayName.lowercase(Locale.ROOT).contains(normalizedQuery) ||
                        person.identity.lowercase(Locale.ROOT).contains(normalizedQuery)
                }
            }
            .sortedWith(
                compareBy<DirectPickerPerson>(
                    { if (it.isOnline) 0 else 1 },
                    { it.displayName.lowercase(Locale.ROOT) },
                    { it.identity },
                ),
            )
    }

    /**
     * Merges an incoming server inbox snapshot into existing conversations while protecting
     * newer live SSE or optimistic rows whenever `mutationGenerationChanged == true`.
     */
    fun mergeDirectConversations(
        existing: List<DirectConversation>,
        incoming: List<DirectConversation>,
        mutationGenerationChanged: Boolean,
    ): List<DirectConversation> {
        if (!mutationGenerationChanged) {
            return sortDirectConversations(incoming)
        }
        val byPeer = LinkedHashMap<String, DirectConversation>()
        for (item in incoming) {
            byPeer[item.peerIdentity] = item
        }
        for (local in existing) {
            val server = byPeer[local.peerIdentity]
            if (server == null) {
                byPeer[local.peerIdentity] = local
                continue
            }
            val localNewerSeq = local.lastMessageSeq > 0L && server.lastMessageSeq > 0L &&
                local.lastMessageSeq > server.lastMessageSeq
            val localNewerTime = ReadReceiptPolicy.isNewerTimestamp(local.lastMessageAt, server.lastMessageAt)
            if (localNewerSeq || (local.lastMessageSeq == server.lastMessageSeq && localNewerTime) || local.lastMessageSeq <= 0L) {
                byPeer[local.peerIdentity] = local.copy(
                    peerDisplayName = local.peerDisplayName?.takeIf { it.isNotBlank() } ?: server.peerDisplayName,
                    peerHasAvatar = local.peerHasAvatar ?: server.peerHasAvatar,
                    peerAvatarEtag = local.peerAvatarEtag ?: server.peerAvatarEtag,
                )
            }
        }
        return sortDirectConversations(byPeer.values.toList())
    }

    private fun matchesAllQuery(normalizedQuery: String): Boolean {
        if (normalizedQuery.isEmpty()) return true
        return "all".startsWith(normalizedQuery) || "所有人".startsWith(normalizedQuery)
    }

    private fun matchQuality(candidate: MentionCandidate, normalizedQuery: String): Int? {
        if (normalizedQuery.isEmpty()) return 0
        val display = candidate.displayName.trim().lowercase(Locale.ROOT)
        val alias = candidate.alias?.trim()?.lowercase(Locale.ROOT).orEmpty()
        val id = candidate.identity.trim().lowercase(Locale.ROOT)
        return when {
            alias.startsWith(normalizedQuery) || display.startsWith(normalizedQuery) || id.startsWith(normalizedQuery) -> 0
            alias.contains(normalizedQuery) || display.contains(normalizedQuery) || id.contains(normalizedQuery) -> 1
            else -> null
        }
    }

    private fun containsBoundaryMention(body: String, token: String): Boolean {
        if (body.isEmpty() || token.isEmpty()) return false
        var i = 0
        while (i < body.length) {
            if (body[i] == '@' && isValidMentionTriggerBoundary(body, i)) {
                val afterAt = i + 1
                val end = afterAt + token.length
                if (end <= body.length &&
                    body.regionMatches(afterAt, token, 0, token.length, ignoreCase = (token == "all")) &&
                    isValidMentionEndBoundary(body, end)
                ) {
                    return true
                }
            }
            i += Character.charCount(body.codePointAt(i))
        }
        return false
    }

    private fun matchesCaseInsensitiveAt(text: String, start: Int, needle: String): Boolean =
        start + needle.length <= text.length &&
            text.regionMatches(start, needle, 0, needle.length, ignoreCase = true)

    private fun isValidMentionEndBoundary(text: String, endIndex: Int): Boolean {
        if (endIndex >= text.length) return true
        val cp = text.codePointAt(endIndex)
        if (cp <= 0x7F) {
            val ch = cp.toChar()
            return !ch.isLetterOrDigit() && ch != '_' && ch != '-'
        }
        return Character.isWhitespace(cp) || isCjkCodePoint(cp) || isPunctuationOrSymbol(cp)
    }

    private fun isCjkCodePoint(cp: Int): Boolean =
        cp in 0x4E00..0x9FFF ||
            cp in 0x3400..0x4DBF ||
            cp in 0x3040..0x30FF ||
            cp in 0xAC00..0xD7AF

    /**
     * Author-only edit eligibility shared by both context-menu `Edit` and Up-Arrow quick edit.
     */
    fun canEditMessage(
        message: ChannelChatMessage,
        localIdentity: String?,
    ): Boolean {
        val cleanLocal = localIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return false
        if (message.isSystem) return false
        if (message.deliveryState != MessageDeliveryState.SENT) return false
        if (message.senderId.trim() != cleanLocal) return false
        if (!message.deletedAt.isNullOrBlank()) return false
        if (message.body.trim().isEmpty()) return false
        if (message.id.isBlank()) return false
        return true
    }

    /**
     * Scans [messages] newest-to-oldest and returns the latest own editable message
     * (works identically for channels and 1:1 direct messages).
     */
    fun resolveLatestEditableMessage(
        messages: List<ChannelChatMessage>,
        localIdentity: String?,
    ): ChannelChatMessage? {
        val cleanLocal = localIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        for (index in messages.lastIndex downTo 0) {
            val candidate = messages[index]
            if (canEditMessage(candidate, cleanLocal)) {
                return candidate
            }
        }
        return null
    }

    /**
     * Returns `true` only when trimmed [draft] differs from trimmed [originalBody].
     * Submitting unchanged text exits edit mode without issuing a `PATCH` request.
     */
    fun shouldSubmitMessageEdit(
        draft: String,
        originalBody: String,
    ): Boolean = draft.trim() != originalBody.trim()

    /**
     * Enforces strict hardware-keyboard priority inside the Compose composer:
     * `IME composition > @mention autocomplete popover > Up-Arrow quick edit > normal caret movement`.
     * Pressing `Escape` dismisses `@mention` popover first, otherwise cancels active edit mode
     * while preserving composer focus.
     */
    fun resolveComposerQuickEditKeyAction(
        key: ComposerQuickEditKey,
        isImeComposing: Boolean,
        isMentionPopoverOpen: Boolean,
        hasModifierKeys: Boolean,
        draftIsEmpty: Boolean,
        hasPendingAttachments: Boolean,
        isEditing: Boolean,
        isReplying: Boolean,
        canEditLastMessage: Boolean,
    ): ComposerQuickEditKeyAction {
        if (isImeComposing) return ComposerQuickEditKeyAction.PASS_THROUGH
        if (isMentionPopoverOpen) {
            return when (key) {
                ComposerQuickEditKey.DIRECTION_UP -> ComposerQuickEditKeyAction.MENTION_POPOVER_UP
                ComposerQuickEditKey.DIRECTION_DOWN -> ComposerQuickEditKeyAction.MENTION_POPOVER_DOWN
                ComposerQuickEditKey.ESCAPE -> ComposerQuickEditKeyAction.MENTION_POPOVER_DISMISS
                ComposerQuickEditKey.OTHER -> ComposerQuickEditKeyAction.PASS_THROUGH
            }
        }
        if (key == ComposerQuickEditKey.ESCAPE && isEditing) {
            return ComposerQuickEditKeyAction.CANCEL_EDIT_KEEP_FOCUS
        }
        if (key == ComposerQuickEditKey.DIRECTION_UP &&
            !hasModifierKeys &&
            draftIsEmpty &&
            !hasPendingAttachments &&
            !isEditing &&
            !isReplying &&
            canEditLastMessage
        ) {
            return ComposerQuickEditKeyAction.START_QUICK_EDIT
        }
        return ComposerQuickEditKeyAction.PASS_THROUGH
    }

    private fun isPunctuationOrSymbol(cp: Int): Boolean {
        val type = Character.getType(cp)
        return type == Character.CONNECTOR_PUNCTUATION.toInt() ||
            type == Character.DASH_PUNCTUATION.toInt() ||
            type == Character.START_PUNCTUATION.toInt() ||
            type == Character.END_PUNCTUATION.toInt() ||
            type == Character.INITIAL_QUOTE_PUNCTUATION.toInt() ||
            type == Character.FINAL_QUOTE_PUNCTUATION.toInt() ||
            type == Character.OTHER_PUNCTUATION.toInt() ||
            type == Character.MATH_SYMBOL.toInt() ||
            type == Character.CURRENCY_SYMBOL.toInt() ||
            type == Character.MODIFIER_SYMBOL.toInt() ||
            type == Character.OTHER_SYMBOL.toInt()
    }
}
