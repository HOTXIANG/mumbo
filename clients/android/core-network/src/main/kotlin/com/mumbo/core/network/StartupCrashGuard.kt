package com.mumbo.core.network

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File

/**
 * Constants for crash-loop detection (`2` unclean exits within `15 s` -> Safe Mode).
 */
object StartupCrashGuardDefaults {
    const val STATE_FILE_NAME: String = "startup-guard.json"
    const val DEFAULT_UNCLEAN_EXIT_THRESHOLD: Int = 2
    const val DEFAULT_STABILITY_WINDOW_MS: Long = 15_000L
    const val MAX_STATE_FILE_BYTES: Int = 4_096
    private const val MAX_STORED_COUNT: Int = 1_000
    internal fun clampCount(count: Int): Int = count.coerceIn(0, MAX_STORED_COUNT)
}

/**
 * Evaluation snapshot emitted by [StartupCrashGuard].
 *
 * Keystore preservation invariant: Safe Mode recovery MUST NEVER clear `noBackupFilesDir/auth/`
 * or Android Keystore key alias `"mumbo.auth_session.aes256gcm.v1"`.
 */
data class StartupCrashGuardSnapshot(
    val shouldEnterSafeMode: Boolean,
    val uncleanExitCount: Int,
    val threshold: Int = StartupCrashGuardDefaults.DEFAULT_UNCLEAN_EXIT_THRESHOLD,
    val stabilityWindowMs: Long = StartupCrashGuardDefaults.DEFAULT_STABILITY_WINDOW_MS,
    val lastUncleanLaunchAgeMs: Long? = null,
    val safeModeActive: Boolean = false,
    val preservesKeychainCredentials: Boolean = true,
)

/**
 * Pure-JVM startup crash-loop guard persisting minimal non-secret state strictly inside
 * [crashDir] (`context.noBackupFilesDir/crash/startup-guard.json` on Android).
 *
 * Triggers Safe Mode after [uncleanExitThreshold] (default `2`) consecutive launches exit
 * uncleanly within [stabilityWindowMs] (default `15_000L` ms). Resets cleanly once a launch
 * stabilizes past the window, on clean termination, or when the user selects Continue Normally.
 */
class StartupCrashGuard(
    val crashDir: File,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
    uncleanExitThreshold: Int = StartupCrashGuardDefaults.DEFAULT_UNCLEAN_EXIT_THRESHOLD,
    stabilityWindowMs: Long = StartupCrashGuardDefaults.DEFAULT_STABILITY_WINDOW_MS,
    private val applyOwnerOnlyPermissions: (File, Boolean) -> Unit = PrivateCrashFileOps::applyOwnerOnlyPermissions,
) {
    val uncleanExitThreshold: Int = uncleanExitThreshold.coerceAtLeast(1)
    val stabilityWindowMs: Long = stabilityWindowMs.coerceAtLeast(1_000L)

    val stateFile: File
        get() = File(crashDir, StartupCrashGuardDefaults.STATE_FILE_NAME)

    private val lock = Any()
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    @Volatile
    private var snapshot: StartupCrashGuardSnapshot = StartupCrashGuardSnapshot(
        shouldEnterSafeMode = false,
        uncleanExitCount = 0,
        threshold = this.uncleanExitThreshold,
        stabilityWindowMs = this.stabilityWindowMs,
    )

    val currentSnapshot: StartupCrashGuardSnapshot
        get() = snapshot

    /**
     * Records a new process launch and evaluates whether the previous consecutive unclean exits
     * require entering Safe Mode. Tolerates missing, symlinked, or corrupt state files.
     */
    fun recordLaunch(): StartupCrashGuardSnapshot = synchronized(lock) {
        val now = nowMs()
        val previous = loadStateOrClean()
        var nextCount = StartupCrashGuardDefaults.clampCount(previous.uncleanExitCount)
        var lastAgeMs: Long? = null

        if (previous.pendingLaunch) {
            val prevLaunch = previous.launchTimestampMs
            if (prevLaunch == null) {
                nextCount = StartupCrashGuardDefaults.clampCount(nextCount + 1)
            } else {
                val ageMs = now - prevLaunch
                if (ageMs < 0L || ageMs < stabilityWindowMs) {
                    nextCount = StartupCrashGuardDefaults.clampCount(nextCount + 1)
                    lastAgeMs = ageMs.coerceAtLeast(0L)
                } else {
                    // Previous launch survived past the stability window before terminating.
                    nextCount = 0
                    lastAgeMs = ageMs
                }
            }
        }

        val shouldEnterSafeMode = nextCount >= uncleanExitThreshold
        persistState(
            PersistedState(
                schemaVersion = 1,
                uncleanExitCount = nextCount,
                pendingLaunch = !shouldEnterSafeMode,
                launchTimestampMs = if (shouldEnterSafeMode) previous.launchTimestampMs else now,
                safeModeActive = false,
            ),
        )
        val evaluated = StartupCrashGuardSnapshot(
            shouldEnterSafeMode = shouldEnterSafeMode,
            uncleanExitCount = nextCount,
            threshold = uncleanExitThreshold,
            stabilityWindowMs = stabilityWindowMs,
            lastUncleanLaunchAgeMs = lastAgeMs,
            safeModeActive = false,
            preservesKeychainCredentials = true,
        )
        snapshot = evaluated
        evaluated
    }

    /**
     * Called once the process has stayed alive past [stabilityWindowMs].
     * Clears the pending flag and resets the unclean-exit counter while keeping
     * [StartupCrashGuardSnapshot.safeModeActive] for current-session diagnostics.
     */
    fun markLaunchStabilized(): StartupCrashGuardSnapshot = synchronized(lock) {
        val keepSafeModeFlag = snapshot.safeModeActive
        persistState(
            PersistedState(
                schemaVersion = 1,
                uncleanExitCount = 0,
                pendingLaunch = false,
                launchTimestampMs = null,
                safeModeActive = false,
            ),
        )
        val updated = snapshot.copy(
            shouldEnterSafeMode = false,
            uncleanExitCount = 0,
            safeModeActive = keepSafeModeFlag,
        )
        snapshot = updated
        updated
    }

    /**
     * Records that the user entered Safe Mode recovery for this session.
     * Clears pending launch so the next launch starts cleanly while keeping [uncleanExitCount]
     * visible in the diagnostic bundle for the current session.
     */
    fun markSafeModeEntered(): StartupCrashGuardSnapshot = synchronized(lock) {
        val count = snapshot.uncleanExitCount
        persistState(
            PersistedState(
                schemaVersion = 1,
                uncleanExitCount = 0,
                pendingLaunch = false,
                launchTimestampMs = null,
                safeModeActive = true,
            ),
        )
        val updated = snapshot.copy(
            shouldEnterSafeMode = false,
            uncleanExitCount = count,
            safeModeActive = true,
            preservesKeychainCredentials = true,
        )
        snapshot = updated
        updated
    }

    /**
     * Resets the crash-loop counter when the user clicks "Continue Normally" and starts
     * tracking a fresh stability window.
     */
    fun acknowledgeAndResetForNormalLaunch(): StartupCrashGuardSnapshot = synchronized(lock) {
        val now = nowMs()
        persistState(
            PersistedState(
                schemaVersion = 1,
                uncleanExitCount = 0,
                pendingLaunch = true,
                launchTimestampMs = now,
                safeModeActive = false,
            ),
        )
        val updated = StartupCrashGuardSnapshot(
            shouldEnterSafeMode = false,
            uncleanExitCount = 0,
            threshold = uncleanExitThreshold,
            stabilityWindowMs = stabilityWindowMs,
            lastUncleanLaunchAgeMs = null,
            safeModeActive = false,
            preservesKeychainCredentials = true,
        )
        snapshot = updated
        updated
    }

    /**
     * Records a graceful process shutdown so the next launch is treated as clean.
     */
    fun recordCleanTermination(): StartupCrashGuardSnapshot = synchronized(lock) {
        persistState(
            PersistedState(
                schemaVersion = 1,
                uncleanExitCount = 0,
                pendingLaunch = false,
                launchTimestampMs = null,
                safeModeActive = false,
            ),
        )
        val updated = StartupCrashGuardSnapshot(
            shouldEnterSafeMode = false,
            uncleanExitCount = 0,
            threshold = uncleanExitThreshold,
            stabilityWindowMs = stabilityWindowMs,
            lastUncleanLaunchAgeMs = null,
            safeModeActive = false,
            preservesKeychainCredentials = true,
        )
        snapshot = updated
        updated
    }

    private fun loadStateOrClean(): PersistedState {
        val bytes = PrivateCrashFileOps.readBoundedRegularFile(
            file = stateFile,
            maxBytes = StartupCrashGuardDefaults.MAX_STATE_FILE_BYTES,
        ) ?: return PersistedState()
        return runCatching {
            val decoded = json.decodeFromString(PersistedState.serializer(), bytes.toString(Charsets.UTF_8))
            if (decoded.schemaVersion != 1 || decoded.uncleanExitCount < 0) {
                PersistedState()
            } else {
                decoded.copy(uncleanExitCount = StartupCrashGuardDefaults.clampCount(decoded.uncleanExitCount))
            }
        }.getOrDefault(PersistedState())
    }

    private fun persistState(state: PersistedState): Boolean = runCatching {
        val bytes = json.encodeToString(PersistedState.serializer(), state).toByteArray(Charsets.UTF_8)
        PrivateCrashFileOps.writeAtomicPrivateBytes(
            dir = crashDir,
            target = stateFile,
            bytes = bytes,
            permissionApplier = applyOwnerOnlyPermissions,
        )
    }.getOrDefault(false)

    @Serializable
    private data class PersistedState(
        @SerialName("schema_version")
        val schemaVersion: Int = 1,
        @SerialName("unclean_exit_count")
        val uncleanExitCount: Int = 0,
        @SerialName("pending_launch")
        val pendingLaunch: Boolean = false,
        @SerialName("launch_timestamp_ms")
        val launchTimestampMs: Long? = null,
        @SerialName("safe_mode_active")
        val safeModeActive: Boolean = false,
    )
}
