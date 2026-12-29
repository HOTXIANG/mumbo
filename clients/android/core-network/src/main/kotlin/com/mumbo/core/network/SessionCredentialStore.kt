package com.mumbo.core.network

import kotlinx.serialization.Serializable
import java.io.IOException
import java.net.URI
import java.net.URISyntaxException
import java.util.Locale

/**
 * Redacted persisted auth session record scoped to a single canonical server URL.
 * Never log raw `accessToken` or `refreshToken`.
 */
@Serializable
data class StoredAuthSession(
    val serverUrl: String,
    val user: AuthUser,
    val accessToken: String,
    val accessExpiresAt: String,
    val refreshToken: String,
    val refreshExpiresAt: String,
    val familyId: String,
    val authMethod: String,
) {
    val isGuest: Boolean
        get() = authMethod.equals("guest", ignoreCase = true) ||
            user.provider.equals("guest", ignoreCase = true)

    val isSignedInAccount: Boolean
        get() = !isGuest && user.userId.isNotBlank() && accessToken.isNotBlank()

    override fun toString(): String =
        "StoredAuthSession(serverUrl=$serverUrl, userId=${user.userId}, " +
            "provider=${user.provider}, authMethod=$authMethod, familyId=$familyId, " +
            "accessExpiresAt=$accessExpiresAt, refreshExpiresAt=$refreshExpiresAt, " +
            "accessToken=<redacted>, refreshToken=<redacted>)"
}

/**
 * Thrown when encrypted credential storage (e.g., AndroidKeyStore) is temporarily locked
 * or unavailable. Callers must keep the session in a locked state rather than silently
 * downgrading a signed-in user to Guest identity.
 */
class SessionCredentialStoreUnavailableException(
    message: String,
    cause: Throwable? = null,
) : IOException(message, cause)

/**
 * Canonicalizes a server base URL for credential scoping (`scheme://host[:port][/path]`).
 * Strips query strings, fragments, userinfo, trailing slashes, and default ports (`80`/`443`).
 */
fun canonicalAuthServerUrl(rawUrl: String): String? {
    val trimmed = rawUrl.trim()
    if (trimmed.isEmpty() || trimmed.contains('\\')) return null
    if (trimmed.any { it.isWhitespace() || it.isISOControl() }) return null
    val uri = try {
        URI(trimmed)
    } catch (_: URISyntaxException) {
        return null
    } catch (_: IllegalArgumentException) {
        return null
    }
    if (uri.rawUserInfo != null) return null
    val scheme = uri.scheme?.lowercase(Locale.US) ?: return null
    if (scheme != "http" && scheme != "https") return null
    val host = uri.host?.lowercase(Locale.US)?.takeIf { it.isNotEmpty() } ?: return null
    val portSuffix = when (val port = uri.port) {
        -1 -> ""
        80 -> if (scheme == "http") "" else ":80"
        443 -> if (scheme == "https") "" else ":443"
        in 1..65535 -> ":$port"
        else -> return null
    }
    val rawPath = uri.rawPath.orEmpty().trimEnd('/')
    return "$scheme://$host$portSuffix$rawPath"
}

/**
 * Encrypted session credential store seam.
 * - Production (`clients/android/app`): `AndroidKeyStoreSessionCredentialStore` (AES-256-GCM + `noBackupFilesDir/auth/`).
 * - JVM tests: [InMemorySessionCredentialStore].
 */
interface SessionCredentialStore {
    /**
     * Loads the stored session for [serverUrl].
     * Returns `null` only when no record exists for [serverUrl].
     * Throws [SessionCredentialStoreUnavailableException] when encrypted storage is locked or unreadable.
     */
    fun load(serverUrl: String): StoredAuthSession?

    /**
     * Persists [session] keyed by its canonicalized server URL.
     * Throws [SessionCredentialStoreUnavailableException] when encryption or write fails.
     */
    fun save(session: StoredAuthSession)

    /**
     * Deletes any stored session for [serverUrl].
     */
    fun clear(serverUrl: String)
}

/**
 * Thread-safe in-memory [SessionCredentialStore] for JVM unit tests and offline previews.
 */
class InMemorySessionCredentialStore : SessionCredentialStore {
    private val sessions = linkedMapOf<String, StoredAuthSession>()

    @Volatile
    var isLocked: Boolean = false

    @Volatile
    var failSaves: Boolean = false

    @Synchronized
    override fun load(serverUrl: String): StoredAuthSession? {
        if (isLocked) {
            throw SessionCredentialStoreUnavailableException("Credential store is temporarily locked.")
        }
        val key = canonicalAuthServerUrl(serverUrl) ?: return null
        return sessions[key]
    }

    @Synchronized
    override fun save(session: StoredAuthSession) {
        if (isLocked || failSaves) {
            throw SessionCredentialStoreUnavailableException("Credential store is temporarily unavailable.")
        }
        val key = canonicalAuthServerUrl(session.serverUrl)
            ?: throw IllegalArgumentException("Invalid server URL for credential storage")
        sessions[key] = session.copy(serverUrl = key)
    }

    @Synchronized
    override fun clear(serverUrl: String) {
        val key = canonicalAuthServerUrl(serverUrl) ?: return
        sessions.remove(key)
    }

    @Synchronized
    fun snapshotKeys(): Set<String> = sessions.keys.toSet()

    @Synchronized
    fun clearAll() {
        sessions.clear()
    }
}
