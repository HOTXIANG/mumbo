package com.mumbo.core.voice

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyStore
import java.util.concurrent.atomic.AtomicLong
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlin.math.sqrt

/**
 * Redacted wrapper for local-only speaker embedding bytes.
 *
 * Never exposes vector bytes via [toString]. Call [zeroize] when discarding or wiping.
 */
class VoiceprintEmbedding(rawBytes: ByteArray) {
    private val data: ByteArray = rawBytes.copyOf()

    @Volatile
    var isZeroized: Boolean = false
        private set

    val sizeBytes: Int
        get() = data.size

    val dimension: Int
        get() = data.size / Float.SIZE_BYTES

    init {
        require(data.isNotEmpty() && data.size <= LocalVoiceprintStore.MAX_VOICEPRINT_BYTES) {
            "Voiceprint embedding size must be in 1..${LocalVoiceprintStore.MAX_VOICEPRINT_BYTES} bytes"
        }
    }

    /** Returns a defensive copy of the raw embedding bytes. */
    fun copyBytes(): ByteArray {
        check(!isZeroized) { "Voiceprint embedding has been zeroized" }
        return data.copyOf()
    }

    /** Decodes little-endian float32 embedding values. */
    fun toFloatArray(): FloatArray {
        check(!isZeroized) { "Voiceprint embedding has been zeroized" }
        require(data.size % Float.SIZE_BYTES == 0) { "Embedding byte length must be a multiple of 4" }
        val buf = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN)
        val out = FloatArray(data.size / Float.SIZE_BYTES)
        for (i in out.indices) {
            val v = buf.getFloat()
            require(v.isFinite()) { "Embedding contains non-finite value" }
            out[i] = v
        }
        return out
    }

    /** Overwrites the in-memory embedding buffer with zeros. */
    fun zeroize() {
        data.fill(0)
        isZeroized = true
    }

    override fun toString(): String =
        "VoiceprintEmbedding(bytes=${data.size}, zeroized=$isZeroized, data=<redacted>)"

    companion object {
        const val MAX_FLOAT_DIMENSION: Int = 4_096

        fun fromFloatArray(values: FloatArray): VoiceprintEmbedding {
            require(values.isNotEmpty() && values.size <= MAX_FLOAT_DIMENSION) {
                "Embedding float dimension must be in 1..$MAX_FLOAT_DIMENSION"
            }
            val bytes = ByteArray(values.size * Float.SIZE_BYTES)
            val buf = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            for (v in values) {
                require(v.isFinite()) { "Embedding contains non-finite value" }
                buf.putFloat(v)
            }
            return try {
                VoiceprintEmbedding(bytes)
            } finally {
                bytes.fill(0)
            }
        }

        /** Computes bounded cosine similarity in `[-1f, 1f]` for L2a speaker gating. */
        fun cosineSimilarity(a: FloatArray, b: FloatArray): Float {
            require(a.isNotEmpty() && a.size == b.size) { "Embedding vectors must be non-empty and equal length" }
            var dot = 0.0
            var normA = 0.0
            var normB = 0.0
            for (i in a.indices) {
                val av = if (a[i].isFinite()) a[i].toDouble() else 0.0
                val bv = if (b[i].isFinite()) b[i].toDouble() else 0.0
                dot += av * bv
                normA += av * av
                normB += bv * bv
            }
            val denom = sqrt(normA) * sqrt(normB)
            if (denom <= 1e-12 || !denom.isFinite()) {
                return 0f
            }
            return (dot / denom).toFloat().coerceIn(-1f, 1f)
        }
    }
}

/** Envelope encryption seam allowing Android Keystore in production and AES-GCM fakes in JVM tests. */
interface VoiceprintCipher {
    fun encrypt(plaintext: ByteArray): ByteArray
    fun decrypt(ciphertext: ByteArray): ByteArray
    fun deleteKey() {}
}

/**
 * Hardware-backed (where supported) Android Keystore AES-256-GCM envelope cipher.
 * Envelope format: `[version=1][ivLen=12][iv...][gcmCiphertext+128bitTag]`.
 */
class AndroidKeyStoreVoiceprintCipher(
    private val keyAlias: String = DEFAULT_KEY_ALIAS,
) : VoiceprintCipher {

    override fun encrypt(plaintext: ByteArray): ByteArray {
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
        return out
    }

    override fun decrypt(ciphertext: ByteArray): ByteArray {
        require(ciphertext.size > 2 + GCM_IV_LENGTH + 16) { "Voiceprint envelope is truncated" }
        require(ciphertext[0] == ENVELOPE_VERSION) { "Unsupported voiceprint envelope version" }
        val ivLen = ciphertext[1].toInt() and 0xFF
        require(ivLen in 12..16 && ciphertext.size > 2 + ivLen + 16) { "Invalid voiceprint envelope IV" }
        val iv = ciphertext.copyOfRange(2, 2 + ivLen)
        val body = ciphertext.copyOfRange(2 + ivLen, ciphertext.size)
        val secretKey = loadExistingKey()
            ?: throw VoiceprintStorageException("Voiceprint Keystore key unavailable")
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, secretKey, GCMParameterSpec(GCM_TAG_BITS, iv))
        return cipher.doFinal(body)
    }

    override fun deleteKey() {
        runCatching {
            val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
            if (keyStore.containsAlias(keyAlias)) {
                keyStore.deleteEntry(keyAlias)
            }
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
        const val DEFAULT_KEY_ALIAS: String = "mumbo.voiceprint.aes256gcm.v1"
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val ENVELOPE_VERSION: Byte = 1
        private const val GCM_IV_LENGTH = 12
        private const val GCM_TAG_BITS = 128
    }
}

/** Redacted exception thrown by [LocalVoiceprintStore] without exposing paths or biometric data. */
class VoiceprintStorageException(message: String) : IOException(message)

/**
 * Zero-upload local voiceprint store rooted strictly inside `noBackupFilesDir/voiceprint/`.
 *
 * Privacy invariants (ADR 0006 §7):
 * - Never uses `SharedPreferences`, external storage, or cloud-synced directories.
 * - Encrypts stored bytes with [VoiceprintCipher] (`AndroidKeyStoreVoiceprintCipher` in [fromContext]).
 * - Rejects symlinks and path traversal.
 * - Zero-overwrites persisted files before deletion on [clear].
 * - Redacts all biometric bytes and paths in [toString].
 */
class LocalVoiceprintStore(
    private val voiceprintDir: File,
    private val cipher: VoiceprintCipher,
    private val fileName: String = DEFAULT_FILE_NAME,
) {
    init {
        VoiceModelValidation.validateModelId(fileName)
    }

    @Synchronized
    fun save(embedding: VoiceprintEmbedding) {
        val raw = embedding.copyBytes()
        try {
            save(raw)
        } finally {
            raw.fill(0)
        }
    }

    @Synchronized
    fun save(rawBytes: ByteArray) {
        require(rawBytes.isNotEmpty() && rawBytes.size <= MAX_VOICEPRINT_BYTES) {
            "Voiceprint size must be in 1..$MAX_VOICEPRINT_BYTES bytes"
        }
        val plaintextCopy = rawBytes.copyOf()
        var tempFile: File? = null
        try {
            ensureDirSafe()
            val target = resolveTargetFile()
            val encrypted = cipher.encrypt(plaintextCopy)
            require(encrypted.size <= MAX_ENCRYPTED_BYTES) { "Encrypted voiceprint exceeds max allowed size" }

            tempFile = resolveChildSafely("$fileName.tmp.${TEMP_COUNTER.getAndIncrement()}")
            FileOutputStream(tempFile, false).use { out ->
                out.write(encrypted)
                out.fd.sync()
            }
            applyOwnerOnlyPermissions(tempFile, isDirectory = false)

            if (VoiceModelValidation.isSymbolicLinkSafe(target)) {
                throw VoiceprintStorageException("Refused symbolic link at voiceprint destination")
            }
            if (!tempFile.renameTo(target)) {
                if (target.exists() && !VoiceModelValidation.isSymbolicLinkSafe(target)) {
                    zeroOverwriteFile(target)
                    target.delete()
                }
                if (!tempFile.renameTo(target)) {
                    throw VoiceprintStorageException("Atomic voiceprint save failed")
                }
            }
            applyOwnerOnlyPermissions(target, isDirectory = false)
            tempFile = null
        } catch (err: VoiceprintStorageException) {
            throw err
        } catch (err: IllegalArgumentException) {
            throw err
        } catch (_: Throwable) {
            throw VoiceprintStorageException("Failed to persist encrypted local voiceprint")
        } finally {
            plaintextCopy.fill(0)
            tempFile?.let { leftover ->
                if (leftover.exists() && !VoiceModelValidation.isSymbolicLinkSafe(leftover)) {
                    zeroOverwriteFile(leftover)
                    leftover.delete()
                }
            }
        }
    }

    @Synchronized
    fun load(): VoiceprintEmbedding? {
        return try {
            if (!voiceprintDir.exists()) return null
            if (!voiceprintDir.isDirectory || VoiceModelValidation.isSymbolicLinkSafe(voiceprintDir)) {
                throw VoiceprintStorageException("Voiceprint directory is unsafe")
            }
            val target = resolveTargetFile()
            if (!target.exists()) return null
            if (!target.isFile || VoiceModelValidation.isSymbolicLinkSafe(target)) {
                throw VoiceprintStorageException("Voiceprint file is unsafe")
            }
            val len = target.length()
            if (len <= 0L || len > MAX_ENCRYPTED_BYTES) {
                throw VoiceprintStorageException("Voiceprint file size is invalid")
            }
            val encrypted = FileInputStream(target).use { input ->
                input.readBytes()
            }
            val decrypted = cipher.decrypt(encrypted)
            try {
                VoiceprintEmbedding(decrypted)
            } finally {
                decrypted.fill(0)
            }
        } catch (err: VoiceprintStorageException) {
            throw err
        } catch (_: Throwable) {
            throw VoiceprintStorageException("Failed to load or decrypt local voiceprint")
        }
    }

    @Synchronized
    fun exists(): Boolean = runCatching {
        if (!voiceprintDir.exists() || !voiceprintDir.isDirectory) return@runCatching false
        if (VoiceModelValidation.isSymbolicLinkSafe(voiceprintDir)) return@runCatching false
        val target = resolveTargetFile()
        target.exists() && target.isFile && !VoiceModelValidation.isSymbolicLinkSafe(target) && target.length() > 0L
    }.getOrDefault(false)

    /**
     * Zero-overwrites persisted voiceprint files and temporary files before deleting them,
     * and deletes the backing encryption key.
     */
    @Synchronized
    fun clear(): Boolean {
        var removedAny = false
        if (voiceprintDir.exists() && voiceprintDir.isDirectory && !VoiceModelValidation.isSymbolicLinkSafe(voiceprintDir)) {
            voiceprintDir.listFiles()?.forEach { child ->
                if (child.isFile && !VoiceModelValidation.isSymbolicLinkSafe(child)) {
                    zeroOverwriteFile(child)
                    if (child.delete()) {
                        removedAny = true
                    }
                }
            }
        }
        cipher.deleteKey()
        return removedAny
    }

    override fun toString(): String =
        "LocalVoiceprintStore(enrolled=${exists()}, data=<redacted>)"

    private fun ensureDirSafe() {
        if (voiceprintDir.exists()) {
            if (!voiceprintDir.isDirectory || VoiceModelValidation.isSymbolicLinkSafe(voiceprintDir)) {
                throw VoiceprintStorageException("Voiceprint directory is unsafe")
            }
        } else {
            if (!voiceprintDir.mkdirs()) {
                throw VoiceprintStorageException("Failed to create voiceprint directory")
            }
            if (VoiceModelValidation.isSymbolicLinkSafe(voiceprintDir)) {
                throw VoiceprintStorageException("Voiceprint directory is unsafe")
            }
        }
        applyOwnerOnlyPermissions(voiceprintDir, isDirectory = true)
    }

    private fun resolveTargetFile(): File = resolveChildSafely(fileName)

    private fun resolveChildSafely(name: String): File {
        if (name.isEmpty() || name.contains('/') || name.contains('\\') || name.contains("..")) {
            throw VoiceprintStorageException("Unsafe voiceprint file name")
        }
        val rootCanonical = voiceprintDir.canonicalFile
        val child = File(voiceprintDir, name)
        val childCanonical = child.canonicalFile
        if (childCanonical.parentFile != rootCanonical) {
            throw VoiceprintStorageException("Resolved voiceprint path escapes directory")
        }
        if (VoiceModelValidation.isSymbolicLinkSafe(child)) {
            throw VoiceprintStorageException("Refused symbolic link inside voiceprint directory")
        }
        return child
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
        const val VOICEPRINT_DIR_NAME: String = "voiceprint"
        const val DEFAULT_FILE_NAME: String = "voiceprint.enc"
        const val MAX_VOICEPRINT_BYTES: Int = 1024 * 1024 // 1 MiB
        private const val MAX_ENCRYPTED_BYTES: Int = MAX_VOICEPRINT_BYTES + 4096
        private val TEMP_COUNTER = AtomicLong(1L)

        /** Creates a store rooted strictly inside `context.noBackupFilesDir/voiceprint/` with Keystore AES-256-GCM. */
        fun fromContext(
            context: Context,
            keyAlias: String = AndroidKeyStoreVoiceprintCipher.DEFAULT_KEY_ALIAS,
        ): LocalVoiceprintStore = LocalVoiceprintStore(
            voiceprintDir = File(context.noBackupFilesDir, VOICEPRINT_DIR_NAME),
            cipher = AndroidKeyStoreVoiceprintCipher(keyAlias),
        )
    }
}
