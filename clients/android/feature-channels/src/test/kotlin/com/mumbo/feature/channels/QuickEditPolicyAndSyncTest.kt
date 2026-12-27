package com.mumbo.feature.channels

import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.DirectConversation
import com.mumbo.core.network.DirectConversationListResponse
import com.mumbo.core.network.DirectMessageListResponse
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.MessageDto
import com.mumbo.core.network.MessageListResponse
import com.mumbo.core.network.MessageMutationResponse
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.UpdateMessageRequest
import com.mumbo.core.voice.FakeVoiceTransport
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.test.StandardTestDispatcher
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
class QuickEditPolicyAndSyncTest {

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
    fun `shouldAdvancePublicEventId returns false for direct_message_updated and true for message_updated`() {
        assertFalse(
            MentionsAndDmPolicy.shouldAdvancePublicEventId(
                eventType = PublicEvent.TYPE_DIRECT_MESSAGE_UPDATED,
                frameId = "0",
                eventId = 0L,
            ),
        )
        assertFalse(
            MentionsAndDmPolicy.shouldAdvancePublicEventId(
                eventType = PublicEvent.TYPE_DIRECT_MESSAGE_UPDATED,
                frameId = "99",
                eventId = 99L,
            ),
        )
        assertTrue(
            MentionsAndDmPolicy.shouldAdvancePublicEventId(
                eventType = PublicEvent.TYPE_MESSAGE_UPDATED,
                frameId = "15",
                eventId = 15L,
            ),
        )
    }

    @Test
    fun `mergeChannelMessages prefers newer editedAt and preserves edited state over stale payload`() {
        val original = ChannelChatMessage(
            id = "msg-1",
            channelId = "general",
            senderId = "alice",
            senderName = "Alice",
            body = "v1",
            timestampLabel = "12:00",
            isLocal = true,
            seq = 10L,
            timestampEpochMs = 1_700_000_000_000L,
            mentionIdentities = listOf("bob"),
            mentionAll = true,
        )
        val editedV2 = original.copy(
            body = "v2",
            mentionIdentities = emptyList(),
            mentionAll = false,
            editedAt = "2026-12-27T12:01:00Z",
        )
        val editedV3 = editedV2.copy(
            body = "v3",
            editedAt = "2026-12-27T12:01:00.500Z",
        )

        val afterV2 = ReadReceiptPolicy.mergeChannelMessages(listOf(original), listOf(editedV2))
        assertEquals(1, afterV2.size)
        assertEquals("v2", afterV2[0].body)
        assertEquals("2026-12-27T12:01:00Z", afterV2[0].editedAt)
        assertTrue(afterV2[0].mentionIdentities.isEmpty())
        assertFalse(afterV2[0].mentionAll)

        // Stale unedited payload must not overwrite edited record.
        val afterStale = ReadReceiptPolicy.mergeChannelMessages(afterV2, listOf(original))
        assertEquals("v2", afterStale[0].body)
        assertEquals("2026-12-27T12:01:00Z", afterStale[0].editedAt)

        // Sub-second newer edit replaces older same-second edit.
        val afterV3 = ReadReceiptPolicy.mergeChannelMessages(afterV2, listOf(editedV3))
        assertEquals("v3", afterV3[0].body)
        assertEquals("2026-12-27T12:01:00.500Z", afterV3[0].editedAt)

        // Older sub-second edit must not regress v3.
        val afterOlderV2 = ReadReceiptPolicy.mergeChannelMessages(afterV3, listOf(editedV2))
        assertEquals("v3", afterOlderV2[0].body)
    }

    @Test
    fun `resolveLatestEditableMessage skips others deleted system unsent and blank messages`() {
        val messages = listOf(
            msg("m1", senderId = "alice", body = "oldest valid"),
            msg("m2", senderId = "alice", body = "   ", attachmentIds = listOf("att_0123456789abcdef0123456789abcdef")),
            msg("m3", senderId = "alice", body = "deleted", deletedAt = "2026-12-27T12:02:00Z"),
            msg("m4", senderId = "alice", body = "system", isSystem = true),
            msg("m5", senderId = "alice", body = "sending", deliveryState = MessageDeliveryState.SENDING),
            msg("m6", senderId = "alice", body = "failed", deliveryState = MessageDeliveryState.FAILED),
            msg("m7", senderId = "bob", body = "other user"),
        )
        assertEquals("m1", MentionsAndDmPolicy.resolveLatestEditableMessage(messages, "alice")?.id)
        assertEquals("m7", MentionsAndDmPolicy.resolveLatestEditableMessage(messages, "bob")?.id)
        assertNull(MentionsAndDmPolicy.resolveLatestEditableMessage(messages, "carol"))
        assertNull(MentionsAndDmPolicy.resolveLatestEditableMessage(messages, null))
        assertNull(MentionsAndDmPolicy.resolveLatestEditableMessage(messages, "   "))
    }

    @Test
    fun `shouldSubmitMessageEdit skips unchanged trimmed body`() {
        assertFalse(MentionsAndDmPolicy.shouldSubmitMessageEdit("hello", "hello"))
        assertFalse(MentionsAndDmPolicy.shouldSubmitMessageEdit("  hello  ", "hello"))
        assertTrue(MentionsAndDmPolicy.shouldSubmitMessageEdit("hello!", "hello"))
    }

    @Test
    fun `resolveComposerQuickEditKeyAction enforces IME then mention then UpArrow then caret and Escape`() {
        // 1. IME composition always wins.
        assertEquals(
            ComposerQuickEditKeyAction.PASS_THROUGH,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.DIRECTION_UP,
                isImeComposing = true,
                isMentionPopoverOpen = true,
                hasModifierKeys = false,
                draftIsEmpty = true,
                hasPendingAttachments = false,
                isEditing = false,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )
        assertEquals(
            ComposerQuickEditKeyAction.PASS_THROUGH,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.ESCAPE,
                isImeComposing = true,
                isMentionPopoverOpen = false,
                hasModifierKeys = false,
                draftIsEmpty = false,
                hasPendingAttachments = false,
                isEditing = true,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )

        // 2. Mention popover beats quick edit and edit cancel.
        assertEquals(
            ComposerQuickEditKeyAction.MENTION_POPOVER_UP,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.DIRECTION_UP,
                isImeComposing = false,
                isMentionPopoverOpen = true,
                hasModifierKeys = false,
                draftIsEmpty = true,
                hasPendingAttachments = false,
                isEditing = false,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )
        assertEquals(
            ComposerQuickEditKeyAction.MENTION_POPOVER_DISMISS,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.ESCAPE,
                isImeComposing = false,
                isMentionPopoverOpen = true,
                hasModifierKeys = false,
                draftIsEmpty = false,
                hasPendingAttachments = false,
                isEditing = true,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )

        // 3. Up-Arrow quick edit fires only when all guards pass.
        assertEquals(
            ComposerQuickEditKeyAction.START_QUICK_EDIT,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.DIRECTION_UP,
                isImeComposing = false,
                isMentionPopoverOpen = false,
                hasModifierKeys = false,
                draftIsEmpty = true,
                hasPendingAttachments = false,
                isEditing = false,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )
        assertEquals(
            ComposerQuickEditKeyAction.PASS_THROUGH,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.DIRECTION_UP,
                isImeComposing = false,
                isMentionPopoverOpen = false,
                hasModifierKeys = true,
                draftIsEmpty = true,
                hasPendingAttachments = false,
                isEditing = false,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )
        assertEquals(
            ComposerQuickEditKeyAction.PASS_THROUGH,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.DIRECTION_UP,
                isImeComposing = false,
                isMentionPopoverOpen = false,
                hasModifierKeys = false,
                draftIsEmpty = false,
                hasPendingAttachments = false,
                isEditing = false,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )
        assertEquals(
            ComposerQuickEditKeyAction.PASS_THROUGH,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.DIRECTION_UP,
                isImeComposing = false,
                isMentionPopoverOpen = false,
                hasModifierKeys = false,
                draftIsEmpty = true,
                hasPendingAttachments = true,
                isEditing = false,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )
        assertEquals(
            ComposerQuickEditKeyAction.PASS_THROUGH,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.DIRECTION_UP,
                isImeComposing = false,
                isMentionPopoverOpen = false,
                hasModifierKeys = false,
                draftIsEmpty = true,
                hasPendingAttachments = false,
                isEditing = true,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )
        assertEquals(
            ComposerQuickEditKeyAction.PASS_THROUGH,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.DIRECTION_UP,
                isImeComposing = false,
                isMentionPopoverOpen = false,
                hasModifierKeys = false,
                draftIsEmpty = true,
                hasPendingAttachments = false,
                isEditing = false,
                isReplying = true,
                canEditLastMessage = true,
            ),
        )

        // 4. Down arrow never starts quick edit.
        assertEquals(
            ComposerQuickEditKeyAction.PASS_THROUGH,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.DIRECTION_DOWN,
                isImeComposing = false,
                isMentionPopoverOpen = false,
                hasModifierKeys = false,
                draftIsEmpty = true,
                hasPendingAttachments = false,
                isEditing = false,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )

        // 5. Escape cancels active edit and keeps focus.
        assertEquals(
            ComposerQuickEditKeyAction.CANCEL_EDIT_KEEP_FOCUS,
            MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                key = ComposerQuickEditKey.ESCAPE,
                isImeComposing = false,
                isMentionPopoverOpen = false,
                hasModifierKeys = false,
                draftIsEmpty = false,
                hasPendingAttachments = false,
                isEditing = true,
                isReplying = false,
                canEditLastMessage = true,
            ),
        )
    }

    @Test
    fun `ViewModel optimistic edit rolls back on failure and refreshes on 409 message_deleted`() = runTest {
        val fakeApi = FakeEditApiClient()
        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://example.invalid",
            identity = "alice",
            displayName = "Alice",
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { fakeApi },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        vm.joinChannel(fakeApi.channels.first())
        advanceUntilIdle()

        // 1. Successful edit updates body and editedAt.
        val deferredOk = CompletableDeferred<MessageMutationResponse>()
        fakeApi.nextChannelEditResult = { deferredOk.await() }
        var okResult: Pair<Boolean, Boolean>? = null
        vm.editChannelMessage(
            channelId = "general",
            messageId = "msg-1",
            rawBody = "updated text",
            mentionIdentities = emptyList(),
            mentionAll = false,
            onResult = { ok, conflict -> okResult = ok to conflict },
        )
        assertEquals(
            "updated text",
            vm.uiState.value.chatMessagesByChannel["general"]?.first { it.id == "msg-1" }?.body,
        )
        deferredOk.complete(
            MessageMutationResponse(
                message = MessageDto(
                    id = "msg-1",
                    seq = 1L,
                    scope = "channel",
                    channelId = "general",
                    senderIdentity = "alice",
                    senderDisplayName = "Alice",
                    body = "updated text",
                    createdAt = "2026-12-27T12:00:00Z",
                    editedAt = "2026-12-27T12:01:00Z",
                ),
            ),
        )
        advanceUntilIdle()
        val confirmed = vm.uiState.value.chatMessagesByChannel["general"]?.first { it.id == "msg-1" }
        assertEquals("updated text", confirmed?.body)
        assertEquals("2026-12-27T12:01:00Z", confirmed?.editedAt)
        assertEquals(true to false, okResult)

        // 2. Unchanged edit skips PATCH.
        val callsBeforeNoOp = fakeApi.channelEditCalls
        var noOpResult: Pair<Boolean, Boolean>? = null
        vm.editChannelMessage(
            channelId = "general",
            messageId = "msg-1",
            rawBody = "  updated text  ",
            onResult = { ok, conflict -> noOpResult = ok to conflict },
        )
        advanceUntilIdle()
        assertEquals(callsBeforeNoOp, fakeApi.channelEditCalls)
        assertEquals(true to false, noOpResult)

        // 3. Failure rolls back snapshot and reports non-deleted conflict.
        fakeApi.nextChannelEditResult = { throw MumboApiException.HttpError(500, "internal", "boom") }
        var failResult: Pair<Boolean, Boolean>? = null
        vm.editChannelMessage(
            channelId = "general",
            messageId = "msg-1",
            rawBody = "will fail",
            onResult = { ok, conflict -> failResult = ok to conflict },
        )
        advanceUntilIdle()
        val rolledBack = vm.uiState.value.chatMessagesByChannel["general"]?.first { it.id == "msg-1" }
        assertEquals("updated text", rolledBack?.body)
        assertEquals(false to false, failResult)
        assertEquals(FeedbackType.Error, vm.uiState.value.feedback?.type)

        // 4. 409 message_deleted rolls back, reports conflict=true, and refreshes channel history.
        val historyBefore = fakeApi.channelHistoryCalls
        fakeApi.nextChannelEditResult = {
            throw MumboApiException.HttpError(409, "message_deleted", "deleted")
        }
        var deletedResult: Pair<Boolean, Boolean>? = null
        vm.editChannelMessage(
            channelId = "general",
            messageId = "msg-1",
            rawBody = "after delete",
            onResult = { ok, conflict -> deletedResult = ok to conflict },
        )
        advanceUntilIdle()
        assertEquals(false to true, deletedResult)
        assertTrue(fakeApi.channelHistoryCalls > historyBefore)
        vm.disconnectFromServer()
        advanceUntilIdle()
    }

    @Test
    fun `ViewModel direct message edit rolls back with generic error and refreshes on 409`() = runTest {
        val fakeApi = FakeEditApiClient()
        fakeApi.dmMessages = listOf(
            MessageDto(
                id = "dm-self",
                seq = 2L,
                scope = "direct",
                senderIdentity = "alice",
                recipientIdentity = "bob",
                senderDisplayName = "Alice",
                body = "my dm",
                createdAt = "2026-12-27T12:00:00Z",
            ),
        )
        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://example.invalid",
            identity = "alice",
            displayName = "Alice",
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { fakeApi },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        vm.joinChannel(fakeApi.channels.first())
        advanceUntilIdle()
        vm.openDirectConversation("bob", "Bob")
        advanceUntilIdle()

        fakeApi.nextDirectEditResult = {
            throw MumboApiException.HttpError(500, "internal", "secret-peer-body")
        }
        var failResult: Pair<Boolean, Boolean>? = null
        vm.editDirectMessage(
            peerIdentity = "bob",
            messageId = "dm-self",
            rawBody = "new private draft",
            onResult = { ok, conflict -> failResult = ok to conflict },
        )
        advanceUntilIdle()
        assertEquals(false to false, failResult)
        assertEquals(
            "my dm",
            vm.uiState.value.directMessagesByPeer["bob"]?.first { it.id == "dm-self" }?.body,
        )
        assertFalse(vm.uiState.value.feedback?.message.orEmpty().contains("secret-peer-body"))

        val dmHistoryBefore = fakeApi.dmHistoryCalls
        fakeApi.nextDirectEditResult = {
            throw MumboApiException.HttpError(409, "message_deleted", "deleted")
        }
        var deletedResult: Pair<Boolean, Boolean>? = null
        vm.editDirectMessage(
            peerIdentity = "bob",
            messageId = "dm-self",
            rawBody = "after delete",
            onResult = { ok, conflict -> deletedResult = ok to conflict },
        )
        advanceUntilIdle()
        assertEquals(false to true, deletedResult)
        assertTrue(fakeApi.dmHistoryCalls > dmHistoryBefore)
        vm.disconnectFromServer()
        advanceUntilIdle()
    }

    @Test
    fun `SSE message_updated and direct_message_updated update in place without unread bumps`() = runTest {
        val fakeApi = FakeEditApiClient()
        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://example.invalid",
            identity = "alice",
            displayName = "Alice",
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { fakeApi },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        vm.joinChannel(fakeApi.channels.first())
        advanceUntilIdle()
        vm.openDirectConversation("bob", "Bob")
        advanceUntilIdle()

        val initialChannelUnread = vm.uiState.value.unreadCountsByChannel["general"] ?: 0
        val initialMentionUnread = vm.uiState.value.mentionUnreadCountsByChannel["general"] ?: 0
        val initialDmUnread = vm.uiState.value.directUnreadCountsByPeer["bob"] ?: 0

        fakeApi.events.emit(
            PublicEvent(
                id = 20L,
                timestamp = "2026-12-27T12:05:00Z",
                type = PublicEvent.TYPE_MESSAGE_UPDATED,
                channelId = "general",
                message = MessageDto(
                    id = "msg-1",
                    seq = 1L,
                    scope = "channel",
                    channelId = "general",
                    senderIdentity = "alice",
                    senderDisplayName = "Alice",
                    body = "sse edited channel",
                    createdAt = "2026-12-27T12:00:00Z",
                    editedAt = "2026-12-27T12:05:00Z",
                ),
            ),
        )
        // Authorized DM edit updates in place and preview updates without unread bump.
        fakeApi.events.emit(
            PublicEvent(
                id = 0L,
                timestamp = "2026-12-27T12:06:00Z",
                type = PublicEvent.TYPE_DIRECT_MESSAGE_UPDATED,
                identity = "bob",
                message = MessageDto(
                    id = "dm-1",
                    seq = 1L,
                    scope = "direct",
                    senderIdentity = "bob",
                    recipientIdentity = "alice",
                    senderDisplayName = "Bob",
                    body = "sse edited dm",
                    createdAt = "2026-12-27T12:00:00Z",
                    editedAt = "2026-12-27T12:06:00Z",
                ),
            ),
        )
        // Unauthorized third-party DM edit is silently dropped.
        fakeApi.events.emit(
            PublicEvent(
                id = 0L,
                timestamp = "2026-12-27T12:07:00Z",
                type = PublicEvent.TYPE_DIRECT_MESSAGE_UPDATED,
                identity = "eve",
                message = MessageDto(
                    id = "dm-1",
                    seq = 1L,
                    scope = "direct",
                    senderIdentity = "eve",
                    recipientIdentity = "bob",
                    body = "hijacked",
                    editedAt = "2026-12-27T12:07:00Z",
                ),
            ),
        )
        advanceUntilIdle()

        assertEquals(
            "sse edited channel",
            vm.uiState.value.chatMessagesByChannel["general"]?.first { it.id == "msg-1" }?.body,
        )
        assertEquals(
            "sse edited dm",
            vm.uiState.value.directMessagesByPeer["bob"]?.first { it.id == "dm-1" }?.body,
        )
        assertEquals(
            "sse edited dm",
            vm.uiState.value.directConversations.firstOrNull { it.peerIdentity == "bob" }?.lastMessagePreview,
        )
        assertEquals(initialChannelUnread, vm.uiState.value.unreadCountsByChannel["general"] ?: 0)
        assertEquals(initialMentionUnread, vm.uiState.value.mentionUnreadCountsByChannel["general"] ?: 0)
        assertEquals(initialDmUnread, vm.uiState.value.directUnreadCountsByPeer["bob"] ?: 0)
        vm.disconnectFromServer()
        advanceUntilIdle()
    }

    private fun msg(
        id: String,
        senderId: String,
        body: String,
        isSystem: Boolean = false,
        deliveryState: MessageDeliveryState = MessageDeliveryState.SENT,
        deletedAt: String? = null,
        attachmentIds: List<String> = emptyList(),
    ): ChannelChatMessage = ChannelChatMessage(
        id = id,
        channelId = "general",
        senderId = senderId,
        senderName = senderId,
        body = body,
        timestampLabel = "12:00",
        isLocal = senderId == "alice",
        isSystem = isSystem,
        attachmentIds = attachmentIds,
        deliveryState = deliveryState,
        seq = 1L,
        deletedAt = deletedAt,
    )

    private class FakeEditApiClient : MumboControlPlaneClient {
        val events = MutableSharedFlow<PublicEvent>(extraBufferCapacity = 16)
        val channels = listOf(
            Channel(
                id = "general",
                name = "General",
                roomName = "mumbo-general",
                createdAt = "2026-12-27T12:00:00Z",
            ),
        )
        var channelEditCalls = 0
        var channelHistoryCalls = 0
        var dmHistoryCalls = 0
        var dmMessages: List<MessageDto> = listOf(
            MessageDto(
                id = "dm-1",
                seq = 1L,
                scope = "direct",
                senderIdentity = "bob",
                recipientIdentity = "alice",
                senderDisplayName = "Bob",
                body = "original dm",
                createdAt = "2026-12-27T12:00:00Z",
            ),
        )
        var nextChannelEditResult: suspend () -> MessageMutationResponse = {
            throw UnsupportedOperationException()
        }
        var nextDirectEditResult: suspend () -> MessageMutationResponse = {
            throw UnsupportedOperationException()
        }

        override suspend fun healthz(): HealthResponse = HealthResponse("ok")

        override suspend fun getServerInfo(): ServerInfo = ServerInfo(
            name = "Test",
            version = "1.0.0",
            protocolVersion = "1",
            livekitUrl = "wss://live.example.invalid",
            rootChannelId = "general",
            channelCount = 1,
        )

        override suspend fun listChannels(): List<Channel> = channels

        override suspend fun createChannel(request: CreateChannelRequest): Channel =
            throw UnsupportedOperationException()

        override suspend fun deleteChannel(id: String) = Unit

        override suspend fun createChannelToken(
            channelId: String,
            request: CreateTokenRequest,
        ): JoinTokenResponse = JoinTokenResponse(
            url = "wss://live.example.invalid",
            token = "tok-123",
            channelId = channelId,
            roomName = "mumbo-$channelId",
            identity = request.identity,
            displayName = request.displayName,
            expiresAt = "2026-12-31T00:00:00Z",
        )

        override suspend fun listPresence(): List<PresenceParticipant> = emptyList()

        override fun streamEvents(
            lastEventId: String?,
            types: List<String>,
            bearerToken: String?,
        ): Flow<PublicEvent> = events

        override suspend fun listChannelMessages(
            channelId: String,
            before: String?,
            limit: Int,
            joinToken: String?,
        ): MessageListResponse {
            channelHistoryCalls += 1
            return MessageListResponse(
                messages = listOf(
                    MessageDto(
                        id = "msg-1",
                        seq = 1L,
                        scope = "channel",
                        channelId = channelId,
                        senderIdentity = "alice",
                        senderDisplayName = "Alice",
                        body = "original text",
                        createdAt = "2026-12-27T12:00:00Z",
                    ),
                ),
            )
        }

        override suspend fun listDirectConversations(
            bearerToken: String,
            limit: Int?,
        ): DirectConversationListResponse = DirectConversationListResponse(
            conversations = listOf(
                DirectConversation(
                    peerIdentity = "bob",
                    peerDisplayName = "Bob",
                    lastMessageId = "dm-1",
                    lastMessageSeq = 1L,
                    lastMessagePreview = "original dm",
                    lastMessageSenderIdentity = "bob",
                    lastMessageAt = "2026-12-27T12:00:00Z",
                    unreadCount = 0,
                ),
            ),
        )

        override suspend fun listDirectMessages(
            peerIdentity: String,
            before: String?,
            limit: Int,
            bearerToken: String,
        ): DirectMessageListResponse {
            dmHistoryCalls += 1
            return DirectMessageListResponse(messages = dmMessages)
        }

        override suspend fun updateChannelMessage(
            channelId: String,
            messageId: String,
            request: UpdateMessageRequest,
            joinToken: String,
        ): MessageMutationResponse {
            channelEditCalls += 1
            return nextChannelEditResult()
        }

        override suspend fun updateDirectMessage(
            peerIdentity: String,
            messageId: String,
            request: UpdateMessageRequest,
            bearerToken: String,
        ): MessageMutationResponse {
            return nextDirectEditResult()
        }
    }
}
