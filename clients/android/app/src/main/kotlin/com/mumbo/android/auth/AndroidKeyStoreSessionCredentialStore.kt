package com.mumbo.android.auth

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.mumbo.core.network.AccountAuthValidation
import com.mumbo.core.network.MumboApiClient
import com.mumbo.core.network.SavedIdentitySummary
import com.mumbo.core.network.SessionCredentialStore
import com.mumbo.core.network.SessionCredentialStoreUnavailableException
import com.mumbo.core.network.StoredAccountPassword
import com.mumbo.core.network.StoredAuthSession
import com.mumbo.core.network.canonicalAuthServerUrl
import kotlinx.serialization.json.Json
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.security.KeyStore
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Envelope cipher seam allowing AndroidKeyStore AES-256-GCM in production and fakes in tests.
 * Uses a dedicated key alias separate from voiceprint storage (`LocalVoiceprintStore`).
 */
interface SessionCredentialCipher {
    fun encrypt(plaintext: ByteArray): ByteArray
    fun decrypt(ciphertext: ByteArray): ByteArray
}

/**
 * Hardware-backed (where available) AndroidKeyStore AES-256-GCM envelope cipher.
 * Envelope format: `[version=1][ivLen=12][iv...][gcmCiphertext+128bitTag]`.
 */
class AndroidKeyStoreSessionCredentialCipher(
    private val keyAlias: String = DEFAULT_KEY_ALIAS,
) : SessionCredentialCipher {

    override fun encrypt(plaintext: ByteArray): ByteArray {
        return try {
            val secretKey = getOrCreateKey()
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.ENCRYPT_MODE, secretKey)
            val iv = cipher.iv
            val encrypted = cipher.doFinal(plaintext)
            val out = ByteArray(2 + iv.size + encrypted.size)
            out[0] = ENVELOPE_VERSION
            out[1] = iv.size.toByte()
            System.arraycopy(iv, 0, out, 2, iv.size)
            System.arraycopy(encrypted, 0, out, 2 + iv.size, encrypted.size)
            out
        } catch (err: SessionCredentialStoreUnavailableException) {
            throw err
        } catch (err: Throwable) {
            throw SessionCredentialStoreUnavailableException("Encrypted session storage is unavailable.", err)
        }
    }

    override fun decrypt(ciphertext: ByteArray): ByteArray {
        if (ciphertext.size <= 2 + GCM_IV_LENGTH + 16 || ciphertext[0] != ENVELOPE_VERSION) {
            throw SessionCredentialStoreUnavailableException("Stored session envelope is unreadable.")
        }
        val ivLen = ciphertext[1].toInt() and 0xFF
        if (ivLen !in 12..16 || ciphertext.size <= 2 + ivLen + 16) {
            throw SessionCredentialStoreUnavailableException("Stored session envelope is unreadable.")
        }
        return try {
            val iv = ciphertext.copyOfRange(2, 2 + ivLen)
            val body = ciphertext.copyOfRange(2 + ivLen, ciphertext.size)
            val secretKey = loadExistingKey()
                ?: throw SessionCredentialStoreUnavailableException("Session encryption key is unavailable.")
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, secretKey, GCMParameterSpec(GCM_TAG_BITS, iv))
            cipher.doFinal(body)
        } catch (err: SessionCredentialStoreUnavailableException) {
            throw err
        } catch (err: Throwable) {
            throw SessionCredentialStoreUnavailableException("Stored session could not be decrypted.", err)
        }
    }

    private fun loadExistingKey(): SecretKey? {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        return keyStore.getKey(keyAlias, null) as? SecretKey
    }

    private fun getOrCreateKey(): SecretKey {
        loadExistingKey()?.let { return it }
        val keyGenerator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        val spec = KeyGenParameterSpec.Builder(
            keyAlias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .build()
        keyGenerator.init(spec)
        return keyGenerator.generateKey()
    }

    companion object {
        const val DEFAULT_KEY_ALIAS: String = "mumbo.auth_session.aes256gcm.v1"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val ENVELOPE_VERSION: Byte = 1
        private const val GCM_IV_LENGTH = 12
        private const val GCM_TAG_BITS = 128
    }
}

/**
 * Zero-new-dependency encrypted [SessionCredentialStore] rooted strictly inside
 * `context.noBackupFilesDir/auth/` (excluded from Auto Backup and cloud device transfer).
 *
 * Security invariants:
 * - Never writes tokens/credentials to `SharedPreferences`, plaintext files, logs, or external storage.
 * - Uses SHA-256 hex digest of canonical server URL as filename (prevents path traversal and leaks no hostnames).
 * - Rejects symbolic links and verifies canonical directory containment (API 24+ safe).
 * - Zero-overwrites ciphertext files before deletion on [clear].
 * - Preserves ciphertext on transient Keystore unavailability and throws [SessionCredentialStoreUnavailableException].
 */
class AndroidKeyStoreSessionCredentialStore(
    private val authDir: File,
    private val cipher: SessionCredentialCipher,
    private val json: Json = MumboApiClient.defaultJson(),
) : SessionCredentialStore {

    @Synchronized
    override fun load(serverUrl: String): StoredAuthSession? {
        val canonicalUrl = canonicalAuthServerUrl(serverUrl) ?: return null
        val plaintext = readEncryptedPayload(prefix = SESSION_FILE_PREFIX, canonicalUrl = canonicalUrl)
            ?: return null
        return try {
            val decoded = json.decodeFromString(StoredAuthSession.serializer(), String(plaintext, Charsets.UTF_8))
            if (canonicalAuthServerUrl(decoded.serverUrl) != canonicalUrl) {
                throw SessionCredentialStoreUnavailableException("Stored session scope mismatch.")
            }
            decoded
        } catch (err: SessionCredentialStoreUnavailableException) {
            throw err
        } catch (err: Throwable) {
            throw SessionCredentialStoreUnavailableException("Stored session payload is unreadable.", err)
        } finally {
            plaintext.fill(0)
        }
    }

    @Synchronized
    override fun save(session: StoredAuthSession) {
        val canonicalUrl = canonicalAuthServerUrl(session.serverUrl)
            ?: throw IllegalArgumentException("Invalid server URL for credential storage")
        val normalized = session.copy(serverUrl = canonicalUrl)
        val plaintext = json.encodeToString(StoredAuthSession.serializer(), normalized).toByteArray(Charsets.UTF_8)
        writeEncryptedPayload(prefix = SESSION_FILE_PREFIX, canonicalUrl = canonicalUrl, plaintext = plaintext)
    }

    @Synchronized
    override fun clear(serverUrl: String) {
        deleteEncryptedPayload(prefix = SESSION_FILE_PREFIX, serverUrl = serverUrl)
    }

    @Synchronized
    override fun loadPassword(serverUrl: String, expectedUsername: String): String? {
        val canonicalUrl = canonicalAuthServerUrl(serverUrl) ?: return null
        val expected = AccountAuthValidation.normalizedUsername(expectedUsername)
        if (expected.isEmpty()) return null
        val record = readPasswordRecord(canonicalUrl) ?: return null
        if (record.normalizedUsername.isEmpty() || record.normalizedUsername != expected) {
            return null
        }
        return record.password.takeIf { it.isNotEmpty() }
    }

    @Synchronized
    override fun loadSavedPasswordUsername(serverUrl: String): String? {
        val canonicalUrl = canonicalAuthServerUrl(serverUrl) ?: return null
        val record = readPasswordRecord(canonicalUrl) ?: return null
        return record.normalizedUsername.takeIf { it.isNotEmpty() }
    }

    @Synchronized
    override fun savePassword(serverUrl: String, username: String, password: String) {
        val canonicalUrl = canonicalAuthServerUrl(serverUrl)
            ?: throw IllegalArgumentException("Invalid server URL for credential storage")
        val normalizedUser = AccountAuthValidation.normalizedUsername(username)
        require(normalizedUser.isNotEmpty()) { "Username is required for saved password storage" }
        require(password.isNotEmpty()) { "Password must not be empty" }
        val record = StoredAccountPassword(
            serverUrl = canonicalUrl,
            username = normalizedUser,
            password = password,
        )
        val plaintext = json.encodeToString(StoredAccountPassword.serializer(), record).toByteArray(Charsets.UTF_8)
        writeEncryptedPayload(prefix = PASSWORD_FILE_PREFIX, canonicalUrl = canonicalUrl, plaintext = plaintext)
    }

    @Synchronized
    override fun clearPassword(serverUrl: String) {
        deleteEncryptedPayload(prefix = PASSWORD_FILE_PREFIX, serverUrl = serverUrl)
    }

    @Synchronized
    override fun loadSavedIdentitySummaries(knownServerUrls: Collection<String>): Map<String, SavedIdentitySummary> =
        super.loadSavedIdentitySummaries(knownServerUrls)

    override fun toString(): String = "AndroidKeyStoreSessionCredentialStore(data=<redacted>)"

    private fun readPasswordRecord(canonicalUrl: String): StoredAccountPassword? {
        val plaintext = readEncryptedPayload(prefix = PASSWORD_FILE_PREFIX, canonicalUrl = canonicalUrl)
            ?: return null
        return try {
            val decoded = json.decodeFromString(StoredAccountPassword.serializer(), String(plaintext, Charsets.UTF_8))
            if (canonicalAuthServerUrl(decoded.serverUrl) != canonicalUrl) {
                throw SessionCredentialStoreUnavailableException("Stored password scope mismatch.")
            }
            decoded
        } catch (err: SessionCredentialStoreUnavailableException) {
            throw err
        } catch (err: Throwable) {
            throw SessionCredentialStoreUnavailableException("Stored password payload is unreadable.", err)
        } finally {
            plaintext.fill(0)
        }
    }

    private fun readEncryptedPayload(prefix: String, canonicalUrl: String): ByteArray? {
        if (authDir.exists() && (!authDir.isDirectory || isSymbolicLinkSafe(authDir))) {
            throw SessionCredentialStoreUnavailableException("Session storage directory is unsafe.")
        }
        val target = resolveScopedFileSafely(prefix, canonicalUrl)
        if (!target.exists()) return null
        if (!target.isFile || isSymbolicLinkSafe(target)) {
            throw SessionCredentialStoreUnavailableException("Stored session entry is unsafe.")
        }
        val length = target.length()
        if (length <= 0L || length > MAX_ENCRYPTED_BYTES) {
            throw SessionCredentialStoreUnavailableException("Stored session entry is unreadable.")
        }
        val encrypted = try {
            target.readBytes()
        } catch (err: Throwable) {
            throw SessionCredentialStoreUnavailableException("Unable to read stored session.", err)
        }
        return cipher.decrypt(encrypted)
    }

    private fun writeEncryptedPayload(prefix: String, canonicalUrl: String, plaintext: ByteArray) {
        var tempFile: File? = null
        try {
            if (plaintext.size > MAX_PLAINTEXT_BYTES) {
                throw SessionCredentialStoreUnavailableException("Session payload exceeds storage limit.")
            }
            ensureDirSafe()
            val target = resolveScopedFileSafely(prefix, canonicalUrl)
            val encrypted = cipher.encrypt(plaintext)
            if (encrypted.size > MAX_ENCRYPTED_BYTES) {
                throw SessionCredentialStoreUnavailableException("Encrypted session exceeds storage limit.")
            }
            tempFile = resolveChildSafely("${target.name}.tmp.${TEMP_COUNTER.getAndIncrement()}")
            FileOutputStream(tempFile, false).use { out ->
                out.write(encrypted)
                out.fd.sync()
            }
            applyOwnerOnlyPermissions(tempFile, isDirectory = false)
            if (!tempFile.renameTo(target)) {
                zeroOverwriteFile(tempFile)
                tempFile.delete()
                throw SessionCredentialStoreUnavailableException("Unable to commit encrypted session.")
            }
            applyOwnerOnlyPermissions(target, isDirectory = false)
            tempFile = null
        } catch (err: SessionCredentialStoreUnavailableException) {
            throw err
        } catch (err: Throwable) {
            throw SessionCredentialStoreUnavailableException("Unable to persist encrypted session.", err)
        } finally {
            plaintext.fill(0)
            tempFile?.let { tmp ->
                zeroOverwriteFile(tmp)
                tmp.delete()
            }
        }
    }

    private fun deleteEncryptedPayload(prefix: String, serverUrl: String) {
        val canonicalUrl = canonicalAuthServerUrl(serverUrl) ?: return
        runCatching {
            val target = resolveScopedFileSafely(prefix, canonicalUrl)
            if (target.exists() && target.isFile && !isSymbolicLinkSafe(target)) {
                zeroOverwriteFile(target)
                target.delete()
            }
        }
    }

    private fun ensureDirSafe() {
        if (authDir.exists()) {
            if (!authDir.isDirectory || isSymbolicLinkSafe(authDir)) {
                throw SessionCredentialStoreUnavailableException("Session storage directory is unsafe.")
            }
        } else {
            if (!authDir.mkdirs()) {
                throw SessionCredentialStoreUnavailableException("Failed to create session storage directory.")
            }
            if (isSymbolicLinkSafe(authDir)) {
                throw SessionCredentialStoreUnavailableException("Session storage directory is unsafe.")
            }
        }
        applyOwnerOnlyPermissions(authDir, isDirectory = true)
    }

    private fun resolveScopedFileSafely(prefix: String, canonicalUrl: String): File {
        val digest = MessageDigest.getInstance("SHA-256").digest(canonicalUrl.toByteArray(Charsets.UTF_8))
        val hex = buildString(digest.size * 2) {
            for (b in digest) {
                val value = b.toInt() and 0xFF
                append(HEX_CHARS[value ushr 4])
                append(HEX_CHARS[value and 0x0F])
            }
        }
        return resolveChildSafely("${prefix}${hex}.enc")
    }

    private fun resolveChildSafely(name: String): File {
        if (name.isEmpty() || name.contains('/') || name.contains('\\') || name.contains("..")) {
            throw SessionCredentialStoreUnavailableException("Unsafe session file name.")
        }
        val rootCanonical = authDir.canonicalFile
        val child = File(authDir, name)
        val childCanonical = child.canonicalFile
        if (childCanonical.parentFile != rootCanonical) {
            throw SessionCredentialStoreUnavailableException("Resolved session path escapes directory.")
        }
        if (isSymbolicLinkSafe(child)) {
            throw SessionCredentialStoreUnavailableException("Refused symbolic link inside session directory.")
        }
        return child
    }

    private fun isSymbolicLinkSafe(file: File): Boolean {
        val canonical = runCatching { file.canonicalFile }.getOrElse { return true }
        val parentCanonical = file.parentFile?.let { runCatching { it.canonicalFile }.getOrNull() }
        if (parentCanonical != null) {
            val expectedCanonical = File(parentCanonical, file.name)
            if (canonical != expectedCanonical) {
                return true
            }
        }
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            runCatching { java.nio.file.Files.isSymbolicLink(file.toPath()) }.getOrDefault(false)
        } else {
            false
        }
    }

    private fun zeroOverwriteFile(file: File) {
        runCatching {
            val length = file.length()
            if (length <= 0L || length > MAX_ENCRYPTED_BYTES) return
            val zeros = ByteArray(4096)
            RandomAccessFile(file, "rws").use { raf ->
                raf.seek(0L)
                var remaining = length
                while (remaining > 0L) {
                    val toWrite = minOf(remaining, zeros.size.toLong()).toInt()
                    raf.write(zeros, 0, toWrite)
                    remaining -= toWrite.toLong()
                }
                raf.fd.sync()
            }
        }
    }

    private fun applyOwnerOnlyPermissions(file: File, isDirectory: Boolean) {
        runCatching {
            file.setReadable(false, false)
            file.setReadable(true, true)
            file.setWritable(false, false)
            file.setWritable(true, true)
            file.setExecutable(false, false)
            if (isDirectory) {
                file.setExecutable(true, true)
            }
        }
    }

    companion object {
        const val AUTH_DIR_NAME: String = "auth"
        private const val SESSION_FILE_PREFIX: String = "session_"
        private const val PASSWORD_FILE_PREFIX: String = "password_"
        private const val MAX_PLAINTEXT_BYTES: Int = 64 * 1024
        private const val MAX_ENCRYPTED_BYTES: Int = MAX_PLAINTEXT_BYTES + 4096
        private val HEX_CHARS = charArrayOf(
            '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f',
        )
        private val TEMP_COUNTER = AtomicLong(1L)

        /** Creates a store rooted strictly inside `context.noBackupFilesDir/auth/` with Keystore AES-256-GCM. */
        fun fromContext(
            context: Context,
            keyAlias: String = AndroidKeyStoreSessionCredentialCipher.DEFAULT_KEY_ALIAS,
        ): AndroidKeyStoreSessionCredentialStore = AndroidKeyStoreSessionCredentialStore(
            authDir = File(context.noBackupFilesDir, AUTH_DIR_NAME),
            cipher = AndroidKeyStoreSessionCredentialCipher(keyAlias),
        )
    }
}
