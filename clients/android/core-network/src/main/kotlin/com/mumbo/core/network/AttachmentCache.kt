package com.mumbo.core.network

import java.io.File
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermission
import java.util.EnumSet

/**
 * Thread-safe bounded in-memory LRU cache (with optional `0600` private-file cleanup tracking)
 * for authenticated image attachments.
 *
 * Entries are scoped by `(serverUrl, identity, attachmentId, variant)` — never by bearer tokens.
 * Call [clear] on disconnect, server switch, or identity switch so prior-room imagery is not retained.
 */
class AttachmentCache(
    private val maxBytes: Long = DEFAULT_MAX_BYTES,
    private val maxEntries: Int = DEFAULT_MAX_ENTRIES,
) {
    data class CacheKey(
        val serverUrl: String,
        val identity: String,
        val attachmentId: String,
        val variant: AttachmentVariant,
    )

    data class CacheEntry(
        val bytes: ByteArray,
        val mimeType: String,
        val eTag: String?,
    ) {
        val sizeBytes: Long get() = bytes.size.toLong()

        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is CacheEntry) return false
            return mimeType == other.mimeType &&
                eTag == other.eTag &&
                bytes.contentEquals(other.bytes)
        }

        override fun hashCode(): Int {
            var result = bytes.contentHashCode()
            result = 31 * result + mimeType.hashCode()
            result = 31 * result + (eTag?.hashCode() ?: 0)
            return result
        }

        override fun toString(): String {
            return "CacheEntry(size=${bytes.size}, mimeType=$mimeType, eTag=$eTag)"
        }
    }

    private val lock = Any()
    private val entries = LinkedHashMap<CacheKey, CacheEntry>(16, 0.75f, true)
    private val dimensionsByKey = LinkedHashMap<CacheKey, Pair<Int, Int>>(16, 0.75f, true)
    private val privateFiles = LinkedHashMap<CacheKey, File>()
    private var currentBytes: Long = 0L

    val entryCount: Int
        get() = synchronized(lock) { entries.size }

    val totalBytes: Long
        get() = synchronized(lock) { currentBytes }

    fun get(
        attachmentId: String,
        variant: AttachmentVariant,
        serverUrl: String = "",
        identity: String = "",
    ): CacheEntry? {
        val key = buildKey(serverUrl, identity, attachmentId, variant)
        return synchronized(lock) {
            entries[key]?.let { entry ->
                entry.copy(bytes = entry.bytes.copyOf())
            }
        }
    }

    fun put(
        attachmentId: String,
        variant: AttachmentVariant,
        bytes: ByteArray,
        mimeType: String,
        eTag: String?,
        serverUrl: String = "",
        identity: String = "",
    ) {
        val key = buildKey(serverUrl, identity, attachmentId, variant)
        val incomingBytes = bytes.size.toLong()
        synchronized(lock) {
            entries.remove(key)?.let { previous ->
                currentBytes -= previous.sizeBytes
            }
            if (bytes.isEmpty() || maxBytes <= 0L || maxEntries <= 0 || incomingBytes > maxBytes) {
                return
            }
            val iterator = entries.entries.iterator()
            while (iterator.hasNext() &&
                (currentBytes + incomingBytes > maxBytes || entries.size >= maxEntries)
            ) {
                val eldest = iterator.next()
                currentBytes -= eldest.value.sizeBytes
                dimensionsByKey.remove(eldest.key)
                privateFiles.remove(eldest.key)?.let { runCatching { it.delete() } }
                iterator.remove()
            }
            entries[key] = CacheEntry(
                bytes = bytes.copyOf(),
                mimeType = mimeType,
                eTag = eTag,
            )
            currentBytes += incomingBytes
        }
    }

    /**
     * Caches decoded pixel dimensions alongside an attachment entry so gallery launch can
     * resolve real dimensions without size/aspect-ratio jumps.
     */
    fun putDimensions(
        attachmentId: String,
        variant: AttachmentVariant,
        width: Int,
        height: Int,
        serverUrl: String = "",
        identity: String = "",
    ) {
        if (width <= 0 || height <= 0) return
        val key = buildKey(serverUrl, identity, attachmentId, variant)
        synchronized(lock) {
            dimensionsByKey[key] = width to height
            while (dimensionsByKey.size > maxEntries.coerceAtLeast(1)) {
                val eldest = dimensionsByKey.entries.iterator().next()
                dimensionsByKey.remove(eldest.key)
            }
        }
    }

    fun getDimensions(
        attachmentId: String,
        variant: AttachmentVariant,
        serverUrl: String = "",
        identity: String = "",
    ): Pair<Int, Int>? {
        val key = buildKey(serverUrl, identity, attachmentId, variant)
        return synchronized(lock) { dimensionsByKey[key] }
    }

    /**
     * Writes an attachment payload to a `0600`-mode app-private file tracked for deterministic
     * deletion on [remove] or [clear].
     */
    fun putPrivateFile(
        dir: File,
        attachmentId: String,
        variant: AttachmentVariant,
        bytes: ByteArray,
        serverUrl: String = "",
        identity: String = "",
    ): File? {
        if (bytes.isEmpty() || maxBytes <= 0L || bytes.size.toLong() > maxBytes) return null
        val key = buildKey(serverUrl, identity, attachmentId, variant)
        if (!dir.exists() && !dir.mkdirs()) return null
        val safeId = attachmentId.replace(Regex("[^a-zA-Z0-9_-]"), "_")
        val file = File(dir, "mumbo_${safeId}_${variant.wireValue}.bin")
        return runCatching {
            file.writeBytes(bytes)
            restrictOwnerOnlyPermissions(file)
            synchronized(lock) {
                privateFiles.put(key, file)?.takeIf { it != file }?.let { runCatching { it.delete() } }
            }
            file
        }.getOrNull()
    }

    /**
     * Bounded LRU prefetch helper for [AttachmentVariant.ORIGINAL] (or any variant): skips the
     * network call when a fresh entry already exists in memory.
     */
    suspend fun prefetch(
        attachmentId: String,
        variant: AttachmentVariant = AttachmentVariant.ORIGINAL,
        serverUrl: String = "",
        identity: String = "",
        loader: suspend () -> CacheEntry?,
    ): CacheEntry? {
        get(attachmentId, variant, serverUrl, identity)?.let { return it }
        val loaded = loader() ?: return null
        put(
            attachmentId = attachmentId,
            variant = variant,
            bytes = loaded.bytes,
            mimeType = loaded.mimeType,
            eTag = loaded.eTag,
            serverUrl = serverUrl,
            identity = identity,
        )
        return loaded
    }

    fun remove(
        attachmentId: String,
        variant: AttachmentVariant,
        serverUrl: String = "",
        identity: String = "",
    ) {
        val key = buildKey(serverUrl, identity, attachmentId, variant)
        synchronized(lock) {
            entries.remove(key)?.let { removed ->
                currentBytes -= removed.sizeBytes
            }
            dimensionsByKey.remove(key)
            privateFiles.remove(key)?.let { runCatching { it.delete() } }
        }
    }

    fun clear() {
        val toDelete: List<File>
        synchronized(lock) {
            entries.clear()
            dimensionsByKey.clear()
            toDelete = privateFiles.values.toList()
            privateFiles.clear()
            currentBytes = 0L
        }
        toDelete.forEach { file ->
            runCatching { file.delete() }
        }
    }

    private fun restrictOwnerOnlyPermissions(file: File) {
        runCatching {
            val perms = EnumSet.of(PosixFilePermission.OWNER_READ, PosixFilePermission.OWNER_WRITE)
            Files.setPosixFilePermissions(file.toPath(), perms)
        }.onFailure {
            runCatching {
                file.setReadable(false, false)
                file.setWritable(false, false)
                file.setExecutable(false, false)
                file.setReadable(true, true)
                file.setWritable(true, true)
            }
        }
    }

    private fun buildKey(
        serverUrl: String,
        identity: String,
        attachmentId: String,
        variant: AttachmentVariant,
    ): CacheKey = CacheKey(
        serverUrl = serverUrl.trim().trimEnd('/').lowercase(),
        identity = identity.trim(),
        attachmentId = attachmentId,
        variant = variant,
    )

    companion object {
        const val DEFAULT_MAX_BYTES: Long = 32L * 1024L * 1024L // 32 MiB
        const val DEFAULT_MAX_ENTRIES: Int = 128
    }
}
