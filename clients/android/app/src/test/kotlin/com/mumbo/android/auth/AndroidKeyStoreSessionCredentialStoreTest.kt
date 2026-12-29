package com.mumbo.android.auth

import com.mumbo.core.network.AuthUser
import com.mumbo.core.network.SessionCredentialStoreUnavailableException
import com.mumbo.core.network.StoredAuthSession
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files

class AndroidKeyStoreSessionCredentialStoreTest {

    private lateinit var tempDir: File
    private lateinit var cipher: FakeXorCipher
    private lateinit var store: AndroidKeyStoreSessionCredentialStore

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("mumbo-auth-store-test-").toFile()
        cipher = FakeXorCipher()
        store = AndroidKeyStoreSessionCredentialStore(authDir = File(tempDir, "auth"), cipher = cipher)
    }

    @After
    fun tearDown() {
        tempDir.deleteRecursively()
    }

    @Test
    fun `encrypts session and password scoped by canonical URL without plaintext on disk`() {
        val secretAccess = "mbs_super_secret_access"
        val secretRefresh = "mbr_super_secret_refresh"
        val secretPassword = "my-secret-password-42"

        store.save(
            StoredAuthSession(
                serverUrl = "HTTPS://Voice.Example.TEST:443/",
                user = AuthUser("usr_alice_01", "Alice", "alice", "local"),
                accessToken = secretAccess,
                accessExpiresAt = "2026-12-29T12:00:00Z",
                refreshToken = secretRefresh,
                refreshExpiresAt = "2027-01-29T12:00:00Z",
                familyId = "fam_01",
                authMethod = "local_login",
            ),
        )
        store.savePassword("https://voice.example.test", "Alice", secretPassword)

        val files = File(tempDir, "auth").listFiles().orEmpty()
        assertEquals(2, files.size)
        for (file in files) {
            assertFalse(file.name.contains("voice.example.test"))
            val raw = String(file.readBytes(), Charsets.ISO_8859_1)
            assertFalse(raw.contains(secretAccess))
            assertFalse(raw.contains(secretRefresh))
            assertFalse(raw.contains(secretPassword))
        }

        assertEquals("alice", store.loadSavedPasswordUsername("https://voice.example.test"))
        assertEquals(secretPassword, store.loadPassword("https://voice.example.test", "ALICE"))
        // Mismatched username strictly fails closed.
        assertNull(store.loadPassword("https://voice.example.test", "bob"))
        assertFalse(store.toString().contains(secretPassword))

        val summaries = store.loadSavedIdentitySummaries(listOf("https://voice.example.test"))
        val summary = summaries["https://voice.example.test"]
        assertNotNull(summary)
        assertTrue(summary!!.isSignedInAccount)
        assertTrue(summary.hasRememberedPasswordFor("alice"))
        assertFalse(summary.hasRememberedPasswordFor("bob"))
        assertFalse(summary.toString().contains("usr_alice_01"))
        assertFalse(summary.toString().contains(secretPassword))

        // Clearing password preserves session.
        store.clearPassword("https://voice.example.test/")
        assertNull(store.loadPassword("https://voice.example.test", "alice"))
        assertNotNull(store.load("https://voice.example.test"))

        // Re-save password and clearAll wipes both.
        store.savePassword("https://voice.example.test", "alice", secretPassword)
        store.clearAll("https://voice.example.test")
        assertNull(store.load("https://voice.example.test"))
        assertNull(store.loadPassword("https://voice.example.test", "alice"))
        assertEquals(0, File(tempDir, "auth").listFiles().orEmpty().size)
    }

    @Test
    fun `ownerless password payload fails closed and locked cipher surfaces locked summary`() {
        val rawOwnerless = """{"serverUrl":"https://voice.example.test","username":"","password":"leaked-password"}"""
        val authDir = File(tempDir, "auth").apply { mkdirs() }
        val digest = java.security.MessageDigest.getInstance("SHA-256")
            .digest("https://voice.example.test".toByteArray(Charsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
        File(authDir, "password_$digest.enc").writeBytes(cipher.encrypt(rawOwnerless.toByteArray(Charsets.UTF_8)))

        assertNull(store.loadSavedPasswordUsername("https://voice.example.test"))
        assertNull(store.loadPassword("https://voice.example.test", "alice"))

        cipher.locked = true
        val summary = store.loadSavedIdentitySummaries(listOf("https://voice.example.test"))["https://voice.example.test"]
        assertNotNull(summary)
        assertTrue(summary!!.isCredentialStoreLocked)
    }

    private class FakeXorCipher : SessionCredentialCipher {
        @Volatile
        var locked: Boolean = false

        override fun encrypt(plaintext: ByteArray): ByteArray {
            if (locked) throw SessionCredentialStoreUnavailableException("locked")
            return ByteArray(plaintext.size) { idx -> (plaintext[idx].toInt() xor 0x5A).toByte() }
        }

        override fun decrypt(ciphertext: ByteArray): ByteArray {
            if (locked) throw SessionCredentialStoreUnavailableException("locked")
            return ByteArray(ciphertext.size) { idx -> (ciphertext[idx].toInt() xor 0x5A).toByte() }
        }
    }
}
