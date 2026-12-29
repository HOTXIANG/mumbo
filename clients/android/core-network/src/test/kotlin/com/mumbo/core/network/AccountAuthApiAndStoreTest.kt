package com.mumbo.core.network

import kotlinx.coroutines.test.runTest
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

class AccountAuthApiAndStoreTest {

    private lateinit var server: MockWebServer
    private lateinit var client: MumboApiClient

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        client = MumboApiClient(baseUrl = server.url("/").toString())
    }

    @After
    fun tearDown() {
        server.shutdown()
    }

    @Test
    fun `ServerInfo decodes all 4 capability fields when present including explicit false`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "name": "Auth Server",
                  "version": "1.2.0",
                  "protocol_version": "1",
                  "livekit_url": "wss://sfu.example.test",
                  "root_channel_id": "lobby",
                  "channel_count": 2,
                  "auth_mode": "invite_only",
                  "allow_local_accounts": false,
                  "guest_direct_messages": false,
                  "admin_api_available": false
                }
                """.trimIndent(),
            ),
        )

        val info = client.getServerInfo()
        assertEquals("invite_only", info.authMode)
        assertEquals("invite_only", info.normalizedAuthMode)
        assertEquals(false, info.allowLocalAccounts)
        assertEquals(false, info.guestDirectMessages)
        assertEquals(false, info.adminApiAvailable)
        assertTrue(info.areLocalAccountsExplicitlyDisabled)
        assertTrue(info.areGuestDirectMessagesExplicitlyDisabled)
        assertTrue(info.isAdminApiExplicitlyUnavailable)
        assertTrue(info.requiresInviteForAccountRegistration)
        assertFalse(info.requiresPassphraseForAccountRegistration)
    }

    @Test
    fun `ServerInfo preserves null tri-state when older server omits capability fields`() = runTest {
        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "name": "Legacy Server",
                  "version": "0.9.0",
                  "protocol_version": "1",
                  "livekit_url": "wss://sfu.example.test",
                  "root_channel_id": "lobby",
                  "channel_count": 1
                }
                """.trimIndent(),
            ),
        )

        val info = client.getServerInfo()
        assertNull(info.authMode)
        assertNull(info.normalizedAuthMode)
        assertNull(info.allowLocalAccounts)
        assertNull(info.guestDirectMessages)
        assertNull(info.adminApiAvailable)
        assertFalse(info.areLocalAccountsExplicitlyDisabled)
        assertFalse(info.areGuestDirectMessagesExplicitlyDisabled)
        assertFalse(info.isAdminApiExplicitlyUnavailable)
    }

    @Test
    fun `createAuthSession sends no-store JSON without null fields and redacts secrets on error`() = runTest {
        val secretPassword = "super-secret-password-999"
        server.enqueue(
            MockResponse().setResponseCode(201).setBody(
                """
                {
                  "user": {
                    "user_id": "usr_alice_01",
                    "display_name": "Alice",
                    "username": "alice",
                    "provider": "local"
                  },
                  "access_token": "mbs_access_token_xyz",
                  "access_expires_at": "2026-12-29T12:00:00Z",
                  "refresh_token": "mbr_refresh_token_xyz",
                  "refresh_expires_at": "2027-01-29T12:00:00Z",
                  "family_id": "fam_01",
                  "auth_method": "local_login"
                }
                """.trimIndent(),
            ),
        )

        val request = AuthSessionRequest(
            mode = AccountAuthMode.LOCAL_LOGIN.wireValue,
            username = "alice",
            password = secretPassword,
        )
        assertFalse(request.toString().contains(secretPassword))
        val response = client.createAuthSession(request)
        assertEquals("usr_alice_01", response.user.userId)
        assertEquals("local_login", response.authMethod)
        assertFalse(response.toString().contains("mbs_access_token_xyz"))
        assertFalse(response.toString().contains("mbr_refresh_token_xyz"))

        val recorded = server.takeRequest()
        assertEquals("POST", recorded.method)
        assertEquals("/api/v1/auth/session", recorded.path)
        assertEquals("no-store", recorded.getHeader("Cache-Control"))
        val body = recorded.body.readUtf8()
        assertTrue(body.contains("\"mode\":\"local_login\""))
        assertFalse(body.contains("invite_code"))
        assertFalse(body.contains("passphrase"))

        // Error path scrubs echoed password, invite code, and session token patterns.
        server.enqueue(
            MockResponse().setResponseCode(401).setBody(
                """{"error":{"code":"invalid_credentials","message":"bad $secretPassword mbs_leaked_123 mbr_leaked_456"}}""",
            ),
        )
        try {
            client.createAuthSession(request)
            fail("Expected HttpError")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(401, err.statusCode)
            assertEquals("invalid_credentials", err.code)
            assertFalse(err.detailMessage.contains(secretPassword))
            assertFalse(err.detailMessage.contains("mbs_leaked_123"))
            assertFalse(err.detailMessage.contains("mbr_leaked_456"))
            assertEquals("Invalid username or password.", AccountAuthErrorMapper.userMessage(err))
        }
    }

    @Test
    fun `refreshAuthSession logoutAuthSession getAuthMe and bearer join token send no-store headers`() = runTest {
        val accessToken = "mbs_live_access_abc"
        val refreshToken = "mbr_live_refresh_def"

        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "user": {"user_id": "usr_alice_01", "display_name": "Alice", "username": "alice", "provider": "local"},
                  "family_id": "fam_01",
                  "access_expires_at": "2026-12-29T12:00:00Z",
                  "auth_method": "local_login"
                }
                """.trimIndent(),
            ),
        )
        val me = client.getAuthMe(accessToken)
        assertEquals("usr_alice_01", me.user.userId)
        val meReq = server.takeRequest()
        assertEquals("GET", meReq.method)
        assertEquals("/api/v1/auth/me", meReq.path)
        assertEquals("Bearer $accessToken", meReq.getHeader("Authorization"))
        assertEquals("no-store", meReq.getHeader("Cache-Control"))

        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "user": {"user_id": "usr_alice_01", "display_name": "Alice", "username": "alice", "provider": "local"},
                  "access_token": "mbs_new_access_111",
                  "access_expires_at": "2026-12-29T13:00:00Z",
                  "refresh_token": "mbr_new_refresh_222",
                  "refresh_expires_at": "2027-01-29T13:00:00Z",
                  "family_id": "fam_01",
                  "auth_method": "local_login"
                }
                """.trimIndent(),
            ),
        )
        val refreshReqDto = AuthRefreshRequest(refreshToken = refreshToken)
        assertFalse(refreshReqDto.toString().contains(refreshToken))
        val rotated = client.refreshAuthSession(refreshReqDto)
        assertEquals("mbs_new_access_111", rotated.accessToken)
        val refreshReq = server.takeRequest()
        assertEquals("POST", refreshReq.method)
        assertEquals("/api/v1/auth/refresh", refreshReq.path)
        assertEquals("no-store", refreshReq.getHeader("Cache-Control"))

        server.enqueue(
            MockResponse().setResponseCode(200).setBody(
                """
                {
                  "url": "wss://sfu.example.test",
                  "token": "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c3JfYWxpY2VfMDEifQ.sig",
                  "channel_id": "lobby",
                  "room_name": "r-lobby",
                  "identity": "usr_alice_01",
                  "display_name": "Alice",
                  "expires_at": "2026-12-29T13:00:00Z"
                }
                """.trimIndent(),
            ),
        )
        val joinResult = client.createChannelTokenWithTiming(
            channelId = "lobby",
            request = CreateTokenRequest(identity = "usr_alice_01", displayName = "Alice"),
            bearerToken = rotated.accessToken,
        )
        assertEquals("usr_alice_01", joinResult.token.identity)
        val tokenReq = server.takeRequest()
        assertEquals("POST", tokenReq.method)
        assertEquals("/api/v1/channels/lobby/token", tokenReq.path)
        assertEquals("Bearer ${rotated.accessToken}", tokenReq.getHeader("Authorization"))
        assertEquals("no-store", tokenReq.getHeader("Cache-Control"))

        server.enqueue(MockResponse().setResponseCode(204))
        val logoutDto = AuthLogoutRequest(refreshToken = rotated.refreshToken)
        assertFalse(logoutDto.toString().contains(rotated.refreshToken))
        client.logoutAuthSession(bearerToken = rotated.accessToken, refreshToken = rotated.refreshToken)
        val logoutReq = server.takeRequest()
        assertEquals("POST", logoutReq.method)
        assertEquals("/api/v1/auth/logout", logoutReq.path)
        assertEquals("Bearer ${rotated.accessToken}", logoutReq.getHeader("Authorization"))
        assertEquals("no-store", logoutReq.getHeader("Cache-Control"))
        assertTrue(logoutReq.body.readUtf8().contains(rotated.refreshToken))
    }

    @Test
    fun `HttpError classifies account_required and auth error mapper never echoes server details`() {
        val accountReq = MumboApiException.HttpError(403, "account_required", "peer-secret dm-body")
        assertTrue(accountReq.isAccountRequired)
        assertFalse(MumboApiException.HttpError(403, "forbidden", "nope").isAccountRequired)
        assertFalse(MumboApiException.HttpError(401, "account_required", "nope").isAccountRequired)

        val cases = listOf(
            "invalid_credentials" to "Invalid username or password.",
            "username_taken" to "That username is already taken.",
            "invalid_invite" to "The invite code is invalid.",
            "invite_required" to "An invite code is required for this server.",
            "invite_expired" to "This invite code has expired.",
            "invite_revoked" to "This invite code has been revoked.",
            "invite_exhausted" to "This invite code has reached its usage limit.",
            "local_accounts_disabled" to "Local accounts are disabled on this server.",
            "passphrase_required" to "A server passphrase is required.",
            "invalid_passphrase" to "The server passphrase is incorrect.",
            "invalid_input" to "Please check your details and try again.",
            "invalid_request" to "Please check your details and try again.",
            "rate_limited" to "Too many attempts. Please wait and try again.",
            "refresh_token_reused" to "Your session has expired. Please sign in again.",
            "session_revoked" to "Your session has expired. Please sign in again.",
        )
        for ((code, expected) in cases) {
            val err = MumboApiException.HttpError(400, code, "secret-echo-token")
            val mapped = AccountAuthErrorMapper.userMessage(err)
            assertEquals(expected, mapped)
            assertFalse(mapped.contains("secret-echo-token"))
        }
    }

    @Test
    fun `AccountAuthValidation enforces username and password bounds`() {
        assertEquals("alice_1-2.3", AccountAuthValidation.normalizedUsername("  Alice_1-2.3 "))
        assertNotNull(AccountAuthValidation.validateUsername("ab"))
        assertNotNull(AccountAuthValidation.validateUsername("a".repeat(65)))
        assertNotNull(AccountAuthValidation.validateUsername("bad user"))
        assertNull(AccountAuthValidation.validateUsername("alice_01"))
        assertNotNull(AccountAuthValidation.validateRegistrationPassword("short"))
        assertNotNull(AccountAuthValidation.validateRegistrationPassword("x".repeat(129)))
        assertNull(AccountAuthValidation.validateRegistrationPassword("valid-pass-8"))
    }

    @Test
    fun `InMemorySessionCredentialStore scopes by canonical URL redacts toString and preserves locked state`() {
        val store = InMemorySessionCredentialStore()
        val stored = StoredAuthSession(
            serverUrl = "HTTPS://Example.TEST:443/",
            user = AuthUser(userId = "usr_1", displayName = "Alice", username = "alice", provider = "local"),
            accessToken = "mbs_secret_access",
            accessExpiresAt = "2026-12-29T12:00:00Z",
            refreshToken = "mbr_secret_refresh",
            refreshExpiresAt = "2027-01-29T12:00:00Z",
            familyId = "fam_1",
            authMethod = "local_login",
        )
        assertFalse(stored.toString().contains("mbs_secret_access"))
        assertFalse(stored.toString().contains("mbr_secret_refresh"))

        store.save(stored)
        val loaded = store.load("https://example.test")
        assertNotNull(loaded)
        assertEquals("https://example.test", loaded?.serverUrl)
        assertNull(store.load("https://other.example.test"))

        store.isLocked = true
        try {
            store.load("https://example.test")
            fail("Expected SessionCredentialStoreUnavailableException")
        } catch (_: SessionCredentialStoreUnavailableException) {
            // Expected while locked.
        }
        store.isLocked = false
        assertNotNull(store.load("https://example.test"))

        store.clear("https://example.test/")
        assertNull(store.load("https://example.test"))
    }
}
