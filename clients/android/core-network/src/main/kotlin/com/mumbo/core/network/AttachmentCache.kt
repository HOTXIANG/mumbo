package com.mumbo.core.network

/**
 * Thread-safe bounded in-memory LRU cache for authenticated image attachments.
 *
 * Entries are scoped by `(serverUrl, identity, attachmentId, variant)` — never by bearer tokens.
 * Call [clear] on disconnect or channel switch so prior-room imagery is not retained.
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
        }
    }

    fun clear() {
        synchronized(lock) {
            entries.clear()
            currentBytes = 0L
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
