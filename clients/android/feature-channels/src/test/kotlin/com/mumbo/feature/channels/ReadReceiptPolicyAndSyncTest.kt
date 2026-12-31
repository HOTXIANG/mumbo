package com.mumbo.feature.channels

import com.mumbo.core.network.Channel
import com.mumbo.core.network.ChannelReadCursorsResponse
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateMessageRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.DirectConversation
import com.mumbo.core.network.DirectMessageListResponse
import com.mumbo.core.network.DirectReadCursor
import com.mumbo.core.network.DirectReadCursorResponse
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.MessageDto
import com.mumbo.core.network.MessageListResponse
import com.mumbo.core.network.MessageMutationResponse
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PeerReadReceipt
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ReadCursorDto
import com.mumbo.core.network.ReadCursorUpdatedPayload
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.SetReadCursorRequest
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.feature.channels.ui.formatTabContentDescription
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class ReadReceiptPolicyAndSyncTest {

    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    @Test
    fun `shouldAdvance is monotonic and refuses regressions`() {
        assertTrue(ReadReceiptPolicy.shouldAdvance(null, null, "msg_1", 1L))
        assertFalse(ReadReceiptPolicy.shouldAdvance("msg_1", 1L, "", 2L))
        assertTrue(ReadReceiptPolicy.shouldAdvance("msg_1", 1L, "msg_2", 2L))
        assertFalse(ReadReceiptPolicy.shouldAdvance("msg_5", 5L, "msg_3", 3L))
        assertFalse(ReadReceiptPolicy.shouldAdvance("msg_5", 5L, "msg_5", 5L))
        assertFalse(ReadReceiptPolicy.shouldAdvance("msg_5", 5L, "msg_6", null))
        assertTrue(ReadReceiptPolicy.shouldAdvance("msg_5", null, "msg_6", 6L))
    }

    @Test
    fun `isAuthorizedDirectEvent fails closed for non-participants`() {
        val localAsActor = ReadCursorUpdatedPayload(
            scope = "direct",
            identity = "maya",
            peerIdentity = "alex",
            lastReadMessageId = "dm_1",
        )
        val localAsPeer = ReadCursorUpdatedPayload(
            scope = "direct",
            identity = "alex",
            peerIdentity = "maya",
            lastReadMessageId = "dm_2",
        )
        val thirdParty = ReadCursorUpdatedPayload(
            scope = "direct",
            identity = "eve",
            peerIdentity = "alex",
            lastReadMessageId = "dm_3",
        )
        val selfEcho = ReadCursorUpdatedPayload(
            scope = "direct",
            identity = "maya",
            peerIdentity = "maya",
            lastReadMessageId = "dm_4",
        )
        assertTrue(ReadReceiptPolicy.isAuthorizedDirectEvent(localAsActor, "maya"))
        assertTrue(ReadReceiptPolicy.isAuthorizedDirectEvent(localAsPeer, "maya"))
        assertFalse(ReadReceiptPolicy.isAuthorizedDirectEvent(thirdParty, "maya"))
        assertFalse(ReadReceiptPolicy.isAuthorizedDirectEvent(selfEcho, "maya"))
        assertFalse(ReadReceiptPolicy.isAuthorizedDirectEvent(localAsActor, null))
        assertFalse(ReadReceiptPolicy.isAuthorizedDirectEvent(localAsActor.copy(scope = "channel"), "maya"))
    }

    @Test
    fun `unread badge and delivery captions match iMessage v2 benchmark`() {
        assertNull(ReadReceiptPolicy.formatUnreadBadge(0))
        assertNull(ReadReceiptPolicy.formatUnreadBadge(-3))
        assertEquals("3", ReadReceiptPolicy.formatUnreadBadge(3))
        assertEquals("99", ReadReceiptPolicy.formatUnreadBadge(99))
        assertEquals("99+", ReadReceiptPolicy.formatUnreadBadge(100))

        assertEquals("Messages", formatTabContentDescription("Messages", 0))
        assertEquals("Messages", formatTabContentDescription("Messages", -4))
        assertEquals("Messages, 3 unread", formatTabContentDescription("Messages", 3))
        assertEquals("Messages, 99 unread", formatTabContentDescription("Messages", 99))
        assertEquals("Messages, 99+ unread", formatTabContentDescription("Messages", 100))

        val combinedState = ChannelSessionUiState(
            unreadCountsByChannel = mapOf("lobby" to 3, "studio" to -2, "ops" to 97),
            directUnreadCountsByPeer = mapOf("alex" to 4, "eve" to -5),
            directConversations = listOf(
                DirectConversation(
                    peerIdentity = "alex",
                    peerDisplayName = "Alex",
                    lastMessageId = "dm_1",
                    lastMessageSeq = 1L,
                    lastMessagePreview = "hi",
                    lastMessageSenderIdentity = "alex",
                    lastMessageAt = "2026-12-31T12:00:00Z",
                    unreadCount = 1,
                ),
            ),
        )
        assertEquals(104, combinedState.totalUnreadCount)
        assertEquals("99+", ReadReceiptPolicy.formatUnreadBadge(combinedState.totalUnreadCount))
        // totalDirectUnreadCount keeps its existing directConversations iteration semantics.
        assertEquals(4, combinedState.totalDirectUnreadCount)
        assertEquals(0, ChannelSessionUiState(unreadCountsByChannel = mapOf("a" to -1), directUnreadCountsByPeer = mapOf("b" to -2)).totalUnreadCount)
        assertNull(ReadReceiptPolicy.formatUnreadBadge(ChannelSessionUiState().totalUnreadCount))

        assertEquals(
            "Sending…",
            ReadReceiptPolicy.formatDeliveryCaption(isDirect = false, MessageDeliveryState.SENDING),
        )
        assertEquals(
            "Not sent",
            ReadReceiptPolicy.formatDeliveryCaption(isDirect = false, MessageDeliveryState.FAILED),
        )
        assertEquals(
            "Delivered",
            ReadReceiptPolicy.formatDeliveryCaption(isDirect = false, MessageDeliveryState.SENT, readerCount = 0),
        )
        assertEquals(
            "Read by 2",
            ReadReceiptPolicy.formatDeliveryCaption(isDirect = false, MessageDeliveryState.SENT, readerCount = 2),
        )
        assertEquals(
            "Read",
            ReadReceiptPolicy.formatDeliveryCaption(isDirect = true, MessageDeliveryState.SENT, isReadByPeer = true),
        )

        val cursors = listOf(
            ReadCursorDto("maya", "lobby", "msg_5", lastReadSeq = 5L, unreadCount = 0),
            ReadCursorDto("alex", "lobby", "msg_6", lastReadSeq = 6L, unreadCount = 0),
            ReadCursorDto("sam", "lobby", "msg_4", lastReadSeq = 4L, unreadCount = 1),
        )
        // Self ("maya") is strictly excluded.
        assertEquals(1, ReadReceiptPolicy.countOtherChannelReaders(cursors, "maya", "msg_5", 5L))
        assertEquals(2, ReadReceiptPolicy.countOtherChannelReaders(cursors, "maya", "msg_4", 4L))

        val peerReceipt = PeerReadReceipt("alex", "dm_8", lastReadSeq = 8L)
        assertTrue(ReadReceiptPolicy.isDirectMessageReadByPeer(peerReceipt, "dm_7", 7L))
        assertFalse(ReadReceiptPolicy.isDirectMessageReadByPeer(peerReceipt, "dm_9", 9L))
    }

    @Test
    fun `composer send button visibility gesture lock and send file validation`() {
        assertFalse(ReadReceiptPolicy.shouldShowComposerSendButton("", hasReadyAttachment = false))
        assertFalse(ReadReceiptPolicy.shouldShowComposerSendButton("   \n ", hasReadyAttachment = false))
        assertTrue(ReadReceiptPolicy.shouldShowComposerSendButton("hi", hasReadyAttachment = false))
        assertTrue(ReadReceiptPolicy.shouldShowComposerSendButton("", hasReadyAttachment = true))
        assertTrue(ReadReceiptPolicy.shouldShowComposerSendButton("", hasReadyAttachment = false, hasPendingAttachment = true))

        assertEquals(
            PhotoStackGestureAxis.UNDECIDED,
            ReadReceiptPolicy.resolvePhotoStackGestureLock(2f, 2f, touchSlopPx = 8f),
        )
        assertEquals(
            PhotoStackGestureAxis.HORIZONTAL,
            ReadReceiptPolicy.resolvePhotoStackGestureLock(-12f, 8f, touchSlopPx = 8f),
        )
        assertEquals(
            PhotoStackGestureAxis.VERTICAL,
            ReadReceiptPolicy.resolvePhotoStackGestureLock(4f, 18f, touchSlopPx = 8f),
        )

        val rects = listOf(floatArrayOf(10f, 20f, 210f, 220f))
        assertTrue(ReadReceiptPolicy.isPointInsideAnyRect(50f, 100f, rects))
        assertFalse(ReadReceiptPolicy.isPointInsideAnyRect(5f, 100f, rects))

        assertTrue(ReadReceiptPolicy.isSupportedFileAttachment("photo.png", "image/png"))
        assertTrue(ReadReceiptPolicy.isSupportedFileAttachment("photo.jpg", null))
        assertFalse(ReadReceiptPolicy.isSupportedFileAttachment("notes.pdf", "application/pdf"))
        assertFalse(ReadReceiptPolicy.isSupportedFileAttachment("vector.svg", "image/svg+xml"))
        assertFalse(ReadReceiptPolicy.isSupportedFileAttachment("archive.zip", null))
    }

    @Test
    fun `mergeChannelMessages deduplicates by id and clientMsgId and keeps welcome message first`() {
        val welcome = ChannelChatMessage(
            id = "system-welcome-lobby",
            channelId = "lobby",
            senderId = "system",
            senderName = "System",
            body = "Welcome",
            timestampLabel = "12:00",
            isSystem = true,
            timestampEpochMs = 5_000L,
        )
        val optimistic = ChannelChatMessage(
            id = "cid-1",
            channelId = "lobby",
            senderId = "maya",
            senderName = "Maya",
            body = "Hello",
            timestampLabel = "12:01",
            isLocal = true,
            timestampEpochMs = 2_000L,
            deliveryState = MessageDeliveryState.SENDING,
            clientMsgId = "cid-1",
        )
        val fromServer = ChannelChatMessage(
            id = "msg_1",
            channelId = "lobby",
            senderId = "maya",
            senderName = "Maya",
            body = "Hello",
            timestampLabel = "12:01",
            isLocal = true,
            timestampEpochMs = 2_000L,
            deliveryState = MessageDeliveryState.SENT,
            seq = 1L,
            clientMsgId = "cid-1",
        )
        val merged = ReadReceiptPolicy.mergeChannelMessages(
            existing = listOf(welcome, optimistic),
            incoming = listOf(fromServer),
        )
        assertEquals(2, merged.size)
        assertEquals("system-welcome-lobby", merged[0].id)
        assertEquals("msg_1", merged[1].id)
        assertEquals(1L, merged[1].seq)
        assertEquals(MessageDeliveryState.SENT, merged[1].deliveryState)
    }

    @Test
    fun `viewModel syncs history and SSE message_created rotates SSE token and isolates DM receipts`() = runTest {
        val fakeApi = FakeSyncApiClient()
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Demo", "http://10.0.2.2:8080", "maya", "Maya")
        vm.connectToServer(bookmark)
        advanceUntilIdle()

        // Initial connect fetches channel history without a join JWT.
        assertEquals(1, fakeApi.historyCalls.size)
        assertNull(fakeApi.sseTokensSeen.last())
        assertTrue(vm.uiState.value.chatMessagesByChannel["lobby"].orEmpty().any { it.body == "History msg" })

        // Joining rotates SSE with Bearer join token.
        val lobby = vm.uiState.value.channels.first { it.id == "lobby" }
        vm.joinChannel(lobby)
        advanceUntilIdle()
        assertEquals("jwt-lobby-1", fakeApi.sseTokensSeen.last())

        // Peer message from macOS arrives via SSE message_created and deduplicates on repeat.
        val peerEvent = PublicEvent(
            id = 10L,
            timestamp = "2026-12-25T12:05:00Z",
            type = PublicEvent.TYPE_MESSAGE_CREATED,
            channelId = "lobby",
            message = MessageDto(
                id = "msg_10",
                seq = 10L,
                clientMsgId = "mac-cid-10",
                scope = "channel",
                channelId = "lobby",
                senderIdentity = "alex",
                senderDisplayName = "Alex",
                body = "Hi from macOS",
                createdAt = "2026-12-25T12:05:00Z",
            ),
        )
        fakeApi.sseEvents.emit(peerEvent)
        fakeApi.sseEvents.emit(peerEvent)
        advanceUntilIdle()
        val lobbyMsgs = vm.uiState.value.chatMessagesByChannel["lobby"].orEmpty()
        assertEquals(1, lobbyMsgs.count { it.id == "msg_10" })
        // Viewing CHANNELS tab (not MESSAGES), so unread count increments once (not twice).
        assertEquals(1, vm.uiState.value.unreadCountForChannel("lobby"))

        // Authorized DM read_cursor_updated stores peer receipt; third-party DM event is ignored.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 0L,
                timestamp = "2026-12-25T12:06:00Z",
                type = PublicEvent.TYPE_READ_CURSOR_UPDATED,
                identity = "alex",
                readCursor = ReadCursorUpdatedPayload(
                    scope = "direct",
                    identity = "alex",
                    peerIdentity = "maya",
                    lastReadMessageId = "dm_5",
                    lastReadSeq = 5L,
                ),
            ),
        )
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 0L,
                timestamp = "2026-12-25T12:06:01Z",
                type = PublicEvent.TYPE_READ_CURSOR_UPDATED,
                identity = "eve",
                readCursor = ReadCursorUpdatedPayload(
                    scope = "direct",
                    identity = "eve",
                    peerIdentity = "bob",
                    lastReadMessageId = "dm_99",
                    lastReadSeq = 99L,
                ),
            ),
        )
        advanceUntilIdle()
        assertEquals("dm_5", vm.uiState.value.directPeerReceiptsByPeer["alex"]?.lastReadMessageId)
        assertNull(vm.uiState.value.directPeerReceiptsByPeer["eve"])

        // Muted local mic monitor stays live while isMuted remains true.
        fakeVoice.setMuted(true)
        vm.setLocalInputMonitorEnabled(true)
        fakeVoice.emitLocalInputMonitorLevel(0.72f, -16.8f)
        advanceUntilIdle()
        assertTrue(vm.uiState.value.isMuted)
        assertEquals(0.72f, vm.localInputMonitor.value.level, 0.001f)
        assertEquals(-16.8f, vm.localInputMonitor.value.dbfs, 0.001f)
        // Legacy monolithic fields remain frozen so PCM ticks never recompose uiState.
        assertEquals(0f, vm.uiState.value.localInputMonitorLevel, 0.001f)
        assertEquals(-60f, vm.uiState.value.localInputMonitorDbfs, 0.001f)

        // Leaving channel clears DM state and restarts SSE with null token (no stale Bearer open).
        vm.leaveChannel()
        advanceUntilIdle()
        assertNull(fakeApi.sseTokensSeen.last())
        assertTrue(vm.uiState.value.directPeerReceiptsByPeer.isEmpty())

        // Stale refreshChannels must NOT overwrite newer SSE unread count.
        val channelsGate = CompletableDeferred<List<Channel>>()
        fakeApi.pendingChannelsGate = channelsGate
        vm.refreshChannels()
        testScheduler.runCurrent()
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 11L,
                timestamp = "2026-12-25T12:07:00Z",
                type = PublicEvent.TYPE_MESSAGE_CREATED,
                channelId = "lobby",
                message = MessageDto(
                    id = "msg_11",
                    seq = 11L,
                    scope = "channel",
                    channelId = "lobby",
                    senderIdentity = "alex",
                    senderDisplayName = "Alex",
                    body = "Newer SSE msg",
                    createdAt = "2026-12-25T12:07:00Z",
                ),
            ),
        )
        advanceUntilIdle()
        assertEquals(2, vm.uiState.value.unreadCountForChannel("lobby"))
        channelsGate.complete(
            listOf(
                Channel(
                    id = "lobby",
                    parentId = null,
                    name = "Lobby",
                    roomName = "mumbo-lobby",
                    createdAt = "2026-12-25T12:00:00Z",
                    unreadCount = 0, // stale count from before SSE message 11
                ),
            ),
        )
        advanceUntilIdle()
        assertEquals(2, vm.uiState.value.unreadCountForChannel("lobby"))

        // Disconnect wipes all caches and stops monitor.
        vm.disconnectFromServer()
        advanceTimeBy(500L)
        advanceUntilIdle()
        assertTrue(vm.uiState.value.unreadCountsByChannel.isEmpty())
        assertTrue(vm.uiState.value.channelReadCursorsByChannel.isEmpty())
        assertFalse(fakeVoice.localInputMonitorEnabled)
    }

    @Test
    fun `dm unread count updates when self_cursor unreadCount increases without advancing message id`() = runTest {
        val fakeApi = FakeSyncApiClient()
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Demo", "http://10.0.2.2:8080", "maya", "Maya")
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        val lobby = vm.uiState.value.channels.first { it.id == "lobby" }
        vm.joinChannel(lobby)
        advanceUntilIdle()

        fakeApi.directCursorResponse = DirectReadCursorResponse(
            peerIdentity = "alex",
            selfCursor = DirectReadCursor("maya", "alex", "dm_1", 1L, unreadCount = 1),
            peerCursor = PeerReadReceipt("alex", "dm_1", 1L),
        )
        vm.refreshDirectReadCursor("alex")
        advanceUntilIdle()
        assertEquals(1, vm.uiState.value.unreadCountForDirectPeer("alex"))

        // New incoming DM arrives on server: last_read_message_id stays "dm_1", unread_count rises to 3.
        fakeApi.directCursorResponse = DirectReadCursorResponse(
            peerIdentity = "alex",
            selfCursor = DirectReadCursor("maya", "alex", "dm_1", 1L, unreadCount = 3),
            peerCursor = PeerReadReceipt("alex", "dm_1", 1L),
        )
        vm.refreshDirectReadCursor("alex")
        advanceUntilIdle()
        assertEquals(3, vm.uiState.value.unreadCountForDirectPeer("alex"))
    }

    @Test
    fun `stale loadChannelHistory does not overwrite unread count after read cursor PUT or token rotation`() = runTest {
        val fakeApi = FakeSyncApiClient()
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Demo", "http://10.0.2.2:8080", "maya", "Maya")
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        val lobby = vm.uiState.value.channels.first { it.id == "lobby" }
        vm.joinChannel(lobby)
        advanceUntilIdle()

        // Start a slow history load returning stale unread_count = 5.
        val historyGate = CompletableDeferred<MessageListResponse>()
        fakeApi.pendingHistoryGate = historyGate
        vm.loadChannelHistory("lobby")
        testScheduler.runCurrent()

        // Meanwhile PUT read-cursor succeeds with unread_count = 0.
        vm.scheduleChannelReadCursor("lobby", "msg_10", 10L)
        advanceTimeBy(ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS + 50L)
        advanceUntilIdle()
        assertEquals(0, vm.uiState.value.unreadCountForChannel("lobby"))

        // Slow stale history finishes afterwards -> must NOT revert unread count back to 5.
        historyGate.complete(
            MessageListResponse(
                messages = emptyList(),
                readCursor = ReadCursorDto("maya", "lobby", "msg_1", 1L, unreadCount = 5),
            ),
        )
        advanceUntilIdle()
        assertEquals(0, vm.uiState.value.unreadCountForChannel("lobby"))
    }

    @Test
    fun `display name fallback chain follows 5-step priority order`() {
        val nowIso = isoOffset(System.currentTimeMillis(), -60_000L)
        val presence = listOf(
            PresenceParticipant(
                identity = "user1",
                displayName = "Presence Name",
                channelId = "lobby",
                roomName = "mumbo-lobby",
                joinedAt = nowIso,
            ),
        )
        val channelMembers = listOf(VoiceParticipant("user1", "Channel Name", "lobby"))
        val historyNames = mapOf("user1" to "History Name")

        assertEquals(
            "Alias Name",
            ReadReceiptPolicy.resolveReaderDisplayName(
                identity = "user1",
                cursorDisplayName = "Cursor Name",
                socialAliases = mapOf("user1" to "Alias Name"),
                presenceParticipants = presence,
                channelParticipants = channelMembers,
                historySenderNames = historyNames,
            ),
        )
        assertEquals(
            "Cursor Name",
            ReadReceiptPolicy.resolveReaderDisplayName(
                identity = "user1",
                cursorDisplayName = "Cursor Name",
                presenceParticipants = presence,
                channelParticipants = channelMembers,
                historySenderNames = historyNames,
            ),
        )
        assertEquals(
            "Presence Name",
            ReadReceiptPolicy.resolveReaderDisplayName(
                identity = "user1",
                cursorDisplayName = "   ",
                presenceParticipants = presence,
                channelParticipants = channelMembers,
                historySenderNames = historyNames,
            ),
        )
        assertEquals(
            "History Name",
            ReadReceiptPolicy.resolveReaderDisplayName(
                identity = "user1",
                historySenderNames = historyNames,
            ),
        )
        assertEquals(
            "user1",
            ReadReceiptPolicy.resolveReaderDisplayName(identity = " user1 "),
        )
    }

    @Test
    fun `watermark placement cumulative readers deterministic sort and unread diffing`() {
        val nowMs = System.currentTimeMillis()
        val t1 = isoOffset(nowMs, -300_000L)
        val t2 = isoOffset(nowMs, -180_000L)
        val t3 = isoOffset(nowMs, -60_000L)

        val msgs = listOf(
            ChannelChatMessage("m1", "lobby", "maya", "Maya", "One", "10:00", isLocal = true, seq = 1L, timestampEpochMs = nowMs - 300_000L),
            ChannelChatMessage("m2", "lobby", "alex", "Alex", "Two", "10:01", isLocal = false, seq = 2L, timestampEpochMs = nowMs - 240_000L),
            ChannelChatMessage("m3", "lobby", "maya", "Maya", "Three", "10:02", isLocal = true, seq = 3L, timestampEpochMs = nowMs - 180_000L),
        )
        val cursors = listOf(
            ReadCursorDto("alex", "lobby", "m3", lastReadSeq = 3L, updatedAt = t2, displayName = "Alex", hasAvatar = true, avatarEtag = "etag-a"),
            ReadCursorDto("sam", "lobby", "m3", lastReadSeq = 3L, updatedAt = t3, displayName = "Sam", hasAvatar = false, avatarEtag = null),
            ReadCursorDto("lin", "lobby", "m2", lastReadSeq = 2L, updatedAt = t1, displayName = "Lin"),
            ReadCursorDto("maya", "lobby", "m3", lastReadSeq = 3L, updatedAt = t3, displayName = "Maya"),
            // Sam also authored nothing; Alex authored m2 so if Alex's cursor were m2 it would land on m1.
        )

        val watermarks = ReadReceiptPolicy.watermarkReadersByMessage(
            messages = msgs,
            cursors = cursors,
            excludingIdentity = "maya",
        )
        assertEquals(listOf("sam", "alex"), watermarks["m3"]?.map { it.identity })
        assertEquals(listOf("lin"), watermarks["m2"]?.map { it.identity })
        assertNull(watermarks["m1"])

        // Cumulative readers on m1 include everyone covering seq >= 1 (except sender maya).
        val cumulativeM1 = ReadReceiptPolicy.readersForMessage(
            cursors = cursors,
            messageId = "m1",
            messageSeq = 1L,
            excludingIdentity = "maya",
        )
        assertEquals(listOf("sam", "alex", "lin"), cumulativeM1.map { it.identity })

        // ReaderInspectorModel excludes readers and sender from unread list.
        val members = listOf(
            VoiceParticipant("maya", "Maya", "lobby"),
            VoiceParticipant("alex", "Alex", "lobby"),
            VoiceParticipant("sam", "Sam", "lobby"),
            VoiceParticipant("kai", "Kai", "lobby"),
            VoiceParticipant("omar", "Omar", "lobby"),
        )
        val inspector = ReadReceiptPolicy.buildReaderInspectorModel(
            message = msgs[2],
            channelReadCursors = cursors,
            channelParticipants = members,
            localIdentity = "maya",
        )
        assertEquals(listOf("sam", "alex"), inspector.readers.map { it.identity })
        assertEquals(listOf("kai", "omar"), inspector.unreadParticipants.map { it.identity })
        assertFalse(inspector.isDirectMessage)

        // DM inspector never populates unreadParticipants.
        val dmInspector = ReadReceiptPolicy.buildReaderInspectorModel(
            message = msgs[2],
            directPeerReceipt = PeerReadReceipt("alex", "m3", lastReadSeq = 3L, updatedAt = t3, displayName = "Alex"),
            channelParticipants = members,
            localIdentity = "maya",
            isDirectMessage = true,
        )
        assertTrue(dmInspector.isDirectMessage)
        assertEquals(listOf("alex"), dmInspector.readers.map { it.identity })
        assertTrue(dmInspector.unreadParticipants.isEmpty())
    }

    @Test
    fun `reader summary localization DM timestamp formatting stack overflow and initial fallback`() {
        val nowMs = System.currentTimeMillis()
        val sampleTime = isoOffset(nowMs, -120_000L)
        val readers = (1..7).map { idx ->
            MessageReader(
                identity = "u$idx",
                displayName = listOf("Alice", "Bob", "Carol", "Dave", "Eve", "Frank", "Grace")[idx - 1],
            )
        }

        assertEquals("", ReadReceiptPolicy.formatReaderSummary(emptyList(), Locale.ENGLISH))
        assertEquals("Read by Alice", ReadReceiptPolicy.formatReaderSummary(readers.take(1), Locale.ENGLISH))
        assertEquals("Read by Alice, Bob", ReadReceiptPolicy.formatReaderSummary(readers.take(2), Locale.ENGLISH))
        assertEquals("Read by Alice, Bob +2", ReadReceiptPolicy.formatReaderSummary(readers.take(4), Locale.ENGLISH))

        assertEquals("Alice 已读", ReadReceiptPolicy.formatReaderSummary(readers.take(1), Locale.SIMPLIFIED_CHINESE))
        assertEquals("Alice、Bob 已读", ReadReceiptPolicy.formatReaderSummary(readers.take(2), Locale.SIMPLIFIED_CHINESE))
        assertEquals("Alice、Bob 等 4 人已读", ReadReceiptPolicy.formatReaderSummary(readers.take(4), Locale.SIMPLIFIED_CHINESE))

        val slice = ReadReceiptPolicy.sliceAvatarStack(readers)
        assertEquals(5, slice.visible.size)
        assertEquals(2, slice.overflowCount)

        val expectedHhMm = SimpleDateFormat("HH:mm", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date(ReadReceiptPolicy.parseIsoTimestampMillis(sampleTime)))
        assertEquals("Read · $expectedHhMm", ReadReceiptPolicy.formatDirectReadCaption(sampleTime, Locale.ENGLISH, TimeZone.getTimeZone("UTC")))
        assertEquals("已读 · $expectedHhMm", ReadReceiptPolicy.formatDirectReadCaption(sampleTime, Locale.SIMPLIFIED_CHINESE, TimeZone.getTimeZone("UTC")))
        // Missing/unparseable timestamp renders plain word without stray dot.
        assertEquals("Read", ReadReceiptPolicy.formatDirectReadCaption(null, Locale.ENGLISH))
        assertEquals("Read", ReadReceiptPolicy.formatDirectReadCaption("not-a-date", Locale.ENGLISH))
        assertEquals("已读", ReadReceiptPolicy.formatDirectReadCaption("", Locale.SIMPLIFIED_CHINESE))

        assertEquals("M", ReadReceiptPolicy.initialCharacter("maya"))
        assertEquals("A", ReadReceiptPolicy.initialCharacter("  ", fallback = "alex"))
        assertEquals("?", ReadReceiptPolicy.initialCharacter("", ""))
        val idx = ReadReceiptPolicy.initialFallbackColorIndex("maya")
        assertTrue(idx in 0 until ReadReceiptPolicy.INITIAL_FALLBACK_PALETTE_SIZE)
        assertEquals(idx, ReadReceiptPolicy.initialFallbackColorIndex("maya"))
    }

    @Test
    fun `mergedMetadata preserves non-null fields and clears avatarEtag when hasAvatar becomes false`() {
        val preserved = ReadReceiptPolicy.mergedMetadata(
            existingDisplayName = "Alex Chen",
            existingHasAvatar = true,
            existingAvatarEtag = "etag-1",
            incomingDisplayName = null,
            incomingHasAvatar = null,
            incomingAvatarEtag = null,
        )
        assertEquals("Alex Chen", preserved.displayName)
        assertEquals(true, preserved.hasAvatar)
        assertEquals("etag-1", preserved.avatarEtag)

        val cleared = ReadReceiptPolicy.mergedMetadata(
            existingDisplayName = "Alex Chen",
            existingHasAvatar = true,
            existingAvatarEtag = "etag-1",
            incomingDisplayName = "Alex",
            incomingHasAvatar = false,
            incomingAvatarEtag = "stale-etag",
        )
        assertEquals("Alex", cleared.displayName)
        assertEquals(false, cleared.hasAvatar)
        assertNull(cleared.avatarEtag)
    }

    @Test
    fun `joinChannel and selectChannel invoke refreshChannelReadCursors and re-fire scheduleChannelReadCursor`() = runTest {
        val nowMs = System.currentTimeMillis()
        val fakeApi = FakeSyncApiClient()
        val fakeVoice = FakeVoiceTransport()
        fakeApi.channelCursorsResponse = ChannelReadCursorsResponse(
            channelId = "lobby",
            readCursors = listOf(
                ReadCursorDto(
                    identity = "alex",
                    channelId = "lobby",
                    lastReadMessageId = "msg_1",
                    lastReadSeq = 1L,
                    unreadCount = 0,
                    updatedAt = isoOffset(nowMs, -30_000L),
                    displayName = "Alex Chen",
                    hasAvatar = true,
                    avatarEtag = "etag-alex",
                ),
            ),
            totalReaders = 1,
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Demo", "http://10.0.2.2:8080", "maya", "Maya")
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        // Before join there is no join token so cursor refresh did not run.
        assertTrue(fakeApi.getChannelCursorsCalls.isEmpty())
        assertTrue(fakeApi.putChannelCursorCalls.isEmpty())

        // Joining the ALREADY-selected "lobby" channel must hydrate cursors AND report latest message read.
        val lobby = vm.uiState.value.channels.first { it.id == "lobby" }
        vm.joinChannel(lobby)
        advanceTimeBy(ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS + 100L)
        advanceUntilIdle()

        assertTrue(fakeApi.getChannelCursorsCalls.contains("lobby"))
        assertTrue(fakeApi.putChannelCursorCalls.any { it.first == "lobby" && it.second == "msg_1" })
        val alexCursor = vm.uiState.value.channelReadCursorsByChannel["lobby"]?.firstOrNull { it.identity == "alex" }
        assertEquals("Alex Chen", alexCursor?.displayName)
        assertEquals("etag-alex", alexCursor?.avatarEtag)

        // Live SSE read_cursor_updated with hasAvatar=false clears avatarEtag without regressing cursor position.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 0L,
                timestamp = isoOffset(nowMs, -10_000L),
                type = PublicEvent.TYPE_READ_CURSOR_UPDATED,
                channelId = "lobby",
                readCursor = ReadCursorUpdatedPayload(
                    scope = "channel",
                    identity = "alex",
                    channelId = "lobby",
                    lastReadMessageId = "msg_1",
                    lastReadSeq = 1L,
                    updatedAt = isoOffset(nowMs, -10_000L),
                    displayName = "Alex C.",
                    hasAvatar = false,
                    avatarEtag = "ignored-old",
                ),
            ),
        )
        advanceUntilIdle()
        val updatedAlex = vm.uiState.value.channelReadCursorsByChannel["lobby"]?.firstOrNull { it.identity == "alex" }
        assertEquals("Alex C.", updatedAlex?.displayName)
        assertEquals(false, updatedAlex?.hasAvatar)
        assertNull(updatedAlex?.avatarEtag)

        // Selecting a channel while joined invokes refreshChannelReadCursors even without history reload.
        val countBeforeSelect = fakeApi.getChannelCursorsCalls.size
        vm.selectChannel("lobby")
        advanceUntilIdle()
        assertEquals(countBeforeSelect + 1, fakeApi.getChannelCursorsCalls.size)
    }

    @Test
    fun `sidebar search supports pull-up-to-hide threshold and 280ms cooldown`() {
        var state = SidebarSearchState()
        // Reveal at t = 1000ms.
        state = state.onPullAtTop(deltaDp = 28f, nowUptimeMs = 1000L)
        assertTrue(state.isRevealed)
        assertTrue(state.shouldShowBar)

        // Within cooldown (< 280ms), pull-up must be ignored.
        state = state.onPullUpToHide(deltaDp = -24f, nowUptimeMs = 1150L)
        assertTrue(state.isRevealed)

        // After cooldown (>= 280ms), partial pull-up accumulates without dismissing.
        state = state.onPullUpToHide(deltaDp = -10f, nowUptimeMs = 1300L)
        assertTrue(state.isRevealed)
        assertEquals(10f, state.pullDismissOffsetDp, 0.001f)

        // Crossing 18dp dismisses cleanly.
        state = state.onPullUpToHide(deltaDp = -10f, nowUptimeMs = 1320L)
        assertFalse(state.isRevealed)
        assertFalse(state.shouldShowBar)
        assertEquals(0f, state.pullDismissOffsetDp, 0.001f)

        // Immediately trying to re-reveal within cooldown (< 280ms) must be ignored.
        state = state.onPullAtTop(deltaDp = 30f, nowUptimeMs = 1400L)
        assertFalse(state.isRevealed)

        // Once cooldown elapses, pull-down reveals again.
        state = state.onPullAtTop(deltaDp = 30f, nowUptimeMs = 1620L)
        assertTrue(state.isRevealed)

        // Focused or non-empty query prevents pull-up dismissal.
        val nonEmpty = state.onQueryChanged("voice")
        assertTrue(nonEmpty.onPullUpToHide(deltaDp = -40f, nowUptimeMs = 2000L).isRevealed)
    }

    @Test
    fun `toolbar control order matches Apple Deafen Mute Leave contract`() {
        assertEquals(
            listOf(ToolbarControlSlot.DEAFEN, ToolbarControlSlot.MUTE),
            resolveToolbarControlOrder(isInChannel = false),
        )
        assertEquals(
            listOf(ToolbarControlSlot.DEAFEN, ToolbarControlSlot.MUTE, ToolbarControlSlot.LEAVE),
            resolveToolbarControlOrder(isInChannel = true),
        )
    }

    @Test
    fun `SSE channel and DM messages increment unread and skip read cursors while on CHANNELS tab`() = runTest {
        val fakeApi = FakeSyncApiClient()
        val fakeVoice = FakeVoiceTransport()
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Demo", "http://10.0.2.2:8080", "maya", "Maya")
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        val lobby = vm.uiState.value.channels.first { it.id == "lobby" }
        vm.joinChannel(lobby)
        advanceUntilIdle()

        // Test channel SSE gating while activeDirectPeer is null so activeTab == CHANNELS alone gates it.
        fakeApi.putChannelCursorCalls.clear()
        fakeApi.putDirectCursorCalls.clear()
        assertEquals(ChannelTab.CHANNELS, vm.uiState.value.activeTab)
        assertNull(vm.uiState.value.activeDirectPeer)
        assertEquals("lobby", vm.uiState.value.currentChatChannelId)

        // Incoming channel message while on CHANNELS increments unread without advancing read cursor.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 50L,
                timestamp = "2026-12-31T12:05:00Z",
                type = PublicEvent.TYPE_MESSAGE_CREATED,
                channelId = "lobby",
                message = MessageDto(
                    id = "msg_chan_gated",
                    seq = 50L,
                    scope = "channel",
                    channelId = "lobby",
                    senderIdentity = "alex",
                    senderDisplayName = "Alex",
                    body = "hidden tab channel msg",
                    createdAt = "2026-12-31T12:05:00Z",
                ),
            ),
        )
        advanceTimeBy(ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS + 150L)
        advanceUntilIdle()

        assertEquals(1, vm.uiState.value.unreadCountForChannel("lobby"))
        assertTrue(fakeApi.putChannelCursorCalls.isEmpty())

        // Focus DM with alex, then switch back to CHANNELS tab so activeDirectPeer matches while hidden.
        vm.openDirectConversation("alex", "Alex")
        advanceUntilIdle()
        vm.setActiveTab(ChannelTab.CHANNELS)
        fakeApi.putDirectCursorCalls.clear()

        // Incoming DM message while on CHANNELS increments unread without advancing read cursor.
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 51L,
                timestamp = "2026-12-31T12:05:01Z",
                type = PublicEvent.TYPE_DIRECT_MESSAGE_CREATED,
                message = MessageDto(
                    id = "dm_gated",
                    seq = 51L,
                    scope = "direct",
                    senderIdentity = "alex",
                    senderDisplayName = "Alex",
                    recipientIdentity = "maya",
                    body = "hidden tab dm msg",
                    createdAt = "2026-12-31T12:05:01Z",
                ),
            ),
        )
        advanceTimeBy(ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS + 150L)
        advanceUntilIdle()

        assertEquals(1, vm.uiState.value.unreadCountForChannel("lobby"))
        assertEquals(1, vm.uiState.value.unreadCountForDirectPeer("alex"))
        assertEquals(2, vm.uiState.value.totalUnreadCount)
        assertTrue(fakeApi.putChannelCursorCalls.isEmpty())
        assertTrue(fakeApi.putDirectCursorCalls.isEmpty())

        // Once on MESSAGES viewing the DM, incoming DM auto-marks read.
        vm.setActiveTab(ChannelTab.MESSAGES)
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 52L,
                timestamp = "2026-12-31T12:05:02Z",
                type = PublicEvent.TYPE_DIRECT_MESSAGE_CREATED,
                message = MessageDto(
                    id = "dm_visible",
                    seq = 52L,
                    scope = "direct",
                    senderIdentity = "alex",
                    senderDisplayName = "Alex",
                    recipientIdentity = "maya",
                    body = "visible tab dm msg",
                    createdAt = "2026-12-31T12:05:02Z",
                ),
            ),
        )
        advanceTimeBy(ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS + 150L)
        advanceUntilIdle()

        assertEquals(0, vm.uiState.value.unreadCountForDirectPeer("alex"))
        assertTrue(fakeApi.putDirectCursorCalls.any { it == ("alex" to "dm_visible") })

        // Closing DM while staying on MESSAGES makes incoming channel message auto-mark read.
        vm.closeDirectConversation()
        fakeApi.sseEvents.emit(
            PublicEvent(
                id = 53L,
                timestamp = "2026-12-31T12:05:03Z",
                type = PublicEvent.TYPE_MESSAGE_CREATED,
                channelId = "lobby",
                message = MessageDto(
                    id = "msg_chan_visible",
                    seq = 53L,
                    scope = "channel",
                    channelId = "lobby",
                    senderIdentity = "alex",
                    senderDisplayName = "Alex",
                    body = "visible tab channel msg",
                    createdAt = "2026-12-31T12:05:03Z",
                ),
            ),
        )
        testScheduler.runCurrent()
        // SSE handler does not increment unread while the channel is visible on MESSAGES.
        assertEquals(1, vm.uiState.value.unreadCountForChannel("lobby"))

        advanceTimeBy(ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS + 150L)
        advanceUntilIdle()

        // Debounced putChannelReadCursor ACK returns unreadCount = 0, clearing the badge.
        assertEquals(0, vm.uiState.value.unreadCountForChannel("lobby"))
        assertTrue(fakeApi.putChannelCursorCalls.any { it == ("lobby" to "msg_chan_visible") })
    }

    companion object {
        private fun isoOffset(baseMs: Long, offsetMs: Long): String =
            SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply {
                timeZone = TimeZone.getTimeZone("UTC")
            }.format(Date(baseMs + offsetMs))
    }

    private class FakeSyncApiClient : MumboControlPlaneClient {
        val sseEvents = MutableSharedFlow<PublicEvent>(extraBufferCapacity = 32)
        val sseTokensSeen = mutableListOf<String?>()
        val historyCalls = mutableListOf<String>()
        val getChannelCursorsCalls = mutableListOf<String>()
        val putChannelCursorCalls = mutableListOf<Pair<String, String>>()
        val putDirectCursorCalls = mutableListOf<Pair<String, String>>()
        var pendingChannelsGate: CompletableDeferred<List<Channel>>? = null
        var pendingHistoryGate: CompletableDeferred<MessageListResponse>? = null
        var channelCursorsResponse: ChannelReadCursorsResponse = ChannelReadCursorsResponse("lobby", emptyList(), 0)
        var directCursorResponse: DirectReadCursorResponse = DirectReadCursorResponse(
            peerIdentity = "alex",
            selfCursor = DirectReadCursor("maya", "alex", "dm_1", 1L, 0),
            peerCursor = PeerReadReceipt("alex", "dm_1", 1L),
        )

        private val baseChannels = listOf(
            Channel(
                id = "lobby",
                parentId = null,
                name = "Lobby",
                roomName = "mumbo-lobby",
                createdAt = "2026-12-25T12:00:00Z",
            ),
        )

        override suspend fun healthz(): HealthResponse = HealthResponse("ok")
        override suspend fun getServerInfo(): ServerInfo = ServerInfo(
            name = "Demo",
            version = "1.0.0",
            protocolVersion = "1",
            livekitUrl = "ws://10.0.2.2:7880",
            rootChannelId = "lobby",
            channelCount = 1,
        )

        override suspend fun listChannels(): List<Channel> = listChannels(null)
        override suspend fun listChannels(bearerToken: String?): List<Channel> {
            val gate = pendingChannelsGate
            if (gate != null) {
                pendingChannelsGate = null
                return gate.await()
            }
            return baseChannels
        }

        override suspend fun createChannel(request: CreateChannelRequest): Channel = throw UnsupportedOperationException()
        override suspend fun deleteChannel(id: String) = Unit
        override suspend fun createChannelToken(channelId: String, request: CreateTokenRequest): JoinTokenResponse =
            JoinTokenResponse(
                url = "ws://10.0.2.2:7880",
                token = "jwt-$channelId-1",
                channelId = channelId,
                roomName = "mumbo-$channelId",
                identity = request.identity,
                displayName = request.displayName,
                expiresAt = "2026-12-25T13:00:00Z",
            )

        override suspend fun listPresence(): List<PresenceParticipant> = emptyList()
        override fun streamEvents(lastEventId: String?, types: List<String>, bearerToken: String?): Flow<PublicEvent> {
            sseTokensSeen.add(bearerToken)
            return sseEvents
        }

        override suspend fun listChannelMessages(
            channelId: String,
            before: String?,
            limit: Int,
            joinToken: String?,
        ): MessageListResponse {
            historyCalls.add(channelId)
            val gate = pendingHistoryGate
            if (gate != null) {
                pendingHistoryGate = null
                return gate.await()
            }
            return MessageListResponse(
                messages = listOf(
                    MessageDto(
                        id = "msg_1",
                        seq = 1L,
                        scope = "channel",
                        channelId = channelId,
                        senderIdentity = "alex",
                        senderDisplayName = "Alex",
                        body = "History msg",
                        createdAt = "2026-12-25T12:00:00Z",
                    ),
                ),
            )
        }

        override suspend fun sendChannelMessage(
            joinToken: String,
            channelId: String,
            request: CreateMessageRequest,
        ): MessageMutationResponse = MessageMutationResponse(
            message = MessageDto(
                id = "msg_sent",
                seq = 20L,
                clientMsgId = request.clientMsgId,
                channelId = channelId,
                senderIdentity = request.senderIdentity ?: "maya",
                senderDisplayName = request.senderDisplayName ?: "Maya",
                body = request.body,
                createdAt = "2026-12-25T12:10:00Z",
            ),
        )

        override suspend fun getChannelReadCursor(channelId: String, bearerToken: String): ReadCursorDto =
            ReadCursorDto("maya", channelId, "msg_1", 1L, 0, "2026-12-25T12:00:00Z")

        override suspend fun putChannelReadCursor(
            channelId: String,
            request: SetReadCursorRequest,
            bearerToken: String,
        ): ReadCursorDto {
            putChannelCursorCalls.add(channelId to request.lastReadMessageId)
            return ReadCursorDto(
                identity = "maya",
                channelId = channelId,
                lastReadMessageId = request.lastReadMessageId,
                lastReadSeq = 1L,
                unreadCount = 0,
                updatedAt = isoOffset(System.currentTimeMillis(), 0L),
            )
        }

        override suspend fun getChannelReadCursors(channelId: String, bearerToken: String): ChannelReadCursorsResponse {
            getChannelCursorsCalls.add(channelId)
            return channelCursorsResponse
        }

        override suspend fun listDirectMessages(
            peerIdentity: String,
            before: String?,
            limit: Int,
            bearerToken: String,
        ): DirectMessageListResponse = DirectMessageListResponse(emptyList(), hasMore = false)

        override suspend fun getDirectReadCursor(peerIdentity: String, bearerToken: String): DirectReadCursorResponse =
            directCursorResponse

        override suspend fun putDirectReadCursor(
            peerIdentity: String,
            request: SetReadCursorRequest,
            bearerToken: String,
        ): DirectReadCursorResponse {
            putDirectCursorCalls.add(peerIdentity to request.lastReadMessageId)
            return directCursorResponse
        }
    }
}
