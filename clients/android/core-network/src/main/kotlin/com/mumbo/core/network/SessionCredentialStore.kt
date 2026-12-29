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
 * Encrypted opted-in account password record scoped to `(canonicalServerUrl, normalizedUsername)`.
 * Strictly redacts [password] in [toString].
 */
@Serializable
data class StoredAccountPassword(
    val serverUrl: String,
    val username: String,
    val password: String,
) {
    val normalizedUsername: String
        get() = AccountAuthValidation.normalizedUsername(username)

    override fun toString(): String =
        "StoredAccountPassword(serverUrl=$serverUrl, username=$username, password=<redacted>)"
}

/**
 * Strictly secret-free saved identity summary for Server List cold-start hydration.
 * Never carries tokens, passwords, or raw internal `usr_...` strings in [toString].
 */
data class SavedIdentitySummary(
    val serverUrl: String,
    val userId: String = "",
    val displayName: String = "",
    val username: String = "",
    val provider: String = "guest",
    val authMethod: String = "guest",
    val hasStoredSession: Boolean = false,
    val hasRememberedPassword: Boolean = false,
    val rememberedPasswordUsername: String? = null,
    val isCredentialStoreLocked: Boolean = false,
) {
    val isGuest: Boolean
        get() = authMethod.equals("guest", ignoreCase = true) ||
            provider.equals("guest", ignoreCase = true)

    val isSignedInAccount: Boolean
        get() = hasStoredSession && !isGuest && userId.isNotBlank()

    val preferredDisplayLabel: String
        get() = preferredDisplayLabel(
            displayName = displayName,
            username = username,
            userId = userId,
            isGuest = isGuest && !hasRememberedPassword,
        )

    val preferredHandle: String?
        get() = preferredDisplayHandle(
            username = username,
            userId = userId,
        )

    fun hasRememberedPasswordFor(expectedUsername: String?): Boolean {
        if (!hasRememberedPassword) return false
        val owner = rememberedPasswordUsername
            ?.let(AccountAuthValidation::normalizedUsername)
            ?.takeIf { it.isNotEmpty() }
            ?: return false
        val expected = expectedUsername
            ?.let(AccountAuthValidation::normalizedUsername)
            ?.takeIf { it.isNotEmpty() }
            ?: return false
        return owner == expected
    }

    override fun toString(): String =
        "SavedIdentitySummary(serverUrl=$serverUrl, isGuest=$isGuest, " +
            "label=$preferredDisplayLabel, hasStoredSession=$hasStoredSession, " +
            "hasRememberedPassword=$hasRememberedPassword, " +
            "isCredentialStoreLocked=$isCredentialStoreLocked)"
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

    /**
     * Loads an opted-in account password for [serverUrl] ONLY when its stored owner username
     * strictly matches normalized [expectedUsername]. Missing owner or mismatch fails closed (`null`).
     */
    fun loadPassword(serverUrl: String, expectedUsername: String): String? = null

    /**
     * Loads the normalized owner username bound to the saved password for [serverUrl]
     * without returning password bytes. Returns `null` if absent or missing owner metadata.
     */
    fun loadSavedPasswordUsername(serverUrl: String): String? = null

    /**
     * Persists an opted-in password bound to `(canonicalUrl, normalizedUsername)`.
     */
    fun savePassword(serverUrl: String, username: String, password: String) {}

    /**
     * Deletes and wipes any stored password for [serverUrl].
     */
    fun clearPassword(serverUrl: String) {}

    /**
     * Deletes both stored session and saved password for [serverUrl].
     */
    fun clearAll(serverUrl: String) {
        clear(serverUrl)
        clearPassword(serverUrl)
    }

    /**
     * Reads strictly secret-free saved identity summaries for [knownServerUrls] without
     * prompting the user, issuing network calls, or initializing audio hardware.
     */
    fun loadSavedIdentitySummaries(knownServerUrls: Collection<String>): Map<String, SavedIdentitySummary> {
        val result = linkedMapOf<String, SavedIdentitySummary>()
        val seen = linkedSetOf<String>()
        for (rawUrl in knownServerUrls) {
            val canonical = canonicalAuthServerUrl(rawUrl) ?: continue
            if (!seen.add(canonical)) continue
            try {
                val session = load(canonical)
                val passwordOwner = loadSavedPasswordUsername(canonical)
                val hasPassword = passwordOwner != null
                if (session != null && !session.isGuest) {
                    result[canonical] = SavedIdentitySummary(
                        serverUrl = canonical,
                        userId = session.user.userId,
                        displayName = session.user.displayName,
                        username = session.user.username,
                        provider = session.user.provider,
                        authMethod = session.authMethod,
                        hasStoredSession = true,
                        hasRememberedPassword = hasPassword,
                        rememberedPasswordUsername = passwordOwner,
                        isCredentialStoreLocked = false,
                    )
                } else if (hasPassword) {
                    result[canonical] = SavedIdentitySummary(
                        serverUrl = canonical,
                        username = passwordOwner.orEmpty(),
                        provider = "local",
                        authMethod = "local_login",
                        hasStoredSession = false,
                        hasRememberedPassword = true,
                        rememberedPasswordUsername = passwordOwner,
                        isCredentialStoreLocked = false,
                    )
                }
            } catch (_: SessionCredentialStoreUnavailableException) {
                result[canonical] = SavedIdentitySummary(
                    serverUrl = canonical,
                    isCredentialStoreLocked = true,
                )
            }
        }
        return result
    }
}

/**
 * Thread-safe in-memory [SessionCredentialStore] for JVM unit tests and offline previews.
 */
class InMemorySessionCredentialStore : SessionCredentialStore {
    private val sessions = linkedMapOf<String, StoredAuthSession>()
    private val passwords = linkedMapOf<String, StoredAccountPassword>()

    @Volatile
    var isLocked: Boolean = false

    @Volatile
    var failSaves: Boolean = false

    @Volatile
    var failPasswordSaves: Boolean = false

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
    override fun loadPassword(serverUrl: String, expectedUsername: String): String? {
        if (isLocked) {
            throw SessionCredentialStoreUnavailableException("Credential store is temporarily locked.")
        }
        val key = canonicalAuthServerUrl(serverUrl) ?: return null
        val expected = AccountAuthValidation.normalizedUsername(expectedUsername)
        if (expected.isEmpty()) return null
        val record = passwords[key] ?: return null
        if (record.normalizedUsername.isEmpty() || record.normalizedUsername != expected) {
            return null
        }
        return record.password.takeIf { it.isNotEmpty() }
    }

    @Synchronized
    override fun loadSavedPasswordUsername(serverUrl: String): String? {
        if (isLocked) {
            throw SessionCredentialStoreUnavailableException("Credential store is temporarily locked.")
        }
        val key = canonicalAuthServerUrl(serverUrl) ?: return null
        val record = passwords[key] ?: return null
        return record.normalizedUsername.takeIf { it.isNotEmpty() }
    }

    @Synchronized
    override fun savePassword(serverUrl: String, username: String, password: String) {
        if (isLocked || failSaves || failPasswordSaves) {
            throw SessionCredentialStoreUnavailableException("Credential store is temporarily unavailable.")
        }
        val key = canonicalAuthServerUrl(serverUrl)
            ?: throw IllegalArgumentException("Invalid server URL for credential storage")
        val normalizedUser = AccountAuthValidation.normalizedUsername(username)
        require(normalizedUser.isNotEmpty()) { "Username is required for saved password storage" }
        require(password.isNotEmpty()) { "Password must not be empty" }
        passwords[key] = StoredAccountPassword(
            serverUrl = key,
            username = normalizedUser,
            password = password,
        )
    }

    /** Test-only helper simulating an ownerless/corrupt password record for fail-closed verification. */
    @Synchronized
    fun putRawPasswordRecordForTesting(serverUrl: String, username: String, password: String) {
        val key = canonicalAuthServerUrl(serverUrl) ?: return
        passwords[key] = StoredAccountPassword(serverUrl = key, username = username, password = password)
    }

    @Synchronized
    override fun clearPassword(serverUrl: String) {
        val key = canonicalAuthServerUrl(serverUrl) ?: return
        passwords.remove(key)
    }

    @Synchronized
    fun snapshotKeys(): Set<String> = sessions.keys.toSet()

    @Synchronized
    fun snapshotPasswordKeys(): Set<String> = passwords.keys.toSet()

    @Synchronized
    fun clearAll() {
        sessions.clear()
        passwords.clear()
    }
}
