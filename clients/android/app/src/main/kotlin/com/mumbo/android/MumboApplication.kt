package com.mumbo.android

import android.app.Application
import android.os.Build
import android.system.Os
import com.mumbo.android.auth.AndroidKeyStoreSessionCredentialStore
import com.mumbo.android.update.ApkInstallHelper
import com.mumbo.core.network.AppUpdateService
import com.mumbo.core.network.CrashBreadcrumbDefaults
import com.mumbo.core.network.CrashBreadcrumbStore
import com.mumbo.core.network.DiagnosticBundleDefaults
import com.mumbo.core.network.DiagnosticBundleExporter
import com.mumbo.core.network.SessionCredentialStore
import com.mumbo.core.network.StartupCrashGuard
import com.mumbo.core.network.StartupCrashGuardSnapshot
import com.mumbo.core.voice.LiveKitVoiceTransport
import com.mumbo.core.voice.VoiceTransport
import com.mumbo.feature.channels.AudioMixPreferencesStore
import com.mumbo.feature.channels.SharedBitmapCacheRegistry
import com.mumbo.feature.channels.SharedPreferencesAudioMixPreferencesStore
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Pure-JVM re-entrancy-safe uncaught exception handler wrapper that records a bounded,
 * redacted crash breadcrumb without throwing and always chains [previousHandler].
 */
class RedactedUncaughtExceptionHandler(
    private val previousHandler: Thread.UncaughtExceptionHandler?,
    private val onRecordCrash: (threadName: String, throwable: Throwable) -> Unit,
    private val reentrancyGuard: AtomicBoolean = AtomicBoolean(false),
) : Thread.UncaughtExceptionHandler {
    override fun uncaughtException(thread: Thread, throwable: Throwable) {
        if (!reentrancyGuard.compareAndSet(false, true)) {
            return
        }
        try {
            onRecordCrash(thread.name, throwable)
        } catch (_: Throwable) {
            // Never throw inside an uncaught exception handler.
        } finally {
            previousHandler?.uncaughtException(thread, throwable)
        }
    }
}

class MumboApplication : Application() {
    val voiceTransport: VoiceTransport by lazy {
        LiveKitVoiceTransport(applicationContext)
    }

    val appUpdateService: AppUpdateService by lazy {
        AppUpdateService()
    }

    val apkInstallHelper: ApkInstallHelper by lazy {
        ApkInstallHelper(applicationContext)
    }

    val sessionCredentialStore: SessionCredentialStore by lazy {
        AndroidKeyStoreSessionCredentialStore.fromContext(applicationContext)
    }

    val audioMixPreferencesStore: AudioMixPreferencesStore by lazy {
        SharedPreferencesAudioMixPreferencesStore(applicationContext)
    }

    /** Dedicated no-backup directory strictly separate from `noBackupFilesDir/auth/`. */
    val crashDir: File by lazy {
        File(noBackupFilesDir, CrashBreadcrumbDefaults.CRASH_DIR_NAME)
    }

    val diagnosticsShareDir: File by lazy {
        File(cacheDir, DIAGNOSTICS_CACHE_SUBDIR)
    }

    val crashBreadcrumbStore: CrashBreadcrumbStore by lazy {
        CrashBreadcrumbStore(
            crashDir = crashDir,
            applyOwnerOnlyPermissions = ::applyOwnerOnlyPermissions,
        )
    }

    val startupCrashGuard: StartupCrashGuard by lazy {
        StartupCrashGuard(
            crashDir = crashDir,
            applyOwnerOnlyPermissions = ::applyOwnerOnlyPermissions,
        )
    }

    @Volatile
    var isSafeModeSession: Boolean = false

    @Volatile
    var initialStartupSnapshot: StartupCrashGuardSnapshot = StartupCrashGuardSnapshot(
        shouldEnterSafeMode = false,
        uncleanExitCount = 0,
    )
        private set

    override fun onCreate() {
        super.onCreate()
        val snapshot = startupCrashGuard.recordLaunch()
        initialStartupSnapshot = snapshot

        val (versionName, versionCode) = readAppVersionInfo()
        val osSummary = buildAndroidOsSummary()
        val previousHandler = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler(
            RedactedUncaughtExceptionHandler(
                previousHandler = previousHandler,
                onRecordCrash = { _, throwable ->
                    crashBreadcrumbStore.saveThrowable(
                        throwable = throwable,
                        appVersion = versionName,
                        buildNumber = versionCode.toString(),
                        osVersion = osSummary,
                        platform = "android",
                    )
                },
            ),
        )
    }

    /**
     * Produces a bounded, double-redacted diagnostic bundle JSON reflecting live crash-guard
     * and breadcrumb state.
     */
    fun buildRedactedDiagnosticBundleJson(
        updateStateSummary: String,
        updateChannel: String,
        lastUpdateCheckAtMs: Long?,
    ): String {
        val (versionName, versionCode) = readAppVersionInfo()
        val guardSnapshot = startupCrashGuard.currentSnapshot
        val breadcrumb = crashBreadcrumbStore.loadRedacted()
        return DiagnosticBundleExporter.exportBundleJson(
            appVersion = versionName,
            buildNumber = versionCode.toString(),
            osVersion = buildAndroidOsSummary(),
            safeModeActive = isSafeModeSession || guardSnapshot.safeModeActive,
            crashLoopCount = guardSnapshot.uncleanExitCount,
            updateChannel = updateChannel,
            lastUpdateCheckAtMs = lastUpdateCheckAtMs,
            updateStateSummary = updateStateSummary,
            crashBreadcrumb = breadcrumb,
            platform = "android",
        )
    }

    /**
     * Writes [bundleJson] into app-private `cacheDir/diagnostics/mumbo-diagnostics-redacted.json`
     * with owner-only `0600` permissions for `FileProvider` sharing.
     */
    fun writeDiagnosticShareFile(bundleJson: String): File {
        val dir = diagnosticsShareDir
        if (dir.exists() && isSymlink(dir)) {
            throw SecurityException("Diagnostics export directory must not be a symlink.")
        }
        if (!dir.exists() && !dir.mkdirs()) {
            throw IllegalStateException("Unable to create diagnostics cache directory.")
        }
        applyOwnerOnlyPermissions(dir, true)

        val target = File(dir, DiagnosticBundleDefaults.DEFAULT_FILE_NAME)
        if (isSymlink(target) || target.isDirectory) {
            throw SecurityException("Diagnostics export path must be a regular file.")
        }
        val bytes = bundleJson.toByteArray(Charsets.UTF_8)
        require(bytes.size <= DiagnosticBundleDefaults.MAX_BUNDLE_BYTES) {
            "Diagnostic bundle exceeds maximum size."
        }
        val tempFile = File(dir, ".${DiagnosticBundleDefaults.DEFAULT_FILE_NAME}.tmp")
        if (isSymlink(tempFile)) {
            throw SecurityException("Diagnostics temp file must not be a symlink.")
        }
        FileOutputStream(tempFile).use { out ->
            out.write(bytes)
            out.flush()
            runCatching { out.fd.sync() }
        }
        applyOwnerOnlyPermissions(tempFile, false)
        if (!tempFile.renameTo(target)) {
            if (target.exists() && !target.delete()) {
                tempFile.delete()
                throw IllegalStateException("Unable to replace diagnostics export file.")
            }
            if (!tempFile.renameTo(target)) {
                tempFile.delete()
                throw IllegalStateException("Unable to finalize diagnostics export file.")
            }
        }
        applyOwnerOnlyPermissions(target, false)
        return target
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        SharedBitmapCacheRegistry.trimMemory(level)
    }

    override fun onLowMemory() {
        super.onLowMemory()
        SharedBitmapCacheRegistry.clearAll()
    }

    @Suppress("DEPRECATION")
    private fun readAppVersionInfo(): Pair<String, Long> = runCatching {
        val info = packageManager.getPackageInfo(packageName, 0)
        val versionName = info.versionName?.takeIf { it.isNotBlank() } ?: "0.1.0"
        val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            info.versionCode.toLong()
        }
        versionName to versionCode
    }.getOrDefault("0.1.0" to 1L)

    private fun buildAndroidOsSummary(): String {
        val release = Build.VERSION.RELEASE?.takeIf { it.isNotBlank() } ?: "unknown"
        val abi = Build.SUPPORTED_ABIS.firstOrNull()?.takeIf { it.isNotBlank() } ?: "unknown"
        return "Android $release (API ${Build.VERSION.SDK_INT}, $abi)"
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
        // Apply explicit POSIX 0700 (448) / 0600 (384) mode on Android.
        runCatching {
            Os.chmod(file.absolutePath, if (isDirectory) POSIX_DIR_MODE else POSIX_FILE_MODE)
        }
    }

    private fun isSymlink(file: File): Boolean {
        val canonicalMismatch = runCatching {
            val parent = file.parentFile ?: return@runCatching false
            file.canonicalFile != File(parent.canonicalFile, file.name)
        }.getOrDefault(true)
        if (canonicalMismatch) return true
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            runCatching { java.nio.file.Files.isSymbolicLink(file.toPath()) }.getOrDefault(false)
        } else {
            false
        }
    }

    companion object {
        const val DIAGNOSTICS_CACHE_SUBDIR: String = "diagnostics"
        private const val POSIX_DIR_MODE: Int = 448 // 0700
        private const val POSIX_FILE_MODE: Int = 384 // 0600
    }
}
