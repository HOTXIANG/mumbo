package com.mumbo.feature.channels

import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.TypingUpdatedPayload
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

@OptIn(ExperimentalCoroutinesApi::class)
class TypingIndicatorPolicyTest {

    private fun isoAt(epochMs: Long): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return fmt.format(Date(epochMs))
    }

    @Test
    fun `ignores self and ignoredIdentities and wipes on clearAll`() {
        val baseMs = 1_766_739_600_000L
        val nowMs = baseMs
        val tracker = TypingIndicatorTracker(nowMs = { nowMs })

        // Self is ignored.
        assertFalse(
            tracker.applyEvent(
                eventChannelId = "lobby",
                payload = TypingUpdatedPayload(
                    scope = "channel",
                    identity = "me",
                    channelId = "lobby",
                    isTyping = true,
                    expiresAt = isoAt(nowMs + 6_000L),
                    updatedAt = isoAt(nowMs),
                    displayName = "Me",
                ),
                selfIdentity = "me",
            ),
        )
        assertTrue(tracker.channelSnapshot("lobby").isEmpty())

        // Ignored user is dropped.
        assertFalse(
            tracker.applyEvent(
                eventChannelId = "lobby",
                payload = TypingUpdatedPayload(
                    scope = "channel",
                    identity = "blocked",
                    channelId = "lobby",
                    isTyping = true,
                    expiresAt = isoAt(nowMs + 6_000L),
                    updatedAt = isoAt(nowMs),
                    displayName = "Blocked",
                ),
                selfIdentity = "me",
                ignoredIdentities = setOf("blocked"),
            ),
        )
        assertTrue(tracker.channelSnapshot("lobby").isEmpty())

        // Active typer added then wiped.
        assertTrue(
            tracker.applyEvent(
                eventChannelId = "lobby",
                payload = TypingUpdatedPayload(
                    scope = "channel",
                    identity = "alice",
                    channelId = "lobby",
                    isTyping = true,
                    expiresAt = isoAt(nowMs + 6_000L),
                    updatedAt = isoAt(nowMs),
                    displayName = "Alice",
                    hasAvatar = false,
                    avatarEtag = "should-be-dropped",
                ),
                selfIdentity = "me",
            ),
        )
        val snap = tracker.channelSnapshot("lobby")
        assertEquals(1, snap.size)
        assertNull(snap[0].avatarEtag)
        assertEquals(false, snap[0].hasAvatar)
        assertTrue(tracker.channelSnapshot("lobby", ignoredIdentities = setOf("alice")).isEmpty())

        tracker.clearAll()
        assertTrue(tracker.allChannelSnapshots().isEmpty())
        assertTrue(tracker.allDirectSnapshots().isEmpty())
        assertNull(tracker.earliestExpiryMs())
    }

    @Test
    fun `enforces fail-closed bidirectional DM guard and rejects unknown scopes`() {
        val baseMs = 1_766_739_600_000L
        val tracker = TypingIndicatorTracker(nowMs = { baseMs })

        // Third-party DM must be rejected.
        assertFalse(
            tracker.applyEvent(
                eventChannelId = null,
                payload = TypingUpdatedPayload(
                    scope = "direct",
                    identity = "alice",
                    peerIdentity = "charlie",
                    isTyping = true,
                    expiresAt = isoAt(baseMs + 6_000L),
                    updatedAt = isoAt(baseMs),
                ),
                selfIdentity = "bob",
            ),
        )
        // Blank peer rejected.
        assertFalse(
            tracker.applyEvent(
                eventChannelId = null,
                payload = TypingUpdatedPayload(
                    scope = "direct",
                    identity = "alice",
                    peerIdentity = "  ",
                    isTyping = true,
                    expiresAt = isoAt(baseMs + 6_000L),
                    updatedAt = isoAt(baseMs),
                ),
                selfIdentity = "bob",
            ),
        )
        // Unknown scope rejected.
        assertFalse(
            tracker.applyEvent(
                eventChannelId = "lobby",
                payload = TypingUpdatedPayload(
                    scope = "thread",
                    identity = "alice",
                    channelId = "lobby",
                    isTyping = true,
                    expiresAt = isoAt(baseMs + 6_000L),
                    updatedAt = isoAt(baseMs),
                ),
                selfIdentity = "bob",
            ),
        )
        // Blank channel_id rejected.
        assertFalse(
            tracker.applyEvent(
                eventChannelId = " ",
                payload = TypingUpdatedPayload(
                    scope = "channel",
                    identity = "alice",
                    channelId = "",
                    isTyping = true,
                    expiresAt = isoAt(baseMs + 6_000L),
                    updatedAt = isoAt(baseMs),
                ),
                selfIdentity = "bob",
            ),
        )
        assertTrue(tracker.allDirectSnapshots().isEmpty())

        // Authorized DM peer -> self accepted.
        assertTrue(
            tracker.applyEvent(
                eventChannelId = null,
                payload = TypingUpdatedPayload(
                    scope = "direct",
                    identity = "alice",
                    peerIdentity = "bob",
                    isTyping = true,
                    expiresAt = isoAt(baseMs + 6_000L),
                    updatedAt = isoAt(baseMs),
                    displayName = "Alice",
                ),
                selfIdentity = "bob",
            ),
        )
        assertEquals(1, tracker.directSnapshot("alice").size)
        assertTrue(tracker.directSnapshot("alice").first().toString().contains("<redacted>"))

        // Auto-clear on incoming DM message.
        assertTrue(tracker.clearSenderOnDirectMessage("alice", "alice"))
        assertTrue(tracker.directSnapshot("alice").isEmpty())
    }

    @Test
    fun `clamps TTL to 2s-10s and drops already-expired payloads immediately`() {
        val baseMs = 1_766_739_600_000L
        assertNull(TypingIndicatorPolicy.clampExpiryMs(isoAt(baseMs), baseMs))
        assertNull(TypingIndicatorPolicy.clampExpiryMs(isoAt(baseMs - 5_000L), baseMs))
        assertEquals(baseMs + 6_000L, TypingIndicatorPolicy.clampExpiryMs(null, baseMs))
        assertEquals(baseMs + 2_000L, TypingIndicatorPolicy.clampExpiryMs(isoAt(baseMs + 1_000L), baseMs))
        assertEquals(baseMs + 10_000L, TypingIndicatorPolicy.clampExpiryMs(isoAt(baseMs + 60_000L), baseMs))

        val nowMs = baseMs
        val tracker = TypingIndicatorTracker(nowMs = { nowMs })
        // Already expired payload is dropped immediately rather than extended.
        assertFalse(
            tracker.applyEvent(
                eventChannelId = "lobby",
                payload = TypingUpdatedPayload(
                    scope = "channel",
                    identity = "alice",
                    channelId = "lobby",
                    isTyping = true,
                    expiresAt = isoAt(baseMs - 1_000L),
                    updatedAt = isoAt(baseMs - 2_000L),
                ),
                selfIdentity = "me",
            ),
        )
        assertTrue(tracker.channelSnapshot("lobby").isEmpty())

        // Insert active entry, then receive expired update -> removes existing entry.
        assertTrue(
            tracker.applyEvent(
                eventChannelId = "lobby",
                payload = TypingUpdatedPayload(
                    scope = "channel",
                    identity = "alice",
                    channelId = "lobby",
                    isTyping = true,
                    expiresAt = isoAt(baseMs + 6_000L),
                    updatedAt = isoAt(baseMs),
                ),
                selfIdentity = "me",
            ),
        )
        assertTrue(
            tracker.applyEvent(
                eventChannelId = "lobby",
                payload = TypingUpdatedPayload(
                    scope = "channel",
                    identity = "alice",
                    channelId = "lobby",
                    isTyping = true,
                    expiresAt = isoAt(baseMs),
                    updatedAt = isoAt(baseMs),
                ),
                selfIdentity = "me",
            ),
        )
        assertTrue(tracker.channelSnapshot("lobby").isEmpty())
    }

    @Test
    fun `resolves display name via exact 5-step fallback chain and sorts deterministically`() {
        val baseMs = 1_766_739_600_000L
        val tracker = TypingIndicatorTracker(nowMs = { baseMs })
        val presence = listOf(
            PresenceParticipant("u2", "Presence Two", "lobby", "mumbo-lobby", false, isoAt(baseMs)),
            PresenceParticipant("u3", "Presence Three", "lobby", "mumbo-lobby", false, isoAt(baseMs)),
        )
        val history = mapOf("u4" to "History Four")

        // 1. socialAliases wins over payload
        tracker.applyEvent(
            eventChannelId = "lobby",
            payload = TypingUpdatedPayload("channel", "u1", "lobby", null, true, isoAt(baseMs + 6_000L), isoAt(baseMs + 4_000L), "Payload One"),
            selfIdentity = "me",
            socialAliases = mapOf("u1" to "Alias One"),
            presenceParticipants = presence,
            historySenderNames = history,
        )
        // 2. payload display_name wins over presence
        tracker.applyEvent(
            eventChannelId = "lobby",
            payload = TypingUpdatedPayload("channel", "u2", "lobby", null, true, isoAt(baseMs + 6_000L), isoAt(baseMs + 3_000L), "Payload Two"),
            selfIdentity = "me",
            presenceParticipants = presence,
            historySenderNames = history,
        )
        // 3. presence wins over history
        tracker.applyEvent(
            eventChannelId = "lobby",
            payload = TypingUpdatedPayload("channel", "u3", "lobby", null, true, isoAt(baseMs + 6_000L), isoAt(baseMs + 2_000L), null),
            selfIdentity = "me",
            presenceParticipants = presence,
            historySenderNames = history,
        )
        // 4. history wins over identity
        tracker.applyEvent(
            eventChannelId = "lobby",
            payload = TypingUpdatedPayload("channel", "u4", "lobby", null, true, isoAt(baseMs + 6_000L), isoAt(baseMs + 1_000L), "  "),
            selfIdentity = "me",
            historySenderNames = history,
        )
        // 5. identity fallback
        tracker.applyEvent(
            eventChannelId = "lobby",
            payload = TypingUpdatedPayload("channel", "u5", "lobby", null, true, isoAt(baseMs + 6_000L), isoAt(baseMs), null),
            selfIdentity = "me",
        )

        val entries = tracker.channelSnapshot("lobby")
        assertEquals(
            listOf("Alias One", "Payload Two", "Presence Three", "History Four", "u5"),
            entries.map { it.displayName },
        )
        val slice = TypingIndicatorPolicy.sliceAvatarStack(entries)
        assertEquals(3, slice.visible.size)
        assertEquals(2, slice.overflowCount)

        // Auto-clear on incoming channel message.
        assertTrue(tracker.clearSenderOnChannelMessage("lobby", "u1"))
        assertEquals(4, tracker.channelSnapshot("lobby").size)
    }

    @Test
    fun `formatTypingSummary matches EN and zh-Hans specs`() {
        assertEquals("", TypingIndicatorPolicy.formatTypingSummary(emptyList(), isChinese = false))
        assertEquals("Alice is typing…", TypingIndicatorPolicy.formatTypingSummary(listOf("Alice"), isChinese = false))
        assertEquals("Alice and Bob are typing…", TypingIndicatorPolicy.formatTypingSummary(listOf("Alice", "Bob"), isChinese = false))
        assertEquals(
            "Alice, Bob, and 2 more are typing…",
            TypingIndicatorPolicy.formatTypingSummary(listOf("Alice", "Bob", "Carol", "Dave"), isChinese = false),
        )
        assertEquals("Alice 正在输入…", TypingIndicatorPolicy.formatTypingSummary(listOf("Alice"), isChinese = true))
        assertEquals("Alice、Bob 正在输入…", TypingIndicatorPolicy.formatTypingSummary(listOf("Alice", "Bob"), isChinese = true))
        assertEquals(
            "Alice、Bob 等 4 人正在输入…",
            TypingIndicatorPolicy.formatTypingSummary(listOf("Alice", "Bob", "Carol", "Dave"), isChinese = true),
        )
    }

    @Test
    fun `shouldAdvancePublicEventId rejects typing_updated even with non-zero id`() {
        assertFalse(
            MentionsAndDmPolicy.shouldAdvancePublicEventId(
                eventType = PublicEvent.TYPE_TYPING_UPDATED,
                frameId = "123",
                eventId = 123L,
            ),
        )
    }

    @Test
    fun `TypingComposerEmitter sends start heartbeat stop on idle empty switch and blur without duplicates`() = runTest {
        val sent = mutableListOf<Triple<Boolean, String, Boolean>>()
        val emitter = TypingComposerEmitter(
            scope = this,
            nowMs = { testScheduler.currentTime },
            sendTyping = { target, isTyping ->
                sent.add(Triple(target.isDirect, target.targetId, isTyping))
            },
        )

        // First non-empty edit sends immediate true.
        emitter.onTextChanged("h", isDirect = false, targetId = "lobby", isFocused = true)
        runCurrent()
        assertEquals(listOf(Triple(false, "lobby", true)), sent)

        // Active edit at 1s does NOT emit duplicate start immediately, schedules heartbeat at 3s.
        advanceTimeBy(1_000L)
        emitter.onTextChanged("he", isDirect = false, targetId = "lobby", isFocused = true)
        runCurrent()
        assertEquals(1, sent.size)

        // Heartbeat fires at t = 3s.
        advanceTimeBy(2_000L)
        runCurrent()
        assertEquals(
            listOf(
                Triple(false, "lobby", true),
                Triple(false, "lobby", true),
            ),
            sent,
        )

        // Idle timeout fires 4s after last edit (last edit was at t = 1s -> stops at t = 5s).
        advanceTimeBy(2_000L)
        runCurrent()
        assertEquals(
            listOf(
                Triple(false, "lobby", true),
                Triple(false, "lobby", true),
                Triple(false, "lobby", false),
            ),
            sent,
        )

        // Duplicate stop is a strict no-op.
        emitter.stop()
        runCurrent()
        assertEquals(3, sent.size)

        // Switch target stops old and starts new.
        emitter.onTextChanged("hi", isDirect = false, targetId = "lobby", isFocused = true)
        runCurrent()
        emitter.onTextChanged("yo", isDirect = true, targetId = "alice", isFocused = true)
        runCurrent()
        assertEquals(
            listOf(
                Triple(false, "lobby", true),
                Triple(false, "lobby", true),
                Triple(false, "lobby", false),
                Triple(false, "lobby", true),
                Triple(false, "lobby", false),
                Triple(true, "alice", true),
            ),
            sent,
        )

        // Clearing to empty sends immediate false.
        emitter.onTextChanged("   ", isDirect = true, targetId = "alice", isFocused = true)
        runCurrent()
        assertEquals(Triple(true, "alice", false), sent.last())

        // Focus blur sends immediate false.
        emitter.onTextChanged("a", isDirect = true, targetId = "alice", isFocused = true)
        runCurrent()
        emitter.onTextChanged("a", isDirect = true, targetId = "alice", isFocused = false)
        runCurrent()
        assertEquals(Triple(true, "alice", false), sent.last())

        emitter.cancel()
    }
}
