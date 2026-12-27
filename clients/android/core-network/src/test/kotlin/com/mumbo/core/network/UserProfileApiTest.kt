package com.mumbo.core.network

import kotlinx.coroutines.test.runTest
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okio.Buffer
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

class UserProfileApiTest {
    private lateinit var server: MockWebServer
    private lateinit var client: MumboApiClient
    private val token = "header.payload.signature"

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
    fun `getUserProfile sends the bearer token and one encoded path segment`() = runTest {
        server.enqueue(
            MockResponse().setBody(
                """{"user_id":"ada/ops","display_name":"Ada","bio":"Hi","has_avatar":true,"avatar_etag":"abc","avatar_size_bytes":12}""",
            ),
        )
        val profile = client.getUserProfile(token, "ada/ops")
        assertEquals(UserProfile("ada/ops", "Ada", "Hi", hasAvatar = true, avatarEtag = "abc"), profile)

        val request = server.takeRequest()
        assertEquals("/api/v1/users/ada%2Fops/profile", request.path)
        assertEquals("Bearer $token", request.getHeader("Authorization"))
    }

    @Test
    fun `getUserAvatar returns bytes and maps 404 to no avatar`() = runTest {
        val bytes = byteArrayOf(1, 2, 3)
        server.enqueue(MockResponse().setHeader("Content-Type", "image/png").setBody(Buffer().write(bytes)))
        server.enqueue(MockResponse().setResponseCode(404).setBody("{}"))
        assertArrayEquals(bytes, client.getUserAvatar(token, "ada"))
        assertNull(client.getUserAvatar(token, "ada"))
        assertEquals("/api/v1/users/ada/avatar", server.takeRequest().path)
    }

    @Test
    fun `getUserAvatar rejects unsupported content and never leaks the token`() = runTest {
        server.enqueue(MockResponse().setHeader("Content-Type", "image/svg+xml").setBody("<svg/>"))
        try {
            client.getUserAvatar(token, "ada")
            fail("Expected DecodingError")
        } catch (err: MumboApiException.DecodingError) {
            assertTrue(err.message.orEmpty().contains("image/svg+xml"))
        }

        server.enqueue(MockResponse().setResponseCode(401).setBody("bad token $token"))
        try {
            client.getUserAvatar(token, "ada")
            fail("Expected HttpError")
        } catch (err: MumboApiException.HttpError) {
            assertFalse(err.toString().contains(token))
            assertFalse(err.message.orEmpty().contains(token))
        }
    }

    @Test
    fun `dot segment user ids are rejected before any request`() = runTest {
        for (id in listOf("", " ", ".", "..")) {
            try {
                client.getUserProfile(token, id)
                fail("Expected IllegalArgumentException for '$id'")
            } catch (_: IllegalArgumentException) {
                // Expected.
            }
        }
        assertEquals(0, server.requestCount)
    }
}
