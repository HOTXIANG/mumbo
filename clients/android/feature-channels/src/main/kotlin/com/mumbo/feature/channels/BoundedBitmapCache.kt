package com.mumbo.feature.channels

import com.mumbo.core.network.Channel
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Pure Kotlin mirror of Android `ComponentCallbacks2.TRIM_MEMORY_*` constants
 * so [BoundedBitmapCache.onTrimMemory] is 100% deterministic and JVM unit-testable.
 */
object TrimMemoryLevels {
    const val RUNNING_MODERATE: Int = 5
    const val RUNNING_LOW: Int = 10
    const val RUNNING_CRITICAL: Int = 15
    const val UI_HIDDEN: Int = 20
    const val BACKGROUND: Int = 40
    const val MODERATE: Int = 60
    const val COMPLETE: Int = 80
}

/**
 * Computes a bounded default bitmap cache byte budget (`1/8` of available JVM heap,
 * clamped to `[4 MiB, 64 MiB]`).
 */
fun computeDefaultBitmapCacheMaxBytes(
    maxHeapBytes: Long = Runtime.getRuntime().maxMemory(),
): Int {
    val minBytes = 4L * 1024L * 1024L
    val maxBytes = 64L * 1024L * 1024L
    val candidate = (maxHeapBytes / 8L).coerceIn(minBytes, maxBytes)
    return candidate.toInt()
}

/**
 * Thread-safe, byte-budgeted LRU cache with deterministic `onTrimMemory` eviction ratios.
 * Pure Kotlin (zero Android framework imports) so JVM unit tests verify bounds and eviction directly.
 */
class BoundedBitmapCache<K : Any, V : Any>(
    val maxBytes: Int,
    private val sizeOf: (V) -> Int,
) {
    init {
        require(maxBytes >= 0) { "maxBytes must be non-negative" }
    }

    private data class Entry<V>(
        val value: V,
        val byteSize: Int,
    )

    private val lock = Any()
    private val map = LinkedHashMap<K, Entry<V>>(16, 0.75f, true)
    private var currentBytes: Long = 0L

    val sizeBytes: Int
        get() = synchronized(lock) {
            currentBytes.coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()
        }

    val entryCount: Int
        get() = synchronized(lock) { map.size }

    fun get(key: K): V? = synchronized(lock) {
        map[key]?.value
    }

    /**
     * Inserts or replaces [value] under [key], evicting least-recently-used entries until
     * total retained bytes are `<= maxBytes`. Entries whose size is `<= 0` or `> maxBytes`
     * are not retained.
     */
    fun put(key: K, value: V): V? {
        val entryBytes = sizeOf(value)
        if (entryBytes <= 0 || entryBytes > maxBytes) {
            return remove(key)
        }
        val previous: V?
        synchronized(lock) {
            previous = map.remove(key)?.let { old ->
                currentBytes -= old.byteSize.toLong()
                old.value
            }
            map[key] = Entry(value = value, byteSize = entryBytes)
            currentBytes += entryBytes.toLong()
            trimToSizeLocked(maxBytes.toLong())
        }
        return previous
    }

    fun remove(key: K): V? = synchronized(lock) {
        val removed = map.remove(key) ?: return null
        currentBytes = (currentBytes - removed.byteSize.toLong()).coerceAtLeast(0L)
        removed.value
    }

    fun evictAll() = synchronized(lock) {
        map.clear()
        currentBytes = 0L
    }

    fun trimToSize(targetBytes: Int) = synchronized(lock) {
        trimToSizeLocked(targetBytes.coerceAtLeast(0).toLong())
    }

    /**
     * Applies Android `ComponentCallbacks2.TRIM_MEMORY_*` eviction thresholds:
     * - `COMPLETE` (80) / `MODERATE` (60): evicts everything (`0` bytes retained)
     * - `BACKGROUND` (40): trims to `maxBytes / 4`
     * - `UI_HIDDEN` (20): trims to `maxBytes / 2`
     * - `RUNNING_CRITICAL` (15): trims to `maxBytes / 8`
     * - `RUNNING_LOW` (10): trims to `maxBytes / 2`
     * - `RUNNING_MODERATE` (5): trims to `3/4` of `maxBytes`
     */
    fun onTrimMemory(level: Int) {
        when {
            level >= TrimMemoryLevels.MODERATE -> evictAll()
            level >= TrimMemoryLevels.BACKGROUND -> trimToSize(maxBytes / 4)
            level >= TrimMemoryLevels.UI_HIDDEN -> trimToSize(maxBytes / 2)
            level >= TrimMemoryLevels.RUNNING_CRITICAL -> trimToSize(maxBytes / 8)
            level >= TrimMemoryLevels.RUNNING_LOW -> trimToSize(maxBytes / 2)
            level >= TrimMemoryLevels.RUNNING_MODERATE -> trimToSize(((maxBytes.toLong() * 3L) / 4L).toInt())
        }
    }

    private fun trimToSizeLocked(targetBytes: Long) {
        if (currentBytes <= targetBytes) return
        val iterator = map.entries.iterator()
        while (currentBytes > targetBytes && iterator.hasNext()) {
            val eldest = iterator.next()
            currentBytes = (currentBytes - eldest.value.byteSize.toLong()).coerceAtLeast(0L)
            iterator.remove()
        }
        if (map.isEmpty()) {
            currentBytes = 0L
        }
    }
}

/**
 * Pure Kotlin registry bridging `ChannelSessionViewModel` (scope resets / disconnect)
 * and `MumboApplication.onTrimMemory` to in-memory bitmap caches without coupling
 * ViewModel or JVM tests to `android.graphics.Bitmap`.
 *
 * [generation] increments on every [clearAll] (and aggressive memory trim) so in-flight
 * background decodes cannot repopulate a cleared cache with stale or DM images.
 */
object SharedBitmapCacheRegistry {
    private data class Listener(
        val token: Any,
        val onClear: () -> Unit,
        val onTrim: (Int) -> Unit,
    )

    private val listeners = CopyOnWriteArrayList<Listener>()

    @Volatile
    var generation: Long = 0L
        private set

    fun register(
        token: Any,
        onClear: () -> Unit,
        onTrim: (Int) -> Unit,
    ) {
        listeners.removeAll { it.token === token }
        listeners.add(Listener(token = token, onClear = onClear, onTrim = onTrim))
    }

    fun clearAll() {
        generation += 1L
        for (listener in listeners) {
            listener.onClear()
        }
    }

    fun trimMemory(level: Int) {
        if (level >= TrimMemoryLevels.MODERATE) {
            generation += 1L
        }
        for (listener in listeners) {
            listener.onTrim(level)
        }
    }
}

/**
 * Deterministic `LazyColumn` slot-recycling `contentType` constants for the channel list.
 */
object ChannelListContentType {
    const val ROOT_CHANNEL: String = "channel_root"
    const val CHILD_CHANNEL: String = "channel_child"
    const val EXPANDED_CHANNEL: String = "channel_expanded"
    const val DM_SECTION: String = "dm_section"
    const val MOVE_TARGET_CHANNEL: String = "move_target_channel"
}

/**
 * Deterministic `LazyColumn` slot-recycling `contentType` constants for the chat timeline.
 */
object ChatTimelineContentType {
    const val SHOW_EARLIER: String = "show_earlier"
    const val DM_EMPTY: String = "dm_empty"
    const val SYSTEM_PILL: String = "system_pill"
    const val TIME_SEPARATOR: String = "time_separator"
    const val SENDER_HEADER: String = "sender_header"
    const val TEXT_SELF: String = "text_self"
    const val TEXT_PEER: String = "text_peer"
    const val PHOTO_SINGLE: String = "photo_single"
    const val PHOTO_STACK: String = "photo_stack"
    const val PENDING_ATTACHMENT: String = "pending_attachment"
    const val TYPING_INDICATOR: String = "typing_indicator"
    const val IME_SPACER: String = "ime_spacer"
}

/**
 * Deterministic `LazyColumn` `contentType` constants for mention & DM picker popovers.
 */
object MentionPickerContentType {
    const val MENTION_ALL: String = "mention_all"
    const val MENTION_USER: String = "mention_user"
    const val DM_PICKER_PERSON: String = "dm_picker_person"
}

/**
 * Deterministic `LazyColumn` `contentType` constants for the server welcome/bookmarks list.
 */
object ServerListContentType {
    const val SIDEBAR_ROW: String = "server_sidebar_row"
    const val LOADING: String = "server_loading"
    const val SECTION_HEADER: String = "server_section_header"
    const val EMPTY_STATE: String = "server_empty_state"
    const val BOOKMARK: String = "server_bookmark"
}

/**
 * Deterministic `LazyColumn` `contentType` constants for the Reader Inspector sheet.
 */
object ReaderInspectorContentType {
    const val HEADER: String = "reader_header"
    const val SECTION_HEADER: String = "reader_section_header"
    const val EMPTY: String = "reader_empty"
    const val READER_ROW: String = "reader_row"
    const val DIVIDER: String = "reader_divider"
    const val UNREAD_ROW: String = "unread_row"
}

fun channelRowContentType(
    depth: Int,
    hasParticipants: Boolean,
): String = when {
    hasParticipants -> ChannelListContentType.EXPANDED_CHANNEL
    depth <= 0 -> ChannelListContentType.ROOT_CHANNEL
    else -> ChannelListContentType.CHILD_CHANNEL
}

fun chatMessageContentType(message: ChannelChatMessage): String = when {
    message.isSystem -> ChatTimelineContentType.SYSTEM_PILL
    message.attachmentIds.size > 1 -> ChatTimelineContentType.PHOTO_STACK
    message.attachmentIds.size == 1 -> ChatTimelineContentType.PHOTO_SINGLE
    message.isLocal -> ChatTimelineContentType.TEXT_SELF
    else -> ChatTimelineContentType.TEXT_PEER
}

/**
 * Single O(n) pass collecting all parent channel IDs, replacing per-row O(n²)
 * `channels.any { it.parentId == row.channel.id }` scans during channel list composition.
 */
fun precomputeParentChannelIds(channels: List<Channel>): Set<String> {
    if (channels.isEmpty()) return emptySet()
    val parents = HashSet<String>(channels.size)
    for (channel in channels) {
        val parentId = channel.parentId
        if (!parentId.isNullOrEmpty()) {
            parents.add(parentId)
        }
    }
    return parents
}

/**
 * Stable `rememberSaveable` scroll-state key preserved across phone rotation,
 * foldable posture transitions, and compact ↔ tablet split-layout switches.
 */
fun conversationScrollStateKey(
    isDirectChat: Boolean,
    directPeerIdentity: String?,
    channelId: String?,
    channelName: String,
): String {
    if (isDirectChat) {
        val peer = directPeerIdentity?.trim().orEmpty().ifEmpty { channelName.trim() }
        return "dm:$peer"
    }
    val chKey = channelId?.trim().orEmpty().ifEmpty { channelName.trim() }
    return "ch:$chKey"
}
