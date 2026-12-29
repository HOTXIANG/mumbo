package com.mumbo.feature.channels

import androidx.compose.ui.graphics.Color
import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateMessageRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.DirectConversation
import com.mumbo.core.network.DirectConversationListResponse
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
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.SetReadCursorRequest
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.feature.channels.ui.DirectMessageTokens
import com.mumbo.feature.channels.ui.NeoMumbleTokens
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
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import kotlin.math.pow

@OptIn(ExperimentalCoroutinesApi::class)
class MentionsAndDirectMessagesTest {

    private val testDispatcher = StandardTestDispatcher()

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    // --- Pure mention parser & ranking tests ---

    @Test
    fun `extractActiveMentionQuery respects boundaries rejects emails and handles CJK and emoji`() {
        assertEquals(ActiveMentionQuery("", 0, 1), MentionsAndDmPolicy.extractActiveMentionQuery("@", 1))
        assertEquals(ActiveMentionQuery("ma", 4, 7), MentionsAndDmPolicy.extractActiveMentionQuery("Hey @ma", 7))
        assertEquals(ActiveMentionQuery("小明", 2, 5), MentionsAndDmPolicy.extractActiveMentionQuery("你好@小明", 5))
        assertEquals(ActiveMentionQuery("alex", 3, 8), MentionsAndDmPolicy.extractActiveMentionQuery("😀 @alex", 8))

        // Reject emails & word-attached @ symbols.
        assertNull(MentionsAndDmPolicy.extractActiveMentionQuery("alice@example.com", 17))
        assertNull(MentionsAndDmPolicy.extractActiveMentionQuery("foo.bar@baz", 11))
        assertNull(MentionsAndDmPolicy.extractActiveMentionQuery("user_1@host", 11))
        assertNull(MentionsAndDmPolicy.extractActiveMentionQuery("test+tag@host", 13))
        assertNull(MentionsAndDmPolicy.extractActiveMentionQuery("a%b@host", 8))
    }

    @Test
    fun `filterMentionCandidates pins all first hides all in DM excludes self and ranks properly`() {
        val candidates = listOf(
            MentionCandidate(identity = "jordan", displayName = "Jordan", isInActiveChannel = true, isOnline = true),
            MentionCandidate(identity = "noah", displayName = "Noah", isRecentSender = true),
            MentionCandidate(identity = "alex", displayName = "Alex", isOnline = true),
            MentionCandidate(identity = "maya", displayName = "Maya", isInActiveChannel = true, isOnline = true),
        )

        val channelResults = MentionsAndDmPolicy.filterMentionCandidates(
            candidates = candidates,
            query = "",
            includeAll = true,
            selfIdentity = "jordan",
            isChineseLocale = false,
        )
        assertEquals(listOf("all", "maya", "alex", "noah"), channelResults.map { it.identity })

        val dmResults = MentionsAndDmPolicy.filterMentionCandidates(
            candidates = candidates,
            query = "",
            includeAll = false,
            selfIdentity = "jordan",
            isChineseLocale = false,
        )
        assertFalse(dmResults.any { it.isAll })
        assertEquals(listOf("maya", "alex", "noah"), dmResults.map { it.identity })

        val zhAll = MentionsAndDmPolicy.filterMentionCandidates(
            candidates = candidates,
            query = "所有",
            includeAll = true,
            selfIdentity = "jordan",
            isChineseLocale = true,
        )
        assertEquals(1, zhAll.size)
        assertTrue(zhAll.single().isAll)
    }

    @Test
    fun `tokenizeMessageMentions guarantees exact reconstruction longest prefix and gates mentionAll`() {
        val body = "Hi @alex_chen and @alex, cc alice@example.com plus @all!"
        val tokensWithAll = MentionsAndDmPolicy.tokenizeMessageMentions(
            body = body,
            mentionIdentities = listOf("alex", "alex_chen"),
            mentionAll = true,
            displayNameLookup = { id -> if (id == "alex_chen") "Alex Chen" else "Alex" },
        )
        assertEquals(body, tokensWithAll.joinToString("") { it.raw })
        val userTokens = tokensWithAll.filterIsInstance<MentionToken.MentionUser>()
        assertEquals(listOf("alex_chen", "alex"), userTokens.map { it.identity })
        assertEquals(1, tokensWithAll.count { it is MentionToken.MentionAll })

        val tokensWithoutAll = MentionsAndDmPolicy.tokenizeMessageMentions(
            body = body,
            mentionIdentities = listOf("alex", "alex_chen"),
            mentionAll = false,
        )
        assertEquals(body, tokensWithoutAll.joinToString("") { it.raw })
        assertEquals(0, tokensWithoutAll.count { it is MentionToken.MentionAll })
    }

    @Test
    fun `extractSubmittedMentions prevents phantom mentions and coerces mention_all false on DM`() {
        val (channelIds, channelAll) = MentionsAndDmPolicy.extractSubmittedMentions(
            body = "Looping in @maya and @all",
            selectedIdentities = listOf("maya", "ghost", "maya", "all"),
            isDirectMessage = false,
        )
        assertEquals(listOf("maya"), channelIds)
        assertTrue(channelAll)

        val (dmIds, dmAll) = MentionsAndDmPolicy.extractSubmittedMentions(
            body = "Hey @maya and @all",
            selectedIdentities = listOf("maya"),
            isDirectMessage = true,
        )
        assertEquals(listOf("maya"), dmIds)
        assertFalse(dmAll)
    }

    @Test
    fun `isAuthorizedDirectMessageEvent fails closed on third-party self-self and wrong scope`() {
        val nowIso = isoOffset(System.currentTimeMillis(), 0L)
        val valid = MessageDto(
            id = "dm_1",
            seq = 1L,
            scope = "direct",
            senderIdentity = "maya",
            recipientIdentity = "jordan",
            body = "hi",
            createdAt = nowIso,
        )
        val thirdParty = valid.copy(senderIdentity = "maya", recipientIdentity = "alex")
        val selfToSelf = valid.copy(senderIdentity = "jordan", recipientIdentity = "jordan")
        val wrongScope = valid.copy(scope = "channel")

        assertTrue(MentionsAndDmPolicy.isAuthorizedDirectMessageEvent(valid, "jordan"))
        assertFalse(MentionsAndDmPolicy.isAuthorizedDirectMessageEvent(thirdParty, "jordan"))
        assertFalse(MentionsAndDmPolicy.isAuthorizedDirectMessageEvent(selfToSelf, "jordan"))
        assertFalse(MentionsAndDmPolicy.isAuthorizedDirectMessageEvent(wrongScope, "jordan"))
        assertFalse(MentionsAndDmPolicy.isAuthorizedDirectMessageEvent(valid, null))
    }

    @Test
    fun `isMessageMentioningUser excludes self ignored and DM mentionAll`() {
        val incomingAll = ChannelChatMessage(
            id = "m1",
            channelId = "lobby",
            senderId = "maya",
            senderName = "Maya",
            body = "@all",
            timestampLabel = "12:00",
            mentionAll = true,
        )
        assertTrue(MentionsAndDmPolicy.isMessageMentioningUser(incomingAll, "jordan"))
        assertFalse(MentionsAndDmPolicy.isMessageMentioningUser(incomingAll, "jordan", ignoredIdentities = setOf("maya")))
        assertFalse(MentionsAndDmPolicy.isMessageMentioningUser(incomingAll, "jordan", isDirectMessage = true))
        assertFalse(MentionsAndDmPolicy.isMessageMentioningUser(incomingAll.copy(isLocal = true), "jordan"))
        assertEquals("@", MentionsAndDmPolicy.formatMentionBadge(1))
        assertNull(MentionsAndDmPolicy.formatMentionBadge(0))
    }

    @Test
    fun `preview sorting and relative time helpers use relative timestamps`() {
        val nowMs = System.currentTimeMillis()
        assertEquals("[Image]", MentionsAndDmPolicy.formatDirectMessagePreview("   ", attachmentCount = 2))
        assertEquals("Hello world", MentionsAndDmPolicy.formatDirectMessagePreview("Hello   \n world", attachmentCount = 0))
        assertEquals("2m", MentionsAndDmPolicy.formatRelativeTime(isoOffset(nowMs, -120_000L), nowEpochMs = nowMs, isChineseLocale = false))
        assertEquals("1h", MentionsAndDmPolicy.formatRelativeTime(isoOffset(nowMs, -3_600_000L), nowEpochMs = nowMs, isChineseLocale = false))
        assertEquals("3d", MentionsAndDmPolicy.formatRelativeTime(isoOffset(nowMs, -3 * 86_400_000L), nowEpochMs = nowMs, isChineseLocale = false))

        val older = DirectConversation(
            peerIdentity = "b",
            lastMessageId = "1",
            lastMessageSeq = 1L,
            lastMessagePreview = "old",
            lastMessageSenderIdentity = "b",
            lastMessageAt = isoOffset(nowMs, -300_000L),
        )
        val newerB = older.copy(peerIdentity = "z", lastMessageAt = isoOffset(nowMs, -60_000L))
        val newerA = older.copy(peerIdentity = "a", lastMessageAt = isoOffset(nowMs, -60_000L))
        val sorted = MentionsAndDmPolicy.sortDirectConversations(listOf(older, newerB, newerA))
        assertEquals(listOf("a", "z", "b"), sorted.map { it.peerIdentity })
    }

    // --- ViewModel integration tests ---

    @Test
    fun `ViewModel drops third-party DM isolates channels sorts inbox and tracks mention badges`() = runTest {
        val fakeApi = FakeMentionDmApiClient()
        val fakeVoice = FakeVoiceTransport()
        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://mumbo.example.test",
            identity = "jordan",
            displayName = "Jordan",
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )

        vm.connectToServer(bookmark)
        advanceUntilIdle()
        val lobby = Channel(id = "lobby", parentId = "root", name = "Lobby", roomName = "r-lobby", createdAt = isoOffset(System.currentTimeMillis(), -3_600_000L))
        vm.joinChannel(lobby)
        advanceUntilIdle()

        val nowMs = System.currentTimeMillis()
        // 1. Third-party DM must be silently dropped.
        fakeApi.events.emit(
            PublicEvent(
                id = 0L,
                timestamp = isoOffset(nowMs, -10_000L),
                type = PublicEvent.TYPE_DIRECT_MESSAGE_CREATED,
                message = MessageDto(
                    id = "dm_3p",
                    seq = 1L,
                    scope = "direct",
                    senderIdentity = "maya",
                    recipientIdentity = "alex",
                    body = "not for jordan",
                    createdAt = isoOffset(nowMs, -10_000L),
                ),
            ),
        )
        // 2. Authorized DM arrives -> must NOT leak into channel timeline.
        fakeApi.events.emit(
            PublicEvent(
                id = 0L,
                timestamp = isoOffset(nowMs, -5_000L),
                type = PublicEvent.TYPE_DIRECT_MESSAGE_CREATED,
                message = MessageDto(
                    id = "dm_maya_1",
                    seq = 2L,
                    scope = "direct",
                    senderIdentity = "maya",
                    senderDisplayName = "Maya Lin",
                    recipientIdentity = "jordan",
                    body = "",
                    attachmentIds = listOf("att_0123456789abcdef0123456789abcdef"),
                    createdAt = isoOffset(nowMs, -5_000L),
                ),
            ),
        )
        // 3. Direct message erroneously emitted as message_created must also be filtered out.
        fakeApi.events.emit(
            PublicEvent(
                id = 50L,
                timestamp = isoOffset(nowMs, -4_000L),
                type = PublicEvent.TYPE_MESSAGE_CREATED,
                channelId = "lobby",
                message = MessageDto(
                    id = "leak_1",
                    seq = 50L,
                    scope = "direct",
                    senderIdentity = "maya",
                    recipientIdentity = "jordan",
                    body = "must not leak",
                    createdAt = isoOffset(nowMs, -4_000L),
                ),
            ),
        )
        // 4. Mention arrives in lobby while user is viewing CHANNELS tab -> increments @ badge + feedback.
        fakeApi.events.emit(
            PublicEvent(
                id = 51L,
                timestamp = isoOffset(nowMs, -3_000L),
                type = PublicEvent.TYPE_MESSAGE_CREATED,
                channelId = "lobby",
                message = MessageDto(
                    id = "m_51",
                    seq = 51L,
                    scope = "channel",
                    channelId = "lobby",
                    senderIdentity = "alex",
                    senderDisplayName = "Alex",
                    body = "Hey @jordan ping!",
                    mentionIdentities = listOf("jordan"),
                    createdAt = isoOffset(nowMs, -3_000L),
                ),
            ),
        )
        advanceUntilIdle()

        val state = vm.uiState.value
        assertTrue(state.directMessagesByPeer["alex"].isNullOrEmpty())
        assertEquals(1, state.directMessagesByPeer["maya"]?.size)
        assertEquals("[Image]", state.directConversations.firstOrNull { it.peerIdentity == "maya" }?.lastMessagePreview)
        assertEquals(1, state.unreadCountForDirectPeer("maya"))
        assertFalse(state.chatMessagesByChannel["lobby"].orEmpty().any { it.id == "dm_maya_1" || it.id == "leak_1" })
        assertEquals(1, state.mentionUnreadCountForChannel("lobby"))
        assertTrue(state.feedback?.message?.contains("mentioned you") == true)

        // Switching to Messages clears @ unread badge for lobby.
        vm.setActiveTab(ChannelTab.MESSAGES)
        assertEquals(0, vm.uiState.value.mentionUnreadCountForChannel("lobby"))

        // Opening and closing DM preserves LiveKit voice room (`activeChannelId == "lobby"`).
        vm.openDirectConversation("maya", "Maya Lin")
        advanceUntilIdle()
        assertEquals("maya", vm.uiState.value.activeDirectPeer)
        assertEquals("lobby", vm.uiState.value.activeChannelId)

        // Sending DM coerces mentionAll = false and uses generic error on failure.
        fakeApi.failNextSendDm = true
        vm.sendDirectMessage("secret-dm-body @all", mentionIdentities = listOf("maya"))
        advanceUntilIdle()
        assertNotNull(fakeApi.lastSentDmRequest)
        assertFalse(fakeApi.lastSentDmRequest!!.mentionAll)
        assertEquals(MentionsAndDmPolicy.GENERIC_DM_SEND_ERROR, vm.uiState.value.feedback?.message)
        assertFalse(vm.uiState.value.feedback?.message?.contains("secret-dm-body") == true)

        vm.closeDirectConversation()
        assertNull(vm.uiState.value.activeDirectPeer)
        assertEquals("lobby", vm.uiState.value.activeChannelId)

        // Disconnect wipes ALL DM inbox, threads, cursors, and mention counts.
        vm.disconnectFromServer()
        advanceUntilIdle()
        val afterDisconnect = vm.uiState.value
        assertTrue(afterDisconnect.directConversations.isEmpty())
        assertTrue(afterDisconnect.directMessagesByPeer.isEmpty())
        assertTrue(afterDisconnect.directUnreadCountsByPeer.isEmpty())
        assertTrue(afterDisconnect.mentionUnreadCountsByChannel.isEmpty())
        assertNull(afterDisconnect.activeDirectPeer)
    }

    @Test
    fun `loadDirectConversations mutation generation guard prevents stale GET from overwriting SSE row`() = runTest {
        val fakeApi = FakeMentionDmApiClient()
        val fakeVoice = FakeVoiceTransport()
        val deferredInbox = CompletableDeferred<DirectConversationListResponse>()
        fakeApi.pendingConversationsResponse = deferredInbox

        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://mumbo.example.test",
            identity = "jordan",
            displayName = "Jordan",
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        val lobby = Channel(id = "lobby", parentId = "root", name = "Lobby", roomName = "r-lobby", createdAt = isoOffset(System.currentTimeMillis(), -3_600_000L))
        vm.joinChannel(lobby)
        // Let join complete and advance past post-join deferral so GET /api/v1/direct-messages is in-flight.
        testDispatcher.scheduler.advanceTimeBy(ChannelSessionViewModel.POST_JOIN_REFRESH_DELAY_MS)
        testDispatcher.scheduler.runCurrent()
        val nowMs = System.currentTimeMillis()
        fakeApi.events.emit(
            PublicEvent(
                id = 0L,
                timestamp = isoOffset(nowMs, -1_000L),
                type = PublicEvent.TYPE_DIRECT_MESSAGE_CREATED,
                message = MessageDto(
                    id = "dm_live_newer",
                    seq = 20L,
                    scope = "direct",
                    senderIdentity = "maya",
                    senderDisplayName = "Maya",
                    recipientIdentity = "jordan",
                    body = "fresh sse message",
                    createdAt = isoOffset(nowMs, -1_000L),
                ),
            ),
        )
        testDispatcher.scheduler.runCurrent()

        // Complete the stale GET with an older snapshot for maya.
        deferredInbox.complete(
            DirectConversationListResponse(
                conversations = listOf(
                    DirectConversation(
                        peerIdentity = "maya",
                        peerDisplayName = "Maya",
                        lastMessageId = "dm_stale_old",
                        lastMessageSeq = 5L,
                        lastMessagePreview = "stale old preview",
                        lastMessageSenderIdentity = "maya",
                        lastMessageAt = isoOffset(nowMs, -120_000L),
                        unreadCount = 0,
                    ),
                ),
            ),
        )
        advanceUntilIdle()

        val mayaConv = vm.uiState.value.directConversations.firstOrNull { it.peerIdentity == "maya" }
        assertNotNull(mayaConv)
        assertEquals("dm_live_newer", mayaConv!!.lastMessageId)
        assertEquals("fresh sse message", mayaConv.lastMessagePreview)
    }

    @Test
    fun `ignored sender and notifyChatMention toggle suppress mention unread and feedback`() = runTest {
        val fakeApi = FakeMentionDmApiClient()
        val fakeVoice = FakeVoiceTransport()
        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://mumbo.example.test",
            identity = "jordan",
            displayName = "Jordan",
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        val lobby = Channel(id = "lobby", parentId = "root", name = "Lobby", roomName = "r-lobby", createdAt = isoOffset(System.currentTimeMillis(), -3_600_000L))
        vm.joinChannel(lobby)
        advanceUntilIdle()

        vm.toggleIgnoreUser("spammer")
        vm.setNotifyChatMention(false)
        val nowIso = isoOffset(System.currentTimeMillis(), 0L)

        // Ignored user mention -> neither unread badge nor alert.
        fakeApi.events.emit(
            PublicEvent(
                id = 60L,
                timestamp = nowIso,
                type = PublicEvent.TYPE_MESSAGE_CREATED,
                channelId = "lobby",
                message = MessageDto(
                    id = "m_spam",
                    seq = 60L,
                    scope = "channel",
                    channelId = "lobby",
                    senderIdentity = "spammer",
                    body = "@all spam",
                    mentionAll = true,
                    createdAt = nowIso,
                ),
            ),
        )
        advanceUntilIdle()
        assertEquals(0, vm.uiState.value.mentionUnreadCountForChannel("lobby"))

        // Non-ignored mention with notifyChatMention=false -> badge increments, no mention toast.
        vm.dismissFeedback()
        fakeApi.events.emit(
            PublicEvent(
                id = 61L,
                timestamp = nowIso,
                type = PublicEvent.TYPE_MESSAGE_CREATED,
                channelId = "lobby",
                message = MessageDto(
                    id = "m_ok",
                    seq = 61L,
                    scope = "channel",
                    channelId = "lobby",
                    senderIdentity = "maya",
                    senderDisplayName = "Maya",
                    body = "Hi @jordan",
                    mentionIdentities = listOf("jordan"),
                    createdAt = nowIso,
                ),
            ),
        )
        advanceUntilIdle()
        assertEquals(1, vm.uiState.value.mentionUnreadCountForChannel("lobby"))
        assertNull(vm.uiState.value.feedback)
    }

    @Test
    fun `sendChatMessage rejects phantom mentionAll when body lacks @all token`() = runTest {
        val fakeApi = FakeMentionDmApiClient()
        val fakeVoice = FakeVoiceTransport()
        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://mumbo.example.test",
            identity = "jordan",
            displayName = "Jordan",
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        val lobby = Channel(
            id = "lobby",
            parentId = "root",
            name = "Lobby",
            roomName = "r-lobby",
            createdAt = isoOffset(System.currentTimeMillis(), -3_600_000L),
        )
        vm.joinChannel(lobby)
        advanceUntilIdle()

        vm.sendChatMessage("plain hello without token", mentionIdentities = listOf("ghost"), mentionAll = true)
        advanceUntilIdle()
        assertNotNull(fakeApi.lastSentChannelRequest)
        assertFalse(fakeApi.lastSentChannelRequest!!.mentionAll)
        assertTrue(fakeApi.lastSentChannelRequest!!.mentionIdentities.isEmpty())

        vm.sendChatMessage("heads up @all", mentionAll = false)
        advanceUntilIdle()
        assertTrue(fakeApi.lastSentChannelRequest!!.mentionAll)
    }

    @Test
    fun `in-flight loadDirectMessages does not overwrite live DM unread incremented by SSE`() = runTest {
        val fakeApi = FakeMentionDmApiClient()
        val fakeVoice = FakeVoiceTransport()
        val deferredMessages = CompletableDeferred<DirectMessageListResponse>()
        fakeApi.pendingDirectMessagesResponse = deferredMessages

        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://mumbo.example.test",
            identity = "jordan",
            displayName = "Jordan",
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = fakeVoice,
            apiClientFactory = { fakeApi },
            initialBookmarks = listOf(bookmark),
            ioDispatcher = testDispatcher,
        )
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        val lobby = Channel(
            id = "lobby",
            parentId = "root",
            name = "Lobby",
            roomName = "r-lobby",
            createdAt = isoOffset(System.currentTimeMillis(), -3_600_000L),
        )
        vm.joinChannel(lobby)
        advanceUntilIdle()

        // Start in-flight GET /api/v1/direct-messages/maya while NOT viewing maya's thread.
        vm.loadDirectMessages("maya")
        testDispatcher.scheduler.runCurrent()

        val nowIso = isoOffset(System.currentTimeMillis(), 0L)
        fakeApi.events.emit(
            PublicEvent(
                id = 0L,
                timestamp = nowIso,
                type = PublicEvent.TYPE_DIRECT_MESSAGE_CREATED,
                message = MessageDto(
                    id = "dm_live_1",
                    seq = 5L,
                    scope = "direct",
                    senderIdentity = "maya",
                    senderDisplayName = "Maya",
                    recipientIdentity = "jordan",
                    body = "new ping",
                    createdAt = nowIso,
                ),
            ),
        )
        testDispatcher.scheduler.runCurrent()
        assertEquals(1, vm.uiState.value.unreadCountForDirectPeer("maya"))

        // Complete the stale GET with unreadCount = 0; eventSequenceApplied guard must block overwrite.
        deferredMessages.complete(
            DirectMessageListResponse(
                messages = emptyList(),
                selfCursor = DirectReadCursor(
                    identity = "jordan",
                    peerIdentity = "maya",
                    lastReadMessageId = "dm_old_1",
                    lastReadSeq = 1L,
                    unreadCount = 0,
                ),
                peerCursor = PeerReadReceipt(
                    identity = "maya",
                    lastReadMessageId = "",
                ),
            ),
        )
        advanceUntilIdle()
        assertEquals(1, vm.uiState.value.unreadCountForDirectPeer("maya"))
    }

    @Test
    fun `DirectMessageTokens unread badge matches accessible Apple red palette and keeps back button unchanged`() {
        val lightRed = Color(0xFFD70015)
        val darkRed = Color(0xFFC62828)

        assertEquals(lightRed, DirectMessageTokens.UnreadBadgeFill)
        assertEquals(lightRed, DirectMessageTokens.unreadBadgeFill(isDark = false))
        assertEquals(darkRed, DirectMessageTokens.unreadBadgeFill(isDark = true))
        assertEquals(NeoMumbleTokens.LightPalette.unreadBadgeBackground, DirectMessageTokens.unreadBadgeFill(isDark = false))
        assertEquals(NeoMumbleTokens.DarkPalette.unreadBadgeBackground, DirectMessageTokens.unreadBadgeFill(isDark = true))

        val lightContrast = contrastRatio(DirectMessageTokens.UnreadBadgeContent, DirectMessageTokens.unreadBadgeFill(isDark = false))
        val darkContrast = contrastRatio(DirectMessageTokens.UnreadBadgeContent, DirectMessageTokens.unreadBadgeFill(isDark = true))
        assertTrue("Light DM unread badge contrast must be >= 4.5:1, was $lightContrast", lightContrast >= 4.5)
        assertTrue("Dark DM unread badge contrast must be >= 4.5:1, was $darkContrast", darkContrast >= 4.5)

        // Back-to-channel button colors must remain blue, not red.
        assertEquals(Color(0xFF1D4ED8), DirectMessageTokens.backButtonTextColor(isDark = false))
        assertEquals(Color(0xFF93C5FD), DirectMessageTokens.backButtonTextColor(isDark = true))
    }

    private fun srgbChannelToLinear(channel: Float): Double {
        val c = channel.toDouble().coerceIn(0.0, 1.0)
        return if (c <= 0.04045) c / 12.92 else ((c + 0.055) / 1.055).pow(2.4)
    }

    private fun relativeLuminance(color: Color): Double =
        0.2126 * srgbChannelToLinear(color.red) +
            0.7152 * srgbChannelToLinear(color.green) +
            0.0722 * srgbChannelToLinear(color.blue)

    private fun contrastRatio(foreground: Color, background: Color): Double {
        val l1 = relativeLuminance(foreground)
        val l2 = relativeLuminance(background)
        val lighter = maxOf(l1, l2)
        val darker = minOf(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    private class FakeMentionDmApiClient : MumboControlPlaneClient {
        val events = MutableSharedFlow<PublicEvent>(extraBufferCapacity = 32)
        var failNextSendDm: Boolean = false
        var lastSentDmRequest: CreateMessageRequest? = null
        var lastSentChannelRequest: CreateMessageRequest? = null
        var pendingConversationsResponse: CompletableDeferred<DirectConversationListResponse>? = null
        var pendingDirectMessagesResponse: CompletableDeferred<DirectMessageListResponse>? = null

        private val nowIso = isoOffset(System.currentTimeMillis(), -60_000L)
        private val lobby = Channel(
            id = "lobby",
            parentId = "root",
            name = "Lobby",
            roomName = "r-lobby",
            createdAt = nowIso,
        )

        override suspend fun healthz(): HealthResponse = HealthResponse("ok")

        override suspend fun getServerInfo(): ServerInfo = ServerInfo(
            name = "Test",
            version = "1.0",
            protocolVersion = "1",
            livekitUrl = "wss://sfu.example.test",
            rootChannelId = "lobby",
            channelCount = 1,
        )

        override suspend fun listChannels(): List<Channel> = listOf(lobby)
        override suspend fun listChannels(bearerToken: String?): List<Channel> = listOf(lobby)
        override suspend fun createChannel(request: CreateChannelRequest): Channel = lobby
        override suspend fun deleteChannel(id: String) {}
        override suspend fun createChannelToken(channelId: String, request: CreateTokenRequest): JoinTokenResponse =
            JoinTokenResponse(
                url = "wss://sfu.example.test",
                token = "join-jwt-123",
                channelId = channelId,
                roomName = "r-lobby",
                identity = request.identity,
                displayName = request.displayName.ifBlank { request.identity },
                expiresAt = isoOffset(System.currentTimeMillis(), 3_600_000L),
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
        ): MessageListResponse = MessageListResponse(messages = emptyList())

        override suspend fun getChannelReadCursors(
            channelId: String,
            bearerToken: String,
        ) = com.mumbo.core.network.ChannelReadCursorsResponse(channelId = channelId)

        override suspend fun listDirectConversations(
            bearerToken: String,
            limit: Int?,
        ): DirectConversationListResponse {
            val deferred = pendingConversationsResponse
            return if (deferred != null) deferred.await() else DirectConversationListResponse()
        }

        override suspend fun listDirectMessages(
            peerIdentity: String,
            before: String?,
            limit: Int,
            bearerToken: String,
        ): DirectMessageListResponse {
            val deferred = pendingDirectMessagesResponse
            if (deferred != null) return deferred.await()
            return DirectMessageListResponse(
                messages = emptyList(),
                selfCursor = DirectReadCursor(
                    identity = "jordan",
                    peerIdentity = peerIdentity,
                    lastReadMessageId = "",
                    unreadCount = 0,
                ),
                peerCursor = PeerReadReceipt(
                    identity = peerIdentity,
                    lastReadMessageId = "",
                ),
            )
        }

        override suspend fun sendChannelMessage(
            joinToken: String,
            channelId: String,
            request: CreateMessageRequest,
        ): MessageMutationResponse {
            lastSentChannelRequest = request
            return MessageMutationResponse(
                message = MessageDto(
                    id = "msg_confirmed",
                    seq = 99L,
                    clientMsgId = request.clientMsgId,
                    scope = "channel",
                    channelId = channelId,
                    senderIdentity = "jordan",
                    body = request.body,
                    mentionIdentities = request.mentionIdentities,
                    mentionAll = request.mentionAll,
                    createdAt = isoOffset(System.currentTimeMillis(), 0L),
                ),
            )
        }

        override suspend fun sendDirectMessage(
            peerIdentity: String,
            request: CreateMessageRequest,
            bearerToken: String,
        ): MessageMutationResponse {
            lastSentDmRequest = request
            if (failNextSendDm) {
                failNextSendDm = false
                throw RuntimeException("server rejected secret-dm-body")
            }
            return MessageMutationResponse(
                message = MessageDto(
                    id = "dm_confirmed",
                    seq = 10L,
                    clientMsgId = request.clientMsgId,
                    scope = "direct",
                    senderIdentity = "jordan",
                    recipientIdentity = peerIdentity,
                    body = request.body,
                    mentionIdentities = request.mentionIdentities,
                    mentionAll = false,
                    createdAt = isoOffset(System.currentTimeMillis(), 0L),
                ),
            )
        }
    }

    companion object {
        private fun isoOffset(baseMs: Long, offsetMs: Long): String {
            val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
            fmt.timeZone = TimeZone.getTimeZone("UTC")
            return fmt.format(Date(baseMs + offsetMs))
        }
    }
}
