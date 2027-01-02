package com.mumbo.core.network

import kotlinx.coroutines.test.runTest
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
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

class AudioMixApiTest {

    private lateinit var server: MockWebServer
    private lateinit var client: MumboApiClient
    private val json = MumboApiClient.defaultJson()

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
    fun `ServerInfo parses capabilities server_audio_mix and default_downlink_audio_mode`() {
        val raw = """
            {
              "name": "Mumbo",
              "version": "0.2.0",
              "protocol_version": "1",
              "livekit_url": "wss://sfu.example.invalid",
              "root_channel_id": "root",
              "channel_count": 4,
              "capabilities": {
                "server_audio_mix": true,
                "default_downlink_audio_mode": "mixed"
              }
            }
        """.trimIndent()
        val info = json.decodeFromString<ServerInfo>(raw)
        assertTrue(info.supportsServerAudioMix)
        assertEquals(DownlinkAudioMode.Mixed, info.defaultDownlinkAudioMode)
        assertEquals(true, info.capabilities?.serverAudioMix)
        assertEquals(DownlinkAudioMode.Mixed, info.capabilities?.defaultDownlinkAudioMode)
    }

    @Test
    fun `ServerInfo without capabilities defaults cleanly to Direct`() {
        val raw = """
            {
              "name": "Legacy",
              "version": "0.1.0",
              "protocol_version": "1",
              "livekit_url": "wss://legacy.example.invalid",
              "root_channel_id": "root",
              "channel_count": 1
            }
        """.trimIndent()
        val info = json.decodeFromString<ServerInfo>(raw)
        assertFalse(info.supportsServerAudioMix)
        assertEquals(DownlinkAudioMode.Direct, info.defaultDownlinkAudioMode)
        assertNull(info.capabilities)
    }

    @Test
    fun `JoinTokenResponse decodes audio_mix tolerantly and redacts token in toString`() {
        val raw = """
            {
              "url": "wss://sfu.example.invalid?secret=abc",
              "token": "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.SUPER_SECRET_SIG",
              "channel_id": "general",
              "room_name": "mumbo-general",
              "identity": "alice",
              "display_name": "Alice",
              "e2ee_enabled": false,
              "e2ee_mode": "none",
              "expires_at": "2027-01-01T01:00:00Z",
              "token_ttl_seconds": 3600,
              "server_time": "2027-01-01T00:00:00Z",
              "audio_mix": {
                "mode": "mixed",
                "reason": "default",
                "mixer_identity": "mumbo-mixer",
                "mix_track_name": "mumbo-mix:alice",
                "sample_rate_hz": 48000,
                "channels": 2
              }
            }
        """.trimIndent()
        val decoded = json.decodeFromString<JoinTokenResponse>(raw)
        assertFalse(decoded.isE2EEChannel)
        assertEquals(3600L, decoded.tokenTtlSeconds)
        val mix = decoded.audioMix
        assertNotNull(mix)
        assertEquals(DownlinkAudioMode.Mixed, mix!!.mode)
        assertEquals(AudioMixReason.Default, mix.reason)
        assertEquals("mumbo-mixer", mix.effectiveMixerIdentity)
        assertEquals("mumbo-mix:alice", mix.resolvedMixTrackName("alice"))
        assertEquals(48_000, mix.sampleRateHz)
        assertEquals(2, mix.channels)

        val rendered = decoded.toString()
        assertFalse(rendered.contains("SUPER_SECRET_SIG"))
        assertFalse(rendered.contains("secret=abc"))
        assertTrue(rendered.contains("token=<redacted>"))
    }

    @Test
    fun `unknown audio_mix mode reason and sync_state decode tolerantly without crashing`() {
        val raw = """
            {
              "channel_id": "general",
              "room_name": "mumbo-general",
              "listener_identity": "alice",
              "mode": "quantum_future_mode",
              "reason": "future_policy_reason",
              "mixer_identity": "mumbo-mixer",
              "mix_track_name": "mumbo-mix:alice",
              "sample_rate_hz": 48000,
              "channels": 2,
              "speakers": {
                "bob": { "volume": 1.5, "muted": false, "split": true }
              },
              "revision": 12,
              "applied_revision": 10,
              "sync_state": "future_sync_state"
            }
        """.trimIndent()
        val prefs = json.decodeFromString<AudioMixPreferences>(raw)
        assertEquals(DownlinkAudioMode.Direct, prefs.mode)
        assertEquals(AudioMixReason.Unknown("future_policy_reason"), prefs.reason)
        assertTrue(prefs.reason.isUnknown)
        assertEquals(AudioMixSyncState.Unavailable, prefs.syncState)
        assertEquals(12L, prefs.revision)
        assertEquals(10L, prefs.appliedRevision)
        assertEquals(true, prefs.speakers["bob"]?.split)
    }

    @Test
    fun `createChannelToken and refreshChannelToken send explicit preferred_audio_mix_mode for both mixed and direct`() = runTest {
        val tokenJson = """
            {
              "url": "wss://sfu.example.invalid",
              "token": "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.TOK1",
              "channel_id": "general",
              "room_name": "mumbo-general",
              "identity": "alice",
              "display_name": "Alice",
              "expires_at": "2027-01-01T01:00:00Z",
              "audio_mix": {
                "mode": "mixed",
                "reason": "default",
                "mixer_identity": "mumbo-mixer",
                "mix_track_name": "mumbo-mix:alice",
                "sample_rate_hz": 48000,
                "channels": 2
              }
            }
        """.trimIndent()
        server.enqueue(MockResponse().setResponseCode(200).setBody(tokenJson))
        server.enqueue(MockResponse().setResponseCode(200).setBody(tokenJson))
        server.enqueue(MockResponse().setResponseCode(200).setBody(tokenJson))

        client.createChannelToken(
            channelId = "general",
            request = CreateTokenRequest(
                identity = "alice",
                displayName = "Alice",
                preferredAudioMixMode = DownlinkAudioMode.Mixed,
            ),
        )
        val req1 = server.takeRequest()
        assertEquals("POST", req1.method)
        assertEquals("/api/v1/channels/general/token", req1.path)
        assertTrue(req1.body.readUtf8().contains("\"preferred_audio_mix_mode\":\"mixed\""))

        client.createChannelToken(
            channelId = "general",
            request = CreateTokenRequest(
                identity = "alice",
                displayName = "Alice",
                preferredAudioMixMode = DownlinkAudioMode.Direct,
            ),
        )
        val req2 = server.takeRequest()
        assertTrue(req2.body.readUtf8().contains("\"preferred_audio_mix_mode\":\"direct\""))

        val prevJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.PREV_SECRET"
        val refreshReq = RefreshTokenRequest(
            identity = "alice",
            displayName = "Alice",
            previousToken = prevJwt,
            preferredAudioMixMode = DownlinkAudioMode.Mixed,
        )
        assertFalse(refreshReq.toString().contains("PREV_SECRET"))
        client.refreshChannelToken(channelId = "general", request = refreshReq)
        val req3 = server.takeRequest()
        assertEquals("POST", req3.method)
        assertEquals("/api/v1/channels/general/token/refresh", req3.path)
        assertEquals("no-store", req3.getHeader("Cache-Control"))
        val body3 = req3.body.readUtf8()
        assertTrue(body3.contains("\"preferred_audio_mix_mode\":\"mixed\""))
        assertTrue(body3.contains("\"previous_token\":\"$prevJwt\""))
    }

    @Test
    fun `GET PUT DELETE audio-mix preferences authenticate strictly with join token and redact secrets on error`() = runTest {
        val joinJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.SENSITIVE_JOIN_JWT"
        val prefsJson = """
            {
              "channel_id": "general",
              "room_name": "mumbo-general",
              "listener_identity": "alice",
              "mode": "mixed",
              "reason": "default",
              "preferred_mode": "mixed",
              "mixer_identity": "mumbo-mixer",
              "mix_track_name": "mumbo-mix:alice",
              "sample_rate_hz": 48000,
              "channels": 2,
              "speakers": {
                "bob": { "volume": 1.75, "muted": false, "split": true }
              },
              "revision": 7,
              "applied_revision": 7,
              "sync_state": "applied"
            }
        """.trimIndent()
        server.enqueue(MockResponse().setResponseCode(200).setBody(prefsJson))
        server.enqueue(MockResponse().setResponseCode(200).setBody(prefsJson))
        server.enqueue(MockResponse().setResponseCode(200).setBody(prefsJson))
        server.enqueue(
            MockResponse().setResponseCode(401).setBody(
                """{"error":{"code":"unauthorized","message":"bad token $joinJwt"}}""",
            ),
        )

        val fetched = client.getAudioMixPreferences("general", joinJwt)
        assertNotNull(fetched)
        assertEquals(7L, fetched!!.revision)
        assertEquals(AudioMixSyncState.Applied, fetched.syncState)
        val getReq = server.takeRequest()
        assertEquals("GET", getReq.method)
        assertEquals("/api/v1/channels/general/audio-mix/preferences", getReq.path)
        assertEquals("Bearer $joinJwt", getReq.getHeader("Authorization"))
        assertEquals("no-store", getReq.getHeader("Cache-Control"))

        val updated = client.putAudioMixPreferences(
            channelId = "general",
            joinToken = joinJwt,
            request = AudioMixPreferencesUpdate(
                mode = DownlinkAudioMode.Mixed,
                speakers = mapOf(
                    "bob" to SpeakerMixPreference(volume = 1.75, muted = false, split = true),
                    "mumbo-mixer" to SpeakerMixPreference(volume = 2.0, muted = true, split = true),
                    " bad " to SpeakerMixPreference(volume = 2.0),
                    "default_speaker" to SpeakerMixPreference(volume = 1.0, muted = false, split = false),
                ),
            ),
        )
        assertNotNull(updated)
        val putReq = server.takeRequest()
        assertEquals("PUT", putReq.method)
        assertEquals("/api/v1/channels/general/audio-mix/preferences", putReq.path)
        assertEquals("Bearer $joinJwt", putReq.getHeader("Authorization"))
        assertEquals("no-store", putReq.getHeader("Cache-Control"))
        val putBody = putReq.body.readUtf8()
        assertTrue(putBody.contains("\"mode\":\"mixed\""))
        assertTrue(putBody.contains("\"bob\""))
        assertFalse(putBody.contains("mumbo-mixer"))
        assertFalse(putBody.contains(" bad "))
        assertFalse(putBody.contains("default_speaker"))

        val deleted = client.deleteAudioMixPreferences("general", joinJwt)
        assertNotNull(deleted)
        val delReq = server.takeRequest()
        assertEquals("DELETE", delReq.method)
        assertEquals("/api/v1/channels/general/audio-mix/preferences", delReq.path)
        assertEquals("Bearer $joinJwt", delReq.getHeader("Authorization"))
        assertEquals("no-store", delReq.getHeader("Cache-Control"))

        try {
            client.getAudioMixPreferences("general", joinJwt)
            fail("Expected HttpError for HTTP 401")
        } catch (err: MumboApiException.HttpError) {
            assertEquals(401, err.statusCode)
            assertFalse(err.message.orEmpty().contains("SENSITIVE_JOIN_JWT"))
            assertFalse(err.detailMessage.contains("SENSITIVE_JOIN_JWT"))
            assertTrue(err.detailMessage.contains("<redacted>"))
        }
    }

    @Test
    fun `legacy server 404 and 501 degrade silently to null without throwing`() = runTest {
        val joinJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.LEGACY_TOK"
        server.enqueue(MockResponse().setResponseCode(404).setBody("""{"error":{"code":"not_found","message":"missing"}}"""))
        server.enqueue(MockResponse().setResponseCode(501).setBody("""{"error":{"code":"not_implemented","message":"nope"}}"""))
        server.enqueue(MockResponse().setResponseCode(503).setBody("""{"error":{"code":"mixer_disabled","message":"off"}}"""))

        assertNull(client.getAudioMixPreferences("general", joinJwt))
        assertNull(client.putAudioMixPreferences("general", joinJwt, AudioMixPreferencesUpdate(mode = DownlinkAudioMode.Mixed)))
        assertNull(client.deleteAudioMixPreferences("general", joinJwt))
    }

    @Test
    fun `SpeakerMixPreference sanitizes volumes rejects invalid keys and round-trips`() {
        assertFalse(SpeakerMixPreference.isValidSpeakerKey(""))
        assertFalse(SpeakerMixPreference.isValidSpeakerKey(" alice"))
        assertFalse(SpeakerMixPreference.isValidSpeakerKey("alice "))
        assertFalse(SpeakerMixPreference.isValidSpeakerKey("ali\nce"))
        assertFalse(SpeakerMixPreference.isValidSpeakerKey("mumbo-mixer"))
        assertFalse(SpeakerMixPreference.isValidSpeakerKey("MUMBO-MIXER"))
        assertTrue(SpeakerMixPreference.isValidSpeakerKey("alice"))

        val sanitized = SpeakerMixPreference(volume = Double.NaN, muted = false, split = true).sanitized()
        assertEquals(1.0, sanitized.volume, 0.0001)
        assertTrue(sanitized.split)

        val clampedHigh = SpeakerMixPreference(volume = 99.0).sanitized()
        assertEquals(3.0, clampedHigh.volume, 0.0001)
        val clampedLow = SpeakerMixPreference(volume = -2.0).sanitized()
        assertEquals(0.0, clampedLow.volume, 0.0001)

        val update = AudioMixPreferencesUpdate(
            mode = DownlinkAudioMode.Direct,
            speakers = emptyMap(),
        )
        val encoded = json.encodeToString(update)
        assertTrue(encoded.contains("\"speakers\":{}"))
        assertTrue(encoded.contains("\"mode\":\"direct\""))
    }
}
