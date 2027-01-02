package com.mumbo.feature.channels

import android.content.Context
import com.mumbo.core.network.DownlinkAudioMode
import com.mumbo.core.network.SpeakerMixPreference
import com.mumbo.core.network.canonicalAuthServerUrl
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.util.Locale

/**
 * Normalizes a server base URL into a stable preference partition key for
 * per-`(server, remote_user)` audio overrides and manual split persistence.
 */
internal fun normalizeAudioMixServerKey(rawUrl: String): String {
    val trimmed = rawUrl.trim()
    if (trimmed.isEmpty()) return ""
    return canonicalAuthServerUrl(trimmed) ?: trimmed.trimEnd('/').lowercase(Locale.US)
}

/**
 * Persists non-sensitive ADR-0009 downlink audio preferences across channels, reconnects,
 * and app restarts:
 * - Global preferred downlink audio mode (`mixed` default vs `direct`).
 * - Per-`(serverKey, remoteUserIdentity)` volume (`0.0..3.0`), local mute, and manual split choice.
 *
 * Strictly stores zero tokens, credentials, or E2EE keys.
 */
interface AudioMixPreferencesStore {
    fun loadPreferredDownlinkMode(): DownlinkAudioMode
    fun savePreferredDownlinkMode(mode: DownlinkAudioMode)
    fun loadUserAudioOverrides(serverKey: String): Map<String, UserAudioOverride>
    fun saveUserAudioOverride(serverKey: String, remoteUserIdentity: String, override: UserAudioOverride)
    fun clearUserAudioOverride(serverKey: String, remoteUserIdentity: String)
}

/**
 * Thread-safe in-memory [AudioMixPreferencesStore] used in JVM unit tests and previews.
 */
class InMemoryAudioMixPreferencesStore(
    initialPreferredMode: DownlinkAudioMode = DownlinkAudioMode.Mixed,
) : AudioMixPreferencesStore {
    private val lock = Any()
    private var preferredMode: DownlinkAudioMode = initialPreferredMode
    private val overridesByServer = linkedMapOf<String, LinkedHashMap<String, UserAudioOverride>>()

    override fun loadPreferredDownlinkMode(): DownlinkAudioMode = synchronized(lock) { preferredMode }

    override fun savePreferredDownlinkMode(mode: DownlinkAudioMode) {
        synchronized(lock) {
            preferredMode = mode
        }
    }

    override fun loadUserAudioOverrides(serverKey: String): Map<String, UserAudioOverride> {
        val key = normalizeAudioMixServerKey(serverKey)
        if (key.isEmpty()) return emptyMap()
        return synchronized(lock) {
            overridesByServer[key]?.toMap().orEmpty()
        }
    }

    override fun saveUserAudioOverride(
        serverKey: String,
        remoteUserIdentity: String,
        override: UserAudioOverride,
    ) {
        val key = normalizeAudioMixServerKey(serverKey)
        val user = remoteUserIdentity.trim()
        if (key.isEmpty() || !SpeakerMixPreference.isValidSpeakerKey(user)) return
        val persisted = override.withoutEphemeralRuntimeFields()
        synchronized(lock) {
            val map = overridesByServer.getOrPut(key) { linkedMapOf() }
            if (persisted.isDefault) {
                map.remove(user)
            } else {
                map[user] = persisted
            }
        }
    }

    override fun clearUserAudioOverride(serverKey: String, remoteUserIdentity: String) {
        val key = normalizeAudioMixServerKey(serverKey)
        val user = remoteUserIdentity.trim()
        if (key.isEmpty() || user.isEmpty()) return
        synchronized(lock) {
            overridesByServer[key]?.remove(user)
        }
    }
}

/**
 * `SharedPreferences`-backed [AudioMixPreferencesStore] for Android production builds.
 * Uses tolerant JSON parsing so corrupted entries or app downgrades never crash.
 */
class SharedPreferencesAudioMixPreferencesStore(
    context: Context,
) : AudioMixPreferencesStore {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val json = Json { ignoreUnknownKeys = true }
    private val lock = Any()

    override fun loadPreferredDownlinkMode(): DownlinkAudioMode = synchronized(lock) {
        val raw = prefs.getString(KEY_PREFERRED_MODE, null)
        if (raw.isNullOrBlank()) {
            DownlinkAudioMode.Mixed
        } else {
            DownlinkAudioMode.fromWireValue(raw)
        }
    }

    override fun savePreferredDownlinkMode(mode: DownlinkAudioMode) {
        synchronized(lock) {
            prefs.edit().putString(KEY_PREFERRED_MODE, mode.wireValue).apply()
        }
    }

    override fun loadUserAudioOverrides(serverKey: String): Map<String, UserAudioOverride> {
        val key = normalizeAudioMixServerKey(serverKey)
        if (key.isEmpty()) return emptyMap()
        return synchronized(lock) {
            val raw = prefs.getString(serverOverridesKey(key), null) ?: return@synchronized emptyMap()
            parseOverridesJson(raw)
        }
    }

    override fun saveUserAudioOverride(
        serverKey: String,
        remoteUserIdentity: String,
        override: UserAudioOverride,
    ) {
        val key = normalizeAudioMixServerKey(serverKey)
        val user = remoteUserIdentity.trim()
        if (key.isEmpty() || !SpeakerMixPreference.isValidSpeakerKey(user)) return
        val persisted = override.withoutEphemeralRuntimeFields()
        synchronized(lock) {
            val current = prefs.getString(serverOverridesKey(key), null)
                ?.let(::parseOverridesJson)
                ?.toMutableMap()
                ?: linkedMapOf()
            if (persisted.isDefault) {
                current.remove(user)
            } else {
                current[user] = persisted
            }
            val storageKey = serverOverridesKey(key)
            if (current.isEmpty()) {
                prefs.edit().remove(storageKey).apply()
            } else {
                prefs.edit().putString(storageKey, encodeOverridesJson(current)).apply()
            }
        }
    }

    override fun clearUserAudioOverride(serverKey: String, remoteUserIdentity: String) {
        val key = normalizeAudioMixServerKey(serverKey)
        val user = remoteUserIdentity.trim()
        if (key.isEmpty() || user.isEmpty()) return
        synchronized(lock) {
            val storageKey = serverOverridesKey(key)
            val current = prefs.getString(storageKey, null)
                ?.let(::parseOverridesJson)
                ?.toMutableMap()
                ?: return
            if (current.remove(user) != null) {
                if (current.isEmpty()) {
                    prefs.edit().remove(storageKey).apply()
                } else {
                    prefs.edit().putString(storageKey, encodeOverridesJson(current)).apply()
                }
            }
        }
    }

    private fun parseOverridesJson(raw: String): Map<String, UserAudioOverride> {
        val root = runCatching { json.parseToJsonElement(raw).jsonObject }.getOrNull() ?: return emptyMap()
        val result = linkedMapOf<String, UserAudioOverride>()
        for ((identity, element) in root) {
            if (!SpeakerMixPreference.isValidSpeakerKey(identity)) continue
            val obj = runCatching { element.jsonObject }.getOrNull() ?: continue
            val rawVolume = obj["volume"]?.jsonPrimitive?.doubleOrNull?.toFloat()
                ?: UserAudioOverride.DEFAULT_VOLUME
            val volume = if (rawVolume.isFinite()) {
                UserAudioOverride.snapVolume(rawVolume)
            } else {
                UserAudioOverride.DEFAULT_VOLUME
            }
            val muted = obj["muted"]?.jsonPrimitive?.booleanOrNull ?: false
            val split = obj["split"]?.jsonPrimitive?.booleanOrNull ?: false
            val override = UserAudioOverride(
                volume = volume,
                isLocallyMuted = muted,
                isSplit = split,
                hasLocalFx = false,
                routingStatus = if (split) UserAudioRoutingStatus.SplitLocalFx else UserAudioRoutingStatus.ServerMix,
            )
            if (!override.isDefault) {
                result[identity] = override
            }
        }
        return result
    }

    private fun encodeOverridesJson(map: Map<String, UserAudioOverride>): String {
        val obj: JsonObject = buildJsonObject {
            for ((identity, override) in map) {
                if (!SpeakerMixPreference.isValidSpeakerKey(identity)) continue
                val clean = override.withoutEphemeralRuntimeFields()
                if (clean.isDefault) continue
                put(
                    identity,
                    buildJsonObject {
                        put("volume", JsonPrimitive(clean.volume.toDouble()))
                        put("muted", JsonPrimitive(clean.isLocallyMuted))
                        put("split", JsonPrimitive(clean.isSplit))
                    },
                )
            }
        }
        return obj.toString()
    }

    private fun serverOverridesKey(normalizedServerKey: String): String =
        "$KEY_OVERRIDES_PREFIX$normalizedServerKey"

    companion object {
        private const val PREFS_NAME = "mumbo_audio_mix_preferences"
        private const val KEY_PREFERRED_MODE = "preferred_downlink_audio_mode"
        private const val KEY_OVERRIDES_PREFIX = "server_overrides::"
    }
}

private fun UserAudioOverride.withoutEphemeralRuntimeFields(): UserAudioOverride =
    UserAudioOverride(
        volume = UserAudioOverride.snapVolume(volume),
        isLocallyMuted = isLocallyMuted,
        isSplit = isSplit,
        hasLocalFx = false,
        routingStatus = if (isSplit) UserAudioRoutingStatus.SplitLocalFx else UserAudioRoutingStatus.ServerMix,
    )
