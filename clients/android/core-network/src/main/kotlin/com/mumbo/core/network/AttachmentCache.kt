package com.mumbo.core.network

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.io.File
import java.io.IOException
import java.net.ConnectException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.PosixFilePermission
import java.security.MessageDigest
import java.util.EnumSet
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong

/**
 * Per-attachment `.original` download lifecycle state matching Apple's
 * `MumboOriginalDownloadState` (`docs/ui-reference/imessage-chat/README.md` §6).
 */
sealed class OriginalDownloadState {
    data object Idle : OriginalDownloadState()
    data object Downloading : OriginalDownloadState()
    data class Ready(val file: File) : OriginalDownloadState()
    data class Failed(val message: String) : OriginalDownloadState()
    data object Expired : OriginalDownloadState()

    val isDownloading: Boolean get() = this is Downloading
    val isReady: Boolean get() = this is Ready
    val isFailed: Boolean get() = this is Failed
    val isExpired: Boolean get() = this is Expired
    val readyFileOrNull: File? get() = (this as? Ready)?.file
    val failureMessageOrNull: String? get() = (this as? Failed)?.message
    val canOpenOriginal: Boolean get() = this is Ready
}

/**
 * Event emitted whenever an attachment's `.original` download state changes.
 */
data class OriginalDownloadStateChange(
    val attachmentId: String,
    val state: OriginalDownloadState,
)

/**
 * Pure policy governing click/tap opening of the fullscreen `.original` image viewer.
 */
sealed class OriginalOpenGate {
    data class Allowed(val file: File) : OriginalOpenGate()
    data object BlockedDownloading : OriginalOpenGate()
    data object BlockedNotReady : OriginalOpenGate()
    data class RetryRequired(val reason: String) : OriginalOpenGate()
    data object BlockedExpired : OriginalOpenGate()

    val isAllowed: Boolean get() = this is Allowed

    companion object {
        fun evaluate(state: OriginalDownloadState): OriginalOpenGate = when (state) {
            is OriginalDownloadState.Ready -> Allowed(state.file)
            is OriginalDownloadState.Downloading -> BlockedDownloading
            is OriginalDownloadState.Idle -> BlockedNotReady
            is OriginalDownloadState.Failed -> RetryRequired(state.message)
            is OriginalDownloadState.Expired -> BlockedExpired
        }
    }
}

/**
 * Thread-safe bounded in-memory LRU cache plus bounded `0700`/`0600` temp-disk LRU cache
 * with eager deduplicated `.original` background downloads for authenticated image attachments.
 *
 * Guarantees:
 * - In-memory entries are scoped by `(serverUrl, identity, attachmentId, variant)` — never by bearer tokens.
 * - Eager `.original` downloads are bounded (`maxConcurrentEagerDownloads = 4`), deduplicated per
 *   `attachmentId`, preserve `0700` directory / `0600` file permissions, and never cancel on unhover.
 * - Every eager attempt carries both `epoch` and a monotonic `trackerToken` so late completions from
 *   a cancelled/previous epoch never clobber a new epoch's temp file or state entry.
 * - All state listeners and [originalStatesFlow] updates are emitted strictly **outside** `synchronized(lock)`.
 * - Call [clear], [clearForChannelSwitch], or [clearForServerSwitch] on channel switch, server switch,
 *   identity switch, or disconnect so prior-room imagery and temp files are deterministically removed.
 */
class AttachmentCache(
    private val maxBytes: Long = DEFAULT_MAX_BYTES,
    private val maxEntries: Int = DEFAULT_MAX_ENTRIES,
    private val maxDiskBytes: Long = DEFAULT_MAX_DISK_BYTES,
    private val maxDiskEntries: Int = DEFAULT_MAX_DISK_ENTRIES,
    private val maxConcurrentEagerDownloads: Int = DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS,
    private val diskBaseDir: File? = null,
    dispatcher: CoroutineDispatcher = Dispatchers.IO,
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

    private data class DiskFileEntry(
        val attachmentId: String,
        val file: File,
        val sizeBytes: Long,
        val mimeType: String,
        val eTag: String?,
        val serverUrl: String,
        val identity: String,
    )

    private data class EagerQueueItem(
        val attachmentId: String,
        val serverUrl: String,
        val identity: String,
        val epoch: Long,
        val loader: suspend (attachmentId: String) -> CacheEntry?,
    )

    private data class ActiveEagerEntry(
        val trackerToken: Long,
        val epoch: Long,
        val job: Job,
    )

    private val lock = Any()
    private val publishLock = Any()
    private var stateSeq: Long = 0L
    private var publishedSeq: Long = 0L
    private val entries = LinkedHashMap<CacheKey, CacheEntry>(16, 0.75f, true)
    private val dimensionsByKey = LinkedHashMap<CacheKey, Pair<Int, Int>>(16, 0.75f, true)
    private val privateFiles = LinkedHashMap<CacheKey, File>()
    private var currentBytes: Long = 0L

    private val diskFiles = LinkedHashMap<String, DiskFileEntry>(16, 0.75f, true)
    private val liveVideoFiles = LinkedHashMap<CacheKey, DiskFileEntry>(16, 0.75f, true)
    private var currentDiskBytes: Long = 0L
    private var diskDir: File? = null

    private var epoch: Long = 0L
    private val nextTrackerToken = AtomicLong(0L)
    private val nextListenerId = AtomicLong(0L)
    private val eagerScope = CoroutineScope(SupervisorJob() + dispatcher)
    private val eagerQueue = ArrayDeque<EagerQueueItem>()
    private val queuedEagerIds = LinkedHashSet<String>()
    private val activeEagerEntries = LinkedHashMap<String, ActiveEagerEntry>()
    private val originalStates = LinkedHashMap<String, OriginalDownloadState>()
    private val stateListeners = LinkedHashMap<Long, (OriginalDownloadStateChange) -> Unit>()

    private val _originalStatesFlow = MutableStateFlow<Map<String, OriginalDownloadState>>(emptyMap())

    /** Snapshot stream of per-attachment `.original` states (updated strictly outside locks). */
    val originalStatesFlow: StateFlow<Map<String, OriginalDownloadState>> = _originalStatesFlow.asStateFlow()

    val entryCount: Int
        get() = synchronized(lock) { entries.size }

    val totalBytes: Long
        get() = synchronized(lock) { currentBytes }

    val diskEntryCount: Int
        get() = synchronized(lock) { diskFiles.size + liveVideoFiles.size }

    val diskTotalBytes: Long
        get() = synchronized(lock) { currentDiskBytes }

    val eagerActiveCount: Int
        get() = synchronized(lock) { activeEagerEntries.size }

    val eagerQueuedCount: Int
        get() = synchronized(lock) { queuedEagerIds.size }

    val currentEpoch: Long
        get() = synchronized(lock) { epoch }

    /** Active `0700` temp-disk directory for `.original` downloads, if materialized. */
    val currentDiskDirectory: File?
        get() = synchronized(lock) { diskDir }

    /** Registers a synchronous observer for `.original` state transitions; returns an unsubscribe lambda. */
    fun addOriginalStateListener(listener: (OriginalDownloadStateChange) -> Unit): () -> Unit {
        val id = nextListenerId.incrementAndGet()
        synchronized(lock) {
            stateListeners[id] = listener
        }
        return {
            synchronized(lock) {
                stateListeners.remove(id)
            }
        }
    }

    /**
     * Returns the current `.original` download state for [attachmentId], validating cached disk files
     * against the active `0700` directory. Any LRU/external-removal reset to [OriginalDownloadState.Idle]
     * is emitted strictly outside `synchronized(lock)`.
     */
    fun originalState(attachmentId: String): OriginalDownloadState {
        var evictedChange: OriginalDownloadStateChange? = null
        val state = synchronized(lock) {
            val existing = originalStates[attachmentId]
            if (existing is OriginalDownloadState.Expired) {
                return@synchronized OriginalDownloadState.Expired
            }
            val dir = diskDir
            val diskEntry = diskFiles[attachmentId]
            if (dir != null && diskEntry != null) {
                if (isFileInsideDirectory(diskEntry.file, dir) && diskEntry.file.isFile) {
                    val ready = OriginalDownloadState.Ready(diskEntry.file)
                    if (originalStates[attachmentId] != ready) {
                        originalStates[attachmentId] = ready
                    }
                    ready
                } else {
                    currentDiskBytes -= diskEntry.sizeBytes
                    diskFiles.remove(attachmentId)
                    if (originalStates.remove(attachmentId) != null) {
                        evictedChange = OriginalDownloadStateChange(attachmentId, OriginalDownloadState.Idle)
                    }
                    OriginalDownloadState.Idle
                }
            } else {
                if (existing is OriginalDownloadState.Ready) {
                    originalStates.remove(attachmentId)
                    evictedChange = OriginalDownloadStateChange(attachmentId, OriginalDownloadState.Idle)
                    OriginalDownloadState.Idle
                } else {
                    existing ?: OriginalDownloadState.Idle
                }
            }
        }
        evictedChange?.let { notifyObservers(listOf(it)) }
        return state
    }

    fun canOpenOriginal(attachmentId: String): Boolean =
        originalState(attachmentId).canOpenOriginal

    fun evaluateOpenGate(attachmentId: String): OriginalOpenGate =
        OriginalOpenGate.evaluate(originalState(attachmentId))

    /**
     * Returns the cached `0600` `.original` file for [attachmentId] if present inside the active
     * `0700` directory, promoting it as most-recently-used in the disk LRU.
     */
    fun cachedOriginalFile(attachmentId: String): File? {
        var evictedChange: OriginalDownloadStateChange? = null
        val file = synchronized(lock) {
            val dir = diskDir ?: return@synchronized null
            val entry = diskFiles[attachmentId] ?: return@synchronized null
            if (isFileInsideDirectory(entry.file, dir) && entry.file.isFile) {
                entry.file
            } else {
                currentDiskBytes -= entry.sizeBytes
                diskFiles.remove(attachmentId)
                if (originalStates.remove(attachmentId) != null) {
                    evictedChange = OriginalDownloadStateChange(attachmentId, OriginalDownloadState.Idle)
                }
                null
            }
        }
        evictedChange?.let { notifyObservers(listOf(it)) }
        return file
    }

    /**
     * Returns all already-cached `Ready` local `.original` files from [attachmentIds] without
     * blocking on unready siblings.
     */
    fun readyOriginalFiles(attachmentIds: List<String>): Map<String, File> {
        val result = LinkedHashMap<String, File>()
        for (id in attachmentIds) {
            val file = cachedOriginalFile(id)
            if (file != null) {
                result[id] = file
            }
        }
        return result
    }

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
        val filesToDelete = mutableListOf<File>()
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
                privateFiles.remove(eldest.key)?.let { filesToDelete.add(it) }
                iterator.remove()
            }
            entries[key] = CacheEntry(
                bytes = bytes.copyOf(),
                mimeType = mimeType,
                eTag = eTag,
            )
            currentBytes += incomingBytes
        }
        filesToDelete.forEach { runCatching { it.delete() } }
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
        restrictOwnerOnlyDirectoryPermissions(dir)
        val safeId = attachmentId.replace(Regex("[^a-zA-Z0-9_-]"), "_")
        val file = File(dir, "mumbo_${safeId}_${variant.wireValue}.bin")
        var displaced: File? = null
        val written = runCatching {
            file.writeBytes(bytes)
            restrictOwnerOnlyPermissions(file)
            synchronized(lock) {
                displaced = privateFiles.put(key, file)?.takeIf { it != file }
            }
            file
        }.getOrNull()
        displaced?.let { runCatching { it.delete() } }
        return written
    }

    /**
     * Returns the cached `0600` Live Photo companion video file for [attachmentId] scoped by
     * `(serverUrl, identity, attachmentId, AttachmentVariant.LIVE_VIDEO)` if present inside the
     * active `0700` directory, promoting it as most-recently-used in the disk LRU.
     */
    fun cachedLiveVideoFile(
        attachmentId: String,
        serverUrl: String = "",
        identity: String = "",
    ): File? {
        val key = buildKey(serverUrl, identity, attachmentId, AttachmentVariant.LIVE_VIDEO)
        return synchronized(lock) {
            if (originalStates[attachmentId] is OriginalDownloadState.Expired) {
                return@synchronized null
            }
            val dir = diskDir ?: return@synchronized null
            val entry = liveVideoFiles[key] ?: return@synchronized null
            if (isFileInsideDirectory(entry.file, dir) && entry.file.isFile) {
                entry.file
            } else {
                currentDiskBytes -= entry.sizeBytes
                liveVideoFiles.remove(key)
                null
            }
        }
    }

    /**
     * Stores Live Photo companion video bytes inside the bounded `0700`/`0600` temp-disk LRU cache
     * keyed by `(serverUrl, identity, attachmentId, AttachmentVariant.LIVE_VIDEO)`.
     * Never mutates `originalStates`. Returns `null` if expired, empty, over cap, or write fails.
     */
    fun storeLiveVideoFile(
        attachmentId: String,
        bytes: ByteArray,
        mimeType: String = "video/mp4",
        eTag: String? = null,
        serverUrl: String = "",
        identity: String = "",
    ): File? {
        val incomingSize = bytes.size.toLong()
        if (bytes.isEmpty() || maxDiskBytes <= 0L || maxDiskEntries <= 0 || incomingSize > maxDiskBytes) {
            return null
        }
        val normalizedServer = normalizeServerUrl(serverUrl)
        val trimmedIdentity = identity.trim()
        val key = buildKey(normalizedServer, trimmedIdentity, attachmentId, AttachmentVariant.LIVE_VIDEO)

        val (dir, expectedEpoch) = synchronized(lock) {
            if (originalStates[attachmentId] is OriginalDownloadState.Expired) return null
            val createdDir = ensureDiskDirLocked() ?: return null
            createdDir to epoch
        }

        val safeHash = sha256Hex("${key.serverUrl}|${key.identity}|${key.attachmentId}|live_video").take(32)
        val partToken = nextTrackerToken.incrementAndGet()
        val tempFile = File(dir, "tmp_live_${partToken}_${safeHash}.part")
        val finalFile = File(dir, "live_${safeHash}.bin")
        if (!isFileInsideDirectory(tempFile, dir) || !isFileInsideDirectory(finalFile, dir)) {
            return null
        }

        val wroteTemp = runCatching {
            tempFile.writeBytes(bytes)
            restrictOwnerOnlyPermissions(tempFile)
            true
        }.getOrDefault(false)
        if (!wroteTemp) {
            runCatching { tempFile.delete() }
            return null
        }

        val filesToDelete = mutableListOf<File>()
        val changesToEmit = mutableListOf<OriginalDownloadStateChange>()
        var committedFile: File? = null
        var shouldDeleteTemp = false

        synchronized(lock) {
            val epochValid = epoch == expectedEpoch && diskDir == dir
            val isExpired = originalStates[attachmentId] is OriginalDownloadState.Expired
            if (!epochValid || isExpired) {
                shouldDeleteTemp = true
            } else if (!moveFileAtomically(tempFile, finalFile)) {
                shouldDeleteTemp = true
            } else {
                restrictOwnerOnlyPermissions(finalFile)
                liveVideoFiles.remove(key)?.let { prev ->
                    currentDiskBytes -= prev.sizeBytes
                    if (prev.file != finalFile) {
                        filesToDelete.add(prev.file)
                    }
                }
                // Prefer evicting oldest live-video files first before touching ready originals.
                val liveIter = liveVideoFiles.entries.iterator()
                while (liveIter.hasNext() &&
                    (currentDiskBytes + incomingSize > maxDiskBytes ||
                        diskFiles.size + liveVideoFiles.size >= maxDiskEntries)
                ) {
                    val eldest = liveIter.next()
                    currentDiskBytes -= eldest.value.sizeBytes
                    filesToDelete.add(eldest.value.file)
                    liveIter.remove()
                }
                val origIter = diskFiles.entries.iterator()
                while (origIter.hasNext() &&
                    (currentDiskBytes + incomingSize > maxDiskBytes ||
                        diskFiles.size + liveVideoFiles.size >= maxDiskEntries)
                ) {
                    val eldest = origIter.next()
                    currentDiskBytes -= eldest.value.sizeBytes
                    filesToDelete.add(eldest.value.file)
                    val evictedId = eldest.key
                    origIter.remove()
                    if (originalStates[evictedId] !is OriginalDownloadState.Expired &&
                        originalStates.remove(evictedId) != null
                    ) {
                        changesToEmit.add(
                            OriginalDownloadStateChange(evictedId, OriginalDownloadState.Idle),
                        )
                    }
                }
                liveVideoFiles[key] = DiskFileEntry(
                    attachmentId = attachmentId,
                    file = finalFile,
                    sizeBytes = incomingSize,
                    mimeType = mimeType,
                    eTag = eTag,
                    serverUrl = normalizedServer,
                    identity = trimmedIdentity,
                )
                currentDiskBytes += incomingSize
                committedFile = finalFile
            }
        }

        if (shouldDeleteTemp) {
            runCatching { tempFile.delete() }
        }
        filesToDelete.forEach { runCatching { it.delete() } }
        if (changesToEmit.isNotEmpty()) {
            notifyObservers(changesToEmit)
        }
        return committedFile
    }

    /**
     * Transitions [attachmentId] to terminal [OriginalDownloadState.Expired], cancelling any
     * in-flight download and evicting all cached memory and disk entries across all variants.
     */
    fun markExpired(
        attachmentId: String,
        serverUrl: String = "",
        identity: String = "",
    ) {
        val attId = attachmentId.trim()
        if (attId.isEmpty()) return
        val normalizedServer = normalizeServerUrl(serverUrl)
        val trimmedIdentity = identity.trim()
        val matchAllScopes = normalizedServer.isEmpty() && trimmedIdentity.isEmpty()
        val filesToDelete = mutableListOf<File>()
        val changesToEmit = mutableListOf<OriginalDownloadStateChange>()
        val jobsToStart = mutableListOf<Job>()
        val jobToCancel: Job?

        synchronized(lock) {
            jobToCancel = activeEagerEntries.remove(attId)?.job
            if (queuedEagerIds.remove(attId)) {
                val queueIter = eagerQueue.iterator()
                while (queueIter.hasNext()) {
                    if (queueIter.next().attachmentId == attId) {
                        queueIter.remove()
                    }
                }
            }

            val memIter = entries.entries.iterator()
            while (memIter.hasNext()) {
                val entry = memIter.next()
                val k = entry.key
                if (k.attachmentId == attId &&
                    (matchAllScopes || (k.serverUrl == normalizedServer && k.identity == trimmedIdentity))
                ) {
                    currentBytes -= entry.value.sizeBytes
                    dimensionsByKey.remove(k)
                    privateFiles.remove(k)?.let { filesToDelete.add(it) }
                    memIter.remove()
                }
            }
            val dimIter = dimensionsByKey.entries.iterator()
            while (dimIter.hasNext()) {
                val k = dimIter.next().key
                if (k.attachmentId == attId &&
                    (matchAllScopes || (k.serverUrl == normalizedServer && k.identity == trimmedIdentity))
                ) {
                    dimIter.remove()
                }
            }
            val privIter = privateFiles.entries.iterator()
            while (privIter.hasNext()) {
                val entry = privIter.next()
                val k = entry.key
                if (k.attachmentId == attId &&
                    (matchAllScopes || (k.serverUrl == normalizedServer && k.identity == trimmedIdentity))
                ) {
                    filesToDelete.add(entry.value)
                    privIter.remove()
                }
            }

            diskFiles.remove(attId)?.let { removedDisk ->
                currentDiskBytes -= removedDisk.sizeBytes
                filesToDelete.add(removedDisk.file)
            }

            val liveIter = liveVideoFiles.entries.iterator()
            while (liveIter.hasNext()) {
                val entry = liveIter.next()
                val k = entry.key
                if (k.attachmentId == attId &&
                    (matchAllScopes || (k.serverUrl == normalizedServer && k.identity == trimmedIdentity))
                ) {
                    currentDiskBytes -= entry.value.sizeBytes
                    filesToDelete.add(entry.value.file)
                    liveIter.remove()
                }
            }

            if (originalStates[attId] != OriginalDownloadState.Expired) {
                originalStates[attId] = OriginalDownloadState.Expired
                changesToEmit.add(OriginalDownloadStateChange(attId, OriginalDownloadState.Expired))
            }
            pumpEagerQueueLocked(changesToEmit, jobsToStart)
        }

        jobToCancel?.cancel()
        filesToDelete.forEach { runCatching { it.delete() } }
        if (changesToEmit.isNotEmpty()) {
            notifyObservers(changesToEmit)
        }
        jobsToStart.forEach { it.start() }
    }

    /**
     * Stores `.original` bytes directly in the bounded `0700`/`0600` disk LRU cache and notifies
     * observers strictly outside locks (`Ready` for [attachmentId], `Idle` for LRU-evicted ids).
     * Returns `null` if [bytes] is empty, exceeds [maxDiskBytes], or the disk write fails.
     */
    fun storeOriginalFile(
        attachmentId: String,
        bytes: ByteArray,
        mimeType: String = "application/octet-stream",
        eTag: String? = null,
        serverUrl: String = "",
        identity: String = "",
    ): File? {
        val expectedEpoch = synchronized(lock) { epoch }
        return commitOriginalBytes(
            attachmentId = attachmentId,
            bytes = bytes,
            mimeType = mimeType,
            eTag = eTag,
            serverUrl = normalizeServerUrl(serverUrl),
            identity = identity.trim(),
            expectedEpoch = expectedEpoch,
            trackerToken = null,
        )
    }

    /**
     * Enqueues bounded, deduplicated background `.original` downloads for [attachmentIds]
     * (callers should pass newest-first order). Already-cached, active, queued, and already-failed
     * attachments are skipped so passive re-renders never trigger duplicates or infinite retries.
     */
    fun enqueueEagerOriginals(
        attachmentIds: List<String>,
        serverUrl: String = "",
        identity: String = "",
        loader: suspend (attachmentId: String) -> CacheEntry?,
    ) {
        if (attachmentIds.isEmpty()) return
        val normalizedServer = normalizeServerUrl(serverUrl)
        val trimmedIdentity = identity.trim()
        val seen = LinkedHashSet<String>()
        val changesToEmit = mutableListOf<OriginalDownloadStateChange>()
        val jobsToStart = mutableListOf<Job>()

        synchronized(lock) {
            // Terminal Expired entries are never re-enqueued or retried.
            if (originalStates[attId] is OriginalDownloadState.Expired) {
                return@synchronized
            }
            val activeEpoch = epoch
            for (rawId in attachmentIds) {
                val attId = rawId.trim()
                if (attId.isEmpty() || !seen.add(attId)) continue

                // Disk cache hit inside active 0700 directory.
                val dir = diskDir
                val existingDisk = diskFiles[attId]
                if (dir != null && existingDisk != null &&
                    isFileInsideDirectory(existingDisk.file, dir) &&
                    existingDisk.file.isFile
                ) {
                    val ready = OriginalDownloadState.Ready(existingDisk.file)
                    if (originalStates[attId] != ready) {
                        originalStates[attId] = ready
                        changesToEmit.add(OriginalDownloadStateChange(attId, ready))
                    }
                    continue
                }

                // Already active or queued.
                if (activeEagerEntries.containsKey(attId) || queuedEagerIds.contains(attId)) {
                    continue
                }

                // Passive re-renders never auto-retry Failed or terminal Expired entries.
                val existingState = originalStates[attId]
                if (existingState is OriginalDownloadState.Failed ||
                    existingState is OriginalDownloadState.Expired
                ) {
                    continue
                }

                eagerQueue.addLast(
                    EagerQueueItem(
                        attachmentId = attId,
                        serverUrl = normalizedServer,
                        identity = trimmedIdentity,
                        epoch = activeEpoch,
                        loader = loader,
                    ),
                )
                queuedEagerIds.add(attId)
                if (originalStates[attId] != OriginalDownloadState.Downloading) {
                    originalStates[attId] = OriginalDownloadState.Downloading
                    changesToEmit.add(OriginalDownloadStateChange(attId, OriginalDownloadState.Downloading))
                }
            }
            pumpEagerQueueLocked(changesToEmit, jobsToStart)
        }

        // Emit state updates strictly outside lock BEFORE starting lazy jobs so observers
        // always observe Downloading prior to Ready/Failed even under UnconfinedTestDispatcher.
        if (changesToEmit.isNotEmpty()) {
            notifyObservers(changesToEmit)
        }
        jobsToStart.forEach { it.start() }
    }

    /**
     * Explicitly retries a failed (or idle) `.original` download at the **front** of the bounded queue.
     */
    fun retryOriginal(
        attachmentId: String,
        serverUrl: String = "",
        identity: String = "",
        loader: suspend (attachmentId: String) -> CacheEntry?,
    ) {
        val attId = attachmentId.trim()
        if (attId.isEmpty()) return
        val normalizedServer = normalizeServerUrl(serverUrl)
        val trimmedIdentity = identity.trim()
        val changesToEmit = mutableListOf<OriginalDownloadStateChange>()
        val jobsToStart = mutableListOf<Job>()

        synchronized(lock) {
            // Terminal Expired entries are never re-enqueued or retried.
            if (originalStates[attId] is OriginalDownloadState.Expired) {
                return@synchronized
            }
            val activeEpoch = epoch
            val dir = diskDir
            val existingDisk = diskFiles[attId]
            if (dir != null && existingDisk != null &&
                isFileInsideDirectory(existingDisk.file, dir) &&
                existingDisk.file.isFile
            ) {
                val ready = OriginalDownloadState.Ready(existingDisk.file)
                if (originalStates[attId] != ready) {
                    originalStates[attId] = ready
                    changesToEmit.add(OriginalDownloadStateChange(attId, ready))
                }
            } else if (!activeEagerEntries.containsKey(attId) && !queuedEagerIds.contains(attId)) {
                eagerQueue.addFirst(
                    EagerQueueItem(
                        attachmentId = attId,
                        serverUrl = normalizedServer,
                        identity = trimmedIdentity,
                        epoch = activeEpoch,
                        loader = loader,
                    ),
                )
                queuedEagerIds.add(attId)
                if (originalStates[attId] != OriginalDownloadState.Downloading) {
                    originalStates[attId] = OriginalDownloadState.Downloading
                    changesToEmit.add(OriginalDownloadStateChange(attId, OriginalDownloadState.Downloading))
                }
                pumpEagerQueueLocked(changesToEmit, jobsToStart)
            }
        }

        if (changesToEmit.isNotEmpty()) {
            notifyObservers(changesToEmit)
        }
        jobsToStart.forEach { it.start() }
    }

    /**
     * Hover/scroll-off hook: eager `.original` downloads are intentionally never canceled merely
     * because the pointer leaves or a card scrolls off screen.
     */
    @Suppress("UNUSED_PARAMETER")
    fun cancelHoverPrefetch(attachmentId: String) {
        // Intentional no-op per eager pre-download invariant (`docs/ui-reference/imessage-chat/README.md` §6).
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
        val filesToDelete = mutableListOf<File>()
        val changesToEmit = mutableListOf<OriginalDownloadStateChange>()
        synchronized(lock) {
            entries.remove(key)?.let { removed ->
                currentBytes -= removed.sizeBytes
            }
            dimensionsByKey.remove(key)
            privateFiles.remove(key)?.let { filesToDelete.add(it) }
            if (variant == AttachmentVariant.ORIGINAL) {
                diskFiles.remove(attachmentId)?.let { removedDisk ->
                    currentDiskBytes -= removedDisk.sizeBytes
                    filesToDelete.add(removedDisk.file)
                }
                if (originalStates[attachmentId] !is OriginalDownloadState.Expired &&
                    originalStates.remove(attachmentId) != null
                ) {
                    changesToEmit.add(OriginalDownloadStateChange(attachmentId, OriginalDownloadState.Idle))
                }
            } else if (variant == AttachmentVariant.LIVE_VIDEO) {
                liveVideoFiles.remove(key)?.let { removedLive ->
                    currentDiskBytes -= removedLive.sizeBytes
                    filesToDelete.add(removedLive.file)
                }
            }
        }
        filesToDelete.forEach { runCatching { it.delete() } }
        if (changesToEmit.isNotEmpty()) {
            notifyObservers(changesToEmit)
        }
    }

    /** Cancels all active/queued eager downloads and clears caches on channel switch. */
    fun clearForChannelSwitch() = clear()

    /** Cancels all active/queued eager downloads and clears caches on server/identity switch. */
    fun clearForServerSwitch() = clear()

    /**
     * Advances [epoch], cancels all active and queued eager `.original` downloads, clears memory
     * and disk LRU caches, deletes temp files & `0700` directory, and notifies observers with
     * [OriginalDownloadState.Idle] strictly outside `synchronized(lock)`.
     */
    fun clear() {
        val filesToDelete = mutableListOf<File>()
        val dirToDelete: File?
        val jobsToCancel: List<Job>
        val clearedIds: Set<String>
        synchronized(lock) {
            epoch += 1L
            entries.clear()
            dimensionsByKey.clear()
            filesToDelete.addAll(privateFiles.values)
            privateFiles.clear()
            currentBytes = 0L

            jobsToCancel = activeEagerEntries.values.map { it.job }
            activeEagerEntries.clear()
            eagerQueue.clear()
            queuedEagerIds.clear()

            clearedIds = LinkedHashSet<String>(originalStates.size + diskFiles.size).apply {
                addAll(originalStates.keys)
                addAll(diskFiles.keys)
            }
            originalStates.clear()

            filesToDelete.addAll(diskFiles.values.map { it.file })
            diskFiles.clear()
            filesToDelete.addAll(liveVideoFiles.values.map { it.file })
            liveVideoFiles.clear()
            currentDiskBytes = 0L

            dirToDelete = diskDir
            diskDir = null
        }

        jobsToCancel.forEach { it.cancel() }
        filesToDelete.forEach { runCatching { it.delete() } }
        dirToDelete?.let { runCatching { it.deleteRecursively() } }

        if (clearedIds.isNotEmpty()) {
            notifyObservers(
                clearedIds.map { OriginalDownloadStateChange(it, OriginalDownloadState.Idle) },
            )
        } else {
            notifyObservers(emptyList())
        }
    }

    private fun pumpEagerQueueLocked(
        changesToEmit: MutableList<OriginalDownloadStateChange>,
        jobsToStart: MutableList<Job>,
    ) {
        val maxConcurrency = maxConcurrentEagerDownloads.coerceAtLeast(1)
        while (activeEagerEntries.size < maxConcurrency && eagerQueue.isNotEmpty()) {
            val item = eagerQueue.removeFirst()
            queuedEagerIds.remove(item.attachmentId)
            if (item.epoch != epoch) continue
            if (originalStates[item.attachmentId] is OriginalDownloadState.Expired) continue
            if (activeEagerEntries.containsKey(item.attachmentId)) continue

            // Re-check disk cache in case another caller populated it while this item was queued.
            val dir = diskDir
            val existingDisk = diskFiles[item.attachmentId]
            if (dir != null && existingDisk != null &&
                isFileInsideDirectory(existingDisk.file, dir) &&
                existingDisk.file.isFile
            ) {
                val ready = OriginalDownloadState.Ready(existingDisk.file)
                if (originalStates[item.attachmentId] != ready) {
                    originalStates[item.attachmentId] = ready
                    changesToEmit.add(OriginalDownloadStateChange(item.attachmentId, ready))
                }
                continue
            }

            if (originalStates[item.attachmentId] != OriginalDownloadState.Downloading) {
                originalStates[item.attachmentId] = OriginalDownloadState.Downloading
                changesToEmit.add(
                    OriginalDownloadStateChange(item.attachmentId, OriginalDownloadState.Downloading),
                )
            }

            val trackerToken = nextTrackerToken.incrementAndGet()
            val expectedEpoch = item.epoch
            val job = eagerScope.launch(start = CoroutineStart.LAZY) {
                runEagerDownload(
                    item = item,
                    expectedEpoch = expectedEpoch,
                    trackerToken = trackerToken,
                )
            }
            activeEagerEntries[item.attachmentId] = ActiveEagerEntry(
                trackerToken = trackerToken,
                epoch = expectedEpoch,
                job = job,
            )
            jobsToStart.add(job)
        }
    }

    private suspend fun runEagerDownload(
        item: EagerQueueItem,
        expectedEpoch: Long,
        trackerToken: Long,
    ) {
        if (!isTrackerCurrent(item.attachmentId, expectedEpoch, trackerToken)) {
            return
        }

        val outcome: OriginalDownloadState? = try {
            val entry = item.loader(item.attachmentId)
            if (!isTrackerCurrent(item.attachmentId, expectedEpoch, trackerToken)) {
                return
            }
            when {
                entry == null -> OriginalDownloadState.Idle
                entry.bytes.isEmpty() -> OriginalDownloadState.Failed("Download failed")
                maxDiskBytes <= 0L || maxDiskEntries <= 0 || entry.bytes.size.toLong() > maxDiskBytes ->
                    OriginalDownloadState.Failed("Image exceeds local cache limit.")

                else -> {
                    // commitOriginalBytes writes to a unique trackerToken temp file first, so a
                    // stale epoch/tracker can never delete or overwrite a newer epoch's file.
                    val committedFile = commitOriginalBytes(
                        attachmentId = item.attachmentId,
                        bytes = entry.bytes,
                        mimeType = entry.mimeType,
                        eTag = entry.eTag,
                        serverUrl = item.serverUrl,
                        identity = item.identity,
                        expectedEpoch = expectedEpoch,
                        trackerToken = trackerToken,
                    )
                    if (committedFile != null) {
                        // Already committed & observers notified by commitOriginalBytes.
                        null
                    } else {
                        if (!isTrackerCurrent(item.attachmentId, expectedEpoch, trackerToken)) {
                            return
                        }
                        OriginalDownloadState.Failed("Could not save image locally")
                    }
                }
            }
        } catch (cancel: CancellationException) {
            completeEagerRequest(
                attachmentId = item.attachmentId,
                expectedEpoch = expectedEpoch,
                trackerToken = trackerToken,
                terminalState = OriginalDownloadState.Idle,
            )
            throw cancel
        } catch (err: MumboApiException.HttpError) {
            if (err.isAttachmentExpired) {
                if (isTrackerCurrent(item.attachmentId, expectedEpoch, trackerToken)) {
                    markExpired(item.attachmentId, item.serverUrl, item.identity)
                }
                return
            }
            OriginalDownloadState.Failed(sanitizedFailureMessage(err))
        } catch (err: Throwable) {
            OriginalDownloadState.Failed(sanitizedFailureMessage(err))
        }

        completeEagerRequest(
            attachmentId = item.attachmentId,
            expectedEpoch = expectedEpoch,
            trackerToken = trackerToken,
            terminalState = outcome,
        )
    }

    private fun commitOriginalBytes(
        attachmentId: String,
        bytes: ByteArray,
        mimeType: String,
        eTag: String?,
        serverUrl: String,
        identity: String,
        expectedEpoch: Long,
        trackerToken: Long?,
    ): File? {
        val incomingSize = bytes.size.toLong()
        if (bytes.isEmpty() || maxDiskBytes <= 0L || maxDiskEntries <= 0 || incomingSize > maxDiskBytes) {
            return null
        }

        val dir = synchronized(lock) {
            if (epoch != expectedEpoch) return null
            if (trackerToken != null && activeEagerEntries[attachmentId]?.trackerToken != trackerToken) {
                return null
            }
            ensureDiskDirLocked()
        } ?: return null

        val safeHash = sha256Hex(attachmentId).take(32)
        val partToken = trackerToken ?: nextTrackerToken.incrementAndGet()
        val tempFile = File(dir, "tmp_${partToken}_${safeHash}.part")
        val finalFile = File(dir, "orig_${safeHash}.bin")
        if (!isFileInsideDirectory(tempFile, dir) || !isFileInsideDirectory(finalFile, dir)) {
            return null
        }

        val wroteTemp = runCatching {
            tempFile.writeBytes(bytes)
            restrictOwnerOnlyPermissions(tempFile)
            true
        }.getOrDefault(false)
        if (!wroteTemp) {
            runCatching { tempFile.delete() }
            return null
        }

        val filesToDelete = mutableListOf<File>()
        val changesToEmit = mutableListOf<OriginalDownloadStateChange>()
        val jobsToStart = mutableListOf<Job>()
        var committedFile: File? = null
        var shouldDeleteTemp = false

        synchronized(lock) {
            val epochValid = epoch == expectedEpoch && diskDir == dir
            val isExpired = originalStates[attachmentId] is OriginalDownloadState.Expired
            val trackerValid = trackerToken == null ||
                activeEagerEntries[attachmentId]?.trackerToken == trackerToken
            if (!epochValid || isExpired || !trackerValid) {
                // Stale completion from an earlier epoch/tracker: delete ONLY our unique temp file.
                shouldDeleteTemp = true
            } else {
                val moved = moveFileAtomically(tempFile, finalFile)
                if (!moved) {
                    shouldDeleteTemp = true
                } else {
                    restrictOwnerOnlyPermissions(finalFile)
                    diskFiles.remove(attachmentId)?.let { prev ->
                        currentDiskBytes -= prev.sizeBytes
                        if (prev.file != finalFile) {
                            filesToDelete.add(prev.file)
                        }
                    }
                    // Prefer evicting oldest live-video files first before touching ready originals.
                    val liveIter = liveVideoFiles.entries.iterator()
                    while (liveIter.hasNext() &&
                        (currentDiskBytes + incomingSize > maxDiskBytes ||
                            diskFiles.size + liveVideoFiles.size >= maxDiskEntries)
                    ) {
                        val eldest = liveIter.next()
                        currentDiskBytes -= eldest.value.sizeBytes
                        filesToDelete.add(eldest.value.file)
                        liveIter.remove()
                    }
                    val iterator = diskFiles.entries.iterator()
                    while (iterator.hasNext() &&
                        (currentDiskBytes + incomingSize > maxDiskBytes ||
                            diskFiles.size + liveVideoFiles.size >= maxDiskEntries)
                    ) {
                        val eldest = iterator.next()
                        currentDiskBytes -= eldest.value.sizeBytes
                        filesToDelete.add(eldest.value.file)
                        val evictedId = eldest.key
                        iterator.remove()
                        if (evictedId != attachmentId &&
                            originalStates[evictedId] !is OriginalDownloadState.Expired &&
                            originalStates.remove(evictedId) != null
                        ) {
                            changesToEmit.add(
                                OriginalDownloadStateChange(evictedId, OriginalDownloadState.Idle),
                            )
                        }
                    }
                    val entry = DiskFileEntry(
                        attachmentId = attachmentId,
                        file = finalFile,
                        sizeBytes = incomingSize,
                        mimeType = mimeType,
                        eTag = eTag,
                        serverUrl = serverUrl,
                        identity = identity,
                    )
                    diskFiles[attachmentId] = entry
                    currentDiskBytes += incomingSize
                    val readyState = OriginalDownloadState.Ready(finalFile)
                    if (originalStates[attachmentId] != readyState) {
                        originalStates[attachmentId] = readyState
                        changesToEmit.add(OriginalDownloadStateChange(attachmentId, readyState))
                    }
                    if (trackerToken != null) {
                        activeEagerEntries.remove(attachmentId)
                        pumpEagerQueueLocked(changesToEmit, jobsToStart)
                    }
                    committedFile = finalFile
                }
            }
        }

        if (shouldDeleteTemp) {
            runCatching { tempFile.delete() }
        }
        filesToDelete.forEach { runCatching { it.delete() } }
        if (changesToEmit.isNotEmpty()) {
            notifyObservers(changesToEmit)
        }
        jobsToStart.forEach { it.start() }
        return committedFile
    }

    private fun completeEagerRequest(
        attachmentId: String,
        expectedEpoch: Long,
        trackerToken: Long,
        terminalState: OriginalDownloadState?,
    ) {
        val changesToEmit = mutableListOf<OriginalDownloadStateChange>()
        val jobsToStart = mutableListOf<Job>()
        synchronized(lock) {
            if (epoch != expectedEpoch || activeEagerEntries[attachmentId]?.trackerToken != trackerToken) {
                return
            }
            activeEagerEntries.remove(attachmentId)
            if (terminalState != null && originalStates[attachmentId] !is OriginalDownloadState.Expired) {
                val preserveReady = originalStates[attachmentId] is OriginalDownloadState.Ready &&
                    terminalState is OriginalDownloadState.Idle
                if (!preserveReady && originalStates[attachmentId] != terminalState) {
                    if (terminalState is OriginalDownloadState.Idle) {
                        originalStates.remove(attachmentId)
                    } else {
                        originalStates[attachmentId] = terminalState
                    }
                    changesToEmit.add(OriginalDownloadStateChange(attachmentId, terminalState))
                }
            }
            pumpEagerQueueLocked(changesToEmit, jobsToStart)
        }

        if (changesToEmit.isNotEmpty()) {
            notifyObservers(changesToEmit)
        }
        jobsToStart.forEach { it.start() }
    }

    private fun isTrackerCurrent(
        attachmentId: String,
        expectedEpoch: Long,
        trackerToken: Long,
    ): Boolean = synchronized(lock) {
        epoch == expectedEpoch && activeEagerEntries[attachmentId]?.trackerToken == trackerToken
    }

    private fun ensureDiskDirLocked(): File? {
        diskDir?.let { existing ->
            if (existing.isDirectory) return existing
        }
        val base = diskBaseDir ?: File(System.getProperty("java.io.tmpdir"))
        val dir = File(base, "$DISK_DIR_PREFIX${UUID.randomUUID().toString().lowercase()}")
        if (!dir.exists() && !dir.mkdirs()) return null
        restrictOwnerOnlyDirectoryPermissions(dir)
        diskDir = dir
        return dir
    }

    private fun notifyObservers(changes: List<OriginalDownloadStateChange>) {
        val seq: Long
        val snapshot: Map<String, OriginalDownloadState>
        val listeners: List<(OriginalDownloadStateChange) -> Unit>
        synchronized(lock) {
            stateSeq += 1L
            seq = stateSeq
            snapshot = if (originalStates.isEmpty()) emptyMap() else LinkedHashMap(originalStates)
            listeners = stateListeners.values.toList()
        }
        synchronized(publishLock) {
            if (seq > publishedSeq) {
                publishedSeq = seq
                _originalStatesFlow.value = snapshot
            }
        }
        if (listeners.isEmpty() || changes.isEmpty()) return
        for (change in changes) {
            for (listener in listeners) {
                listener(change)
            }
        }
    }

    private fun moveFileAtomically(source: File, target: File): Boolean {
        val movedNio = runCatching {
            Files.move(
                source.toPath(),
                target.toPath(),
                StandardCopyOption.REPLACE_EXISTING,
                StandardCopyOption.ATOMIC_MOVE,
            )
            true
        }.getOrDefault(false)
        if (movedNio) return true

        val movedReplace = runCatching {
            Files.move(
                source.toPath(),
                target.toPath(),
                StandardCopyOption.REPLACE_EXISTING,
            )
            true
        }.getOrDefault(false)
        if (movedReplace) return true

        if (target.exists()) {
            runCatching { target.delete() }
        }
        if (source.renameTo(target)) return true

        return runCatching {
            source.copyTo(target, overwrite = true)
            source.delete()
            true
        }.getOrDefault(false)
    }

    private fun isFileInsideDirectory(file: File, dir: File): Boolean = runCatching {
        val dirPath = dir.canonicalPath.let { if (it.endsWith(File.separator)) it else it + File.separator }
        file.canonicalPath.startsWith(dirPath)
    }.getOrDefault(false)

    private fun restrictOwnerOnlyDirectoryPermissions(dir: File) {
        runCatching {
            val perms = EnumSet.of(
                PosixFilePermission.OWNER_READ,
                PosixFilePermission.OWNER_WRITE,
                PosixFilePermission.OWNER_EXECUTE,
            )
            Files.setPosixFilePermissions(dir.toPath(), perms)
        }.onFailure {
            runCatching {
                dir.setReadable(false, false)
                dir.setWritable(false, false)
                dir.setExecutable(false, false)
                dir.setReadable(true, true)
                dir.setWritable(true, true)
                dir.setExecutable(true, true)
            }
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

    private fun normalizeServerUrl(serverUrl: String): String =
        serverUrl.trim().trimEnd('/').lowercase()

    private fun sha256Hex(value: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8))
        val sb = StringBuilder(digest.size * 2)
        for (b in digest) {
            val v = b.toInt() and 0xFF
            sb.append(HEX_CHARS[v ushr 4])
            sb.append(HEX_CHARS[v and 0x0F])
        }
        return sb.toString()
    }

    private fun buildKey(
        serverUrl: String,
        identity: String,
        attachmentId: String,
        variant: AttachmentVariant,
    ): CacheKey = CacheKey(
        serverUrl = normalizeServerUrl(serverUrl),
        identity = identity.trim(),
        attachmentId = attachmentId,
        variant = variant,
    )

    companion object {
        const val DEFAULT_MAX_BYTES: Long = 32L * 1024L * 1024L // 32 MiB
        const val DEFAULT_MAX_ENTRIES: Int = 128
        const val DEFAULT_MAX_DISK_BYTES: Long = 128L * 1024L * 1024L // 128 MiB
        const val DEFAULT_MAX_DISK_ENTRIES: Int = 128
        const val DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS: Int = 4
        const val DISK_DIR_PREFIX: String = "mumbo-orig-cache-"

        private const val HEX_CHARS = "0123456789abcdef"

        /**
         * Maps download errors to concise, secret-free user-facing messages (never echoes raw URLs,
         * query strings, headers, or bearer tokens).
         */
        fun sanitizedFailureMessage(error: Throwable): String = when (error) {
            is SocketTimeoutException -> "Request timed out"
            is UnknownHostException, is ConnectException -> "Unable to reach server"
            is MumboApiException.HttpError -> "Download failed (HTTP ${error.statusCode})"
            is IOException -> "Network connection lost"
            else -> "Download failed"
        }
    }
}
