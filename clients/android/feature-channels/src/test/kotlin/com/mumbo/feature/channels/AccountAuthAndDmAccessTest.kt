package com.mumbo.feature.channels

import com.mumbo.core.network.AccountAuthMode
import com.mumbo.core.network.AuthMeResponse
import com.mumbo.core.network.AuthRefreshRequest
import com.mumbo.core.network.AuthSessionRequest
import com.mumbo.core.network.AuthSessionResponse
import com.mumbo.core.network.AuthUser
import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateMessageRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.DirectConversationListResponse
import com.mumbo.core.network.DirectMessageListResponse
import com.mumbo.core.network.HealthResponse
import com.mumbo.core.network.InMemorySessionCredentialStore
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.JoinTokenResult
import com.mumbo.core.network.MessageDto
import com.mumbo.core.network.MessageListResponse
import com.mumbo.core.network.MessageMutationResponse
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.StoredAuthSession
import com.mumbo.core.voice.FakeVoiceTransport
import com.mumbo.feature.channels.ui.AccountAuthSheetLogic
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

@OptIn(ExperimentalCoroutinesApi::class)
class AccountAuthAndDmAccessTest {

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
    fun `AccountAuthSheetLogic gates modes by allowLocalAccounts and authMode`() {
        val localDisabledInvite = ServerInfo(
            name = "Invite Only",
            version = "1.0",
            protocolVersion = "1",
            livekitUrl = "wss://sfu.example.test",
            rootChannelId = "lobby",
            channelCount = 1,
            authMode = "invite_only",
            allowLocalAccounts = false,
            guestDirectMessages = false,
        )
        assertEquals(
            listOf(AccountAuthMode.INVITE, AccountAuthMode.PASSPHRASE),
            AccountAuthSheetLogic.availableModes(localDisabledInvite),
        )
        assertEquals(AccountAuthMode.INVITE, AccountAuthSheetLogic.defaultMode(localDisabledInvite))
        assertFalse(
            AccountAuthSheetLogic.canSubmit(
                mode = AccountAuthMode.LOCAL_LOGIN,
                serverInfo = localDisabledInvite,
                username = "alice",
                password = "password123",
                inviteCode = "",
                passphrase = "",
            ),
        )

        val passphraseServer = localDisabledInvite.copy(authMode = "passphrase", allowLocalAccounts = true)
        assertEquals(AccountAuthMode.PASSPHRASE, AccountAuthSheetLogic.defaultMode(passphraseServer))
        assertTrue(AccountAuthSheetLogic.requiresPassphraseOnRegister(passphraseServer))
        assertFalse(
            AccountAuthSheetLogic.canSubmit(
                mode = AccountAuthMode.LOCAL_REGISTER,
                serverInfo = passphraseServer,
                username = "alice_01",
                password = "password123",
                inviteCode = "",
                passphrase = "",
            ),
        )
        val req = AccountAuthSheetLogic.makeRequest(
            mode = AccountAuthMode.LOCAL_REGISTER,
            serverInfo = passphraseServer,
            username = "  Alice_01 ",
            password = "password123",
            displayName = " Alice ",
            inviteCode = "ignored-invite",
            passphrase = "  server-pass ",
        )
        assertEquals("local_register", req.mode)
        assertEquals("alice_01", req.username)
        assertEquals("Alice", req.displayName)
        assertEquals("server-pass", req.passphrase)
        assertNull(req.inviteCode)
    }

    @Test
    fun `effectiveLocalIdentity precedence and guest DM banner tri-state`() {
        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://srv.example.test",
            identity = "guest_jordan",
            displayName = "Jordan",
        )
        val account = ResolvedAccountSummary(
            userId = "usr_alice",
            displayName = "Alice",
            username = "alice",
            provider = "local",
            authMethod = "local_login",
        )
        val base = ChannelSessionUiState(
            activeBookmark = bookmark,
            serverInfo = ServerInfo(
                name = "Test",
                version = "1.0",
                protocolVersion = "1",
                livekitUrl = "wss://sfu.example.test",
                rootChannelId = "lobby",
                channelCount = 1,
                guestDirectMessages = false,
            ),
            activeDirectPeer = "usr_bob",
        )

        assertEquals("guest_jordan", base.effectiveLocalIdentity)
        assertTrue(base.shouldShowGuestDirectMessageBanner)

        val signedIn = base.copy(activeAuthAccount = account)
        assertEquals("usr_alice", signedIn.effectiveLocalIdentity)
        assertFalse(signedIn.shouldShowGuestDirectMessageBanner)

        val tokenConfirmed = signedIn.copy(activeJoinTokenIdentity = "usr_confirmed")
        assertEquals("usr_confirmed", tokenConfirmed.effectiveLocalIdentity)

        val legacyServer = base.copy(serverInfo = base.serverInfo?.copy(guestDirectMessages = null))
        assertFalse(legacyServer.shouldShowGuestDirectMessageBanner)
        assertTrue(legacyServer.copy(directMessageRequiresAccount = true).shouldShowGuestDirectMessageBanner)
    }

    @Test
    fun `authenticateSession while in channel re-mints with Bearer reconnects voice reloads DMs and updates identity`() = runTest {
        val api = FakeAuthApiClient()
        val voice = FakeVoiceTransport()
        val store = InMemorySessionCredentialStore()
        val vm = ChannelSessionViewModel(
            voiceTransport = voice,
            apiClientFactory = { api },
            ioDispatcher = testDispatcher,
            sessionCredentialStore = store,
        )
        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://srv.example.test",
            identity = "guest_jordan",
            displayName = "Jordan",
        )

        vm.connectToServer(bookmark)
        advanceUntilIdle()
        vm.joinChannel(api.lobby)
        advanceUntilIdle()
        assertEquals("guest_jordan", vm.uiState.value.effectiveLocalIdentity)
        assertNull(api.lastTokenBearer)

        vm.openDirectConversation("usr_bob", "Bob")
        advanceUntilIdle()
        val dmLoadsBefore = api.directConversationLoads

        vm.authenticateSession(
            AuthSessionRequest(mode = "local_login", username = "alice", password = "secret-password"),
        )
        advanceUntilIdle()

        assertEquals("usr_alice_01", vm.uiState.value.effectiveLocalIdentity)
        assertEquals("usr_alice_01", vm.uiState.value.activeAuthAccount?.userId)
        assertEquals("mbs_alice_access", api.lastTokenBearer)
        assertEquals("usr_alice_01", api.lastTokenRequest?.identity)
        assertTrue(vm.uiState.value.isSignedInAccount)
        assertFalse(vm.uiState.value.directMessageRequiresAccount)
        assertTrue(vm.uiState.value.activeAuthAccount.toString().contains("mbs_alice_access").not())
        assertTrue(api.directConversationLoads > dmLoadsBefore)
        assertNotNull(store.load("https://srv.example.test"))

        // Outbound channel send uses effectiveLocalIdentity (usr_alice_01), not guest bookmark identity.
        vm.sendChatMessage("hello as alice")
        advanceUntilIdle()
        assertEquals("usr_alice_01", api.lastChannelMessageRequest?.senderIdentity)
        assertEquals("Alice", api.lastChannelMessageRequest?.senderDisplayName)

        // Mention candidate list excludes authoritative self ID usr_alice_01.
        val candidates = vm.uiState.value.buildMentionCandidates(isDirectMessage = false, channelId = "lobby")
        assertTrue(candidates.none { it.identity == "usr_alice_01" })
    }

    @Test
    fun `re-mint failure after sign-in clears stale Guest join token and never reuses it for DMs`() = runTest {
        val api = FakeAuthApiClient()
        val voice = FakeVoiceTransport()
        val store = InMemorySessionCredentialStore()
        val vm = ChannelSessionViewModel(
            voiceTransport = voice,
            apiClientFactory = { api },
            ioDispatcher = testDispatcher,
            sessionCredentialStore = store,
        )
        val bookmark = ServerBookmark(
            id = "srv-1",
            name = "Test",
            baseUrl = "https://srv.example.test",
            identity = "guest_jordan",
            displayName = "Jordan",
        )

        vm.connectToServer(bookmark)
        advanceUntilIdle()
        vm.joinChannel(api.lobby)
        advanceUntilIdle()
        val dmLoadsBefore = api.directConversationLoads

        api.failAuthenticatedTokenMint = true
        vm.authenticateSession(
            AuthSessionRequest(mode = "local_login", username = "alice", password = "secret-password"),
        )
        advanceUntilIdle()

        assertTrue(vm.uiState.value.isSignedInAccount)
        assertNull(vm.uiState.value.activeJoinTokenIdentity)
        assertNull(vm.uiState.value.activeChannelId)
        assertEquals(dmLoadsBefore, api.directConversationLoads)
        assertEquals("usr_alice_01", vm.uiState.value.effectiveLocalIdentity)
    }

    @Test
    fun `stale authenticateSession response after server switch is ignored`() = runTest {
        val apiA = FakeAuthApiClient().apply {
            pendingAuthSession = CompletableDeferred()
        }
        val apiB = FakeAuthApiClient()
        val store = InMemorySessionCredentialStore()
        val bookmarkA = ServerBookmark("a", "A", "https://a.example.test", "guest_a", "Guest A")
        val bookmarkB = ServerBookmark("b", "B", "https://b.example.test", "guest_b", "Guest B")
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { bm -> if (bm.id == "a") apiA else apiB },
            ioDispatcher = testDispatcher,
            sessionCredentialStore = store,
        )

        vm.connectToServer(bookmarkA)
        advanceUntilIdle()
        vm.authenticateSession(AuthSessionRequest(mode = "local_login", username = "alice", password = "password123"))
        advanceUntilIdle()

        vm.connectToServer(bookmarkB)
        advanceUntilIdle()
        apiA.pendingAuthSession?.complete(sampleAuthSessionResponse("usr_stale", "mbs_stale", "mbr_stale"))
        advanceUntilIdle()

        assertNull(vm.uiState.value.activeAuthAccount)
        assertEquals("guest_b", vm.uiState.value.effectiveLocalIdentity)
        assertNull(store.load("https://a.example.test"))
        assertNull(store.load("https://b.example.test"))
    }

    @Test
    fun `locked credential store prevents silent downgrade to Guest on connect and join`() = runTest {
        val api = FakeAuthApiClient()
        val store = InMemorySessionCredentialStore().apply { isLocked = true }
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { api },
            ioDispatcher = testDispatcher,
            sessionCredentialStore = store,
        )
        val bookmark = ServerBookmark("srv-1", "Test", "https://srv.example.test", "guest_jordan", "Jordan")

        vm.connectToServer(bookmark, autoJoinChannelId = "lobby")
        advanceUntilIdle()
        assertTrue(vm.uiState.value.isAuthSessionLocked)
        assertEquals(0, api.tokenMintCount)

        vm.joinChannel(api.lobby)
        advanceUntilIdle()
        assertEquals(0, api.tokenMintCount)
        assertTrue(vm.uiState.value.isAccountAuthSheetVisible)
    }

    @Test
    fun `connectToServer restores expired session via refresh and preserves credentials on transient failure`() = runTest {
        val api = FakeAuthApiClient().apply { failGetAuthMeInvalid = true }
        val store = InMemorySessionCredentialStore()
        store.save(
            StoredAuthSession(
                serverUrl = "https://srv.example.test",
                user = AuthUser("usr_alice_01", "Alice", "alice", "local"),
                accessToken = "mbs_expired",
                accessExpiresAt = "2026-01-01T00:00:00Z",
                refreshToken = "mbr_old",
                refreshExpiresAt = "2027-01-01T00:00:00Z",
                familyId = "fam_1",
                authMethod = "local_login",
            ),
        )
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { api },
            ioDispatcher = testDispatcher,
            sessionCredentialStore = store,
        )
        val bookmark = ServerBookmark("srv-1", "Test", "https://srv.example.test", "guest_jordan", "Jordan")

        vm.connectToServer(bookmark)
        advanceUntilIdle()
        assertEquals("usr_alice_01", vm.uiState.value.activeAuthAccount?.userId)
        assertEquals("mbs_rotated", store.load("https://srv.example.test")?.accessToken)

        // Transient outage must NOT wipe saved session or downgrade to Guest.
        api.failGetAuthMeInvalid = false
        api.failGetAuthMeTransient = true
        vm.connectToServer(bookmark)
        advanceUntilIdle()
        assertTrue(vm.uiState.value.isAuthSessionLocked)
        assertNotNull(store.load("https://srv.example.test"))
    }

    @Test
    fun `DM send 403 account_required maps to static privacy-safe error with Sign In action`() = runTest {
        val api = FakeAuthApiClient().apply {
            failDirectMessageError = MumboApiException.HttpError(
                statusCode = 403,
                code = "account_required",
                detailMessage = "peer-secret-id body-secret-text internal-stack",
            )
        }
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { api },
            ioDispatcher = testDispatcher,
        )
        val bookmark = ServerBookmark("srv-1", "Test", "https://srv.example.test", "guest_jordan", "Jordan")

        vm.connectToServer(bookmark)
        advanceUntilIdle()
        vm.joinChannel(api.lobby)
        advanceUntilIdle()
        vm.openDirectConversation("secret_peer_id", "Peer")
        advanceUntilIdle()
        vm.sendDirectMessage("top-secret-dm-body")
        advanceUntilIdle()

        assertTrue(vm.uiState.value.directMessageRequiresAccount)
        assertTrue(vm.uiState.value.shouldShowGuestDirectMessageBanner)
        val feedback = vm.uiState.value.feedback
        assertNotNull(feedback)
        assertEquals("Direct messages require a signed-in account.", feedback?.message)
        assertEquals(FeedbackAction.OPEN_ACCOUNT_AUTH, feedback?.action)
        assertEquals("Sign In", feedback?.actionLabel)
        assertFalse(feedback!!.message.contains("secret_peer_id"))
        assertFalse(feedback.message.contains("top-secret-dm-body"))
        assertFalse(feedback.message.contains("internal-stack"))

        val failedMsg = vm.uiState.value.activeDirectMessages.last()
        assertEquals(MessageDeliveryState.FAILED, failedMsg.deliveryState)
        assertEquals("Direct messages require a signed-in account.", failedMsg.deliveryError)
    }

    @Test
    fun `logoutAuthSession calls server logout clears store DM inbox and active channel`() = runTest {
        val api = FakeAuthApiClient()
        val store = InMemorySessionCredentialStore()
        val vm = ChannelSessionViewModel(
            voiceTransport = FakeVoiceTransport(),
            apiClientFactory = { api },
            ioDispatcher = testDispatcher,
            sessionCredentialStore = store,
        )
        val bookmark = ServerBookmark("srv-1", "Test", "https://srv.example.test", "guest_jordan", "Jordan")

        vm.connectToServer(bookmark)
        advanceUntilIdle()
        vm.joinChannel(api.lobby)
        advanceUntilIdle()
        vm.authenticateSession(AuthSessionRequest(mode = "local_login", username = "alice", password = "password123"))
        advanceUntilIdle()
        assertNotNull(store.load("https://srv.example.test"))

        vm.logoutAuthSession(keepConnectedAsGuest = false)
        advanceUntilIdle()

        assertEquals(1, api.logoutCount)
        assertNull(store.load("https://srv.example.test"))
        assertNull(vm.uiState.value.activeAuthAccount)
        assertNull(vm.uiState.value.activeJoinTokenIdentity)
        assertNull(vm.uiState.value.activeChannelId)
        assertTrue(vm.uiState.value.directConversations.isEmpty())
    }

    private fun sampleAuthSessionResponse(
        userId: String = "usr_alice_01",
        accessToken: String = "mbs_alice_access",
        refreshToken: String = "mbr_alice_refresh",
    ): AuthSessionResponse = AuthSessionResponse(
        user = AuthUser(
            userId = userId,
            displayName = "Alice",
            username = "alice",
            provider = "local",
        ),
        accessToken = accessToken,
        accessExpiresAt = "2026-12-29T12:00:00Z",
        refreshToken = refreshToken,
        refreshExpiresAt = "2027-01-29T12:00:00Z",
        familyId = "fam_01",
        authMethod = "local_login",
    )

    private inner class FakeAuthApiClient : MumboControlPlaneClient {
        val lobby = Channel(
            id = "lobby",
            name = "Lobby",
            roomName = "r-lobby",
            createdAt = "2026-12-29T00:00:00Z",
        )
        private val events = MutableSharedFlow<PublicEvent>()

        var lastTokenBearer: String? = null
        var lastTokenRequest: CreateTokenRequest? = null
        var tokenMintCount: Int = 0
        var failAuthenticatedTokenMint: Boolean = false
        var directConversationLoads: Int = 0
        var logoutCount: Int = 0
        var lastChannelMessageRequest: CreateMessageRequest? = null
        var failDirectMessageError: Throwable? = null
        var failGetAuthMeInvalid: Boolean = false
        var failGetAuthMeTransient: Boolean = false
        var pendingAuthSession: CompletableDeferred<AuthSessionResponse>? = null

        override suspend fun healthz(): HealthResponse = HealthResponse("ok")

        override suspend fun getServerInfo(): ServerInfo = ServerInfo(
            name = "Test",
            version = "1.0",
            protocolVersion = "1",
            livekitUrl = "wss://sfu.example.test",
            rootChannelId = "lobby",
            channelCount = 1,
            authMode = "optional",
            allowLocalAccounts = true,
            guestDirectMessages = false,
            adminApiAvailable = false,
        )

        override suspend fun listChannels(): List<Channel> = listOf(lobby)
        override suspend fun listChannels(bearerToken: String?): List<Channel> = listOf(lobby)
        override suspend fun createChannel(request: CreateChannelRequest): Channel = lobby
        override suspend fun deleteChannel(id: String) {}

        override suspend fun createChannelToken(channelId: String, request: CreateTokenRequest): JoinTokenResponse =
            createChannelToken(channelId, request, bearerToken = null)

        override suspend fun createChannelToken(
            channelId: String,
            request: CreateTokenRequest,
            bearerToken: String?,
        ): JoinTokenResponse {
            tokenMintCount += 1
            lastTokenBearer = bearerToken
            lastTokenRequest = request
            if (bearerToken != null && failAuthenticatedTokenMint) {
                throw MumboApiException.HttpError(500, "internal_error", "mint failed")
            }
            val effectiveIdentity = if (bearerToken != null) "usr_alice_01" else request.identity
            return JoinTokenResponse(
                url = "wss://sfu.example.test",
                token = if (bearerToken != null) "join-jwt-alice" else "join-jwt-guest",
                channelId = channelId,
                roomName = "r-lobby",
                identity = effectiveIdentity,
                displayName = request.displayName,
                expiresAt = "2026-12-29T12:00:00Z",
            )
        }

        override suspend fun createChannelTokenWithTiming(
            channelId: String,
            request: CreateTokenRequest,
            bearerToken: String?,
        ): JoinTokenResult = JoinTokenResult(
            token = createChannelToken(channelId, request, bearerToken),
            serverTiming = null,
            tokenMintMs = 1.0,
        )

        override suspend fun listPresence(): List<PresenceParticipant> = listOf(
            PresenceParticipant(
                identity = "usr_alice_01",
                displayName = "Alice",
                channelId = "lobby",
                roomName = "r-lobby",
                joinedAt = "2026-12-29T04:00:00Z",
            ),
            PresenceParticipant(
                identity = "usr_bob",
                displayName = "Bob",
                channelId = "lobby",
                roomName = "r-lobby",
                joinedAt = "2026-12-29T04:00:00Z",
            ),
        )

        override fun streamEvents(
            lastEventId: String?,
            types: List<String>,
            bearerToken: String?,
        ): Flow<PublicEvent> = events

        override suspend fun createAuthSession(request: AuthSessionRequest): AuthSessionResponse {
            val deferred = pendingAuthSession
            return if (deferred != null) deferred.await() else sampleAuthSessionResponse()
        }

        override suspend fun refreshAuthSession(request: AuthRefreshRequest): AuthSessionResponse =
            sampleAuthSessionResponse(accessToken = "mbs_rotated", refreshToken = "mbr_rotated")

        override suspend fun logoutAuthSession(bearerToken: String?, refreshToken: String?) {
            logoutCount += 1
        }

        override suspend fun getAuthMe(bearerToken: String): AuthMeResponse {
            if (failGetAuthMeInvalid) {
                throw MumboApiException.HttpError(401, "unauthorized", "expired")
            }
            if (failGetAuthMeTransient) {
                throw MumboApiException.NetworkError("offline")
            }
            return AuthMeResponse(
                user = AuthUser("usr_alice_01", "Alice", "alice", "local"),
                familyId = "fam_01",
                accessExpiresAt = "2026-12-29T12:00:00Z",
                authMethod = "local_login",
            )
        }

        override suspend fun listDirectConversations(
            bearerToken: String,
            limit: Int?,
        ): DirectConversationListResponse {
            directConversationLoads += 1
            return DirectConversationListResponse()
        }

        override suspend fun listDirectMessages(
            peerIdentity: String,
            before: String?,
            limit: Int,
            bearerToken: String,
        ): DirectMessageListResponse = DirectMessageListResponse(messages = emptyList())

        override suspend fun sendDirectMessage(
            peerIdentity: String,
            request: CreateMessageRequest,
            bearerToken: String,
        ): MessageMutationResponse {
            failDirectMessageError?.let { throw it }
            return MessageMutationResponse(
                message = MessageDto(
                    id = "dm-1",
                    scope = "direct",
                    recipientIdentity = peerIdentity,
                    senderIdentity = request.senderIdentity.orEmpty(),
                    senderDisplayName = request.senderDisplayName.orEmpty(),
                    body = request.body,
                    createdAt = "2026-12-29T04:00:00Z",
                ),
            )
        }

        override suspend fun sendChannelMessage(
            joinToken: String,
            channelId: String,
            request: CreateMessageRequest,
        ): MessageMutationResponse {
            lastChannelMessageRequest = request
            return MessageMutationResponse(
                message = MessageDto(
                    id = "msg-1",
                    channelId = channelId,
                    senderIdentity = request.senderIdentity.orEmpty(),
                    senderDisplayName = request.senderDisplayName.orEmpty(),
                    body = request.body,
                    createdAt = "2026-12-29T04:00:00Z",
                ),
            )
        }

        override suspend fun listChannelMessages(
            channelId: String,
            before: String?,
            limit: Int,
            joinToken: String?,
        ): MessageListResponse = MessageListResponse(messages = emptyList())
    }
}
