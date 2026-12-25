package com.mumbo.feature.channels

import com.mumbo.core.network.Channel
import com.mumbo.core.network.ChannelReadCursorsResponse
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateMessageRequest
import com.mumbo.core.network.CreateTokenRequest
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
        assertEquals(0.72f, vm.uiState.value.localInputMonitorLevel, 0.001f)
        assertEquals(-16.8f, vm.uiState.value.localInputMonitorDbfs, 0.001f)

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

    private class FakeSyncApiClient : MumboControlPlaneClient {
        val sseEvents = MutableSharedFlow<PublicEvent>(extraBufferCapacity = 32)
        val sseTokensSeen = mutableListOf<String?>()
        val historyCalls = mutableListOf<String>()
        var pendingChannelsGate: CompletableDeferred<List<Channel>>? = null
        var pendingHistoryGate: CompletableDeferred<MessageListResponse>? = null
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
        ): ReadCursorDto = ReadCursorDto("maya", channelId, request.lastReadMessageId, 1L, 0, "2026-12-25T12:00:00Z")

        override suspend fun getChannelReadCursors(channelId: String, bearerToken: String): ChannelReadCursorsResponse =
            ChannelReadCursorsResponse(channelId, emptyList(), 0)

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
        ): DirectReadCursorResponse = directCursorResponse
    }
}
