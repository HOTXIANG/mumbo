package com.mumbo.android.update

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import com.mumbo.core.network.AppUpdateDefaults
import com.mumbo.core.network.AppUpdateManifestValidator
import java.io.File

/**
 * Result of attempting to launch the system package installer for a verified APK.
 */
sealed class ApkInstallLaunchResult {
    data object Launched : ApkInstallLaunchResult()
    data object NeedsUnknownSourcesPermission : ApkInstallLaunchResult()
    data class Failed(val message: String) : ApkInstallLaunchResult()
}

/**
 * Android-specific APK installation helper encapsulating:
 * - Private `cacheDir/updates/` staging & stale APK cleanup.
 * - `FileProvider` URI sharing via `${applicationId}.update_provider` (never `file://`).
 * - API 26+ (`Build.VERSION_CODES.O`) `canRequestPackageInstalls()` check and
 *   `Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES` fallback.
 *
 * Strictly does NOT interact with `AudioManager`, `LiveKitVoiceTransport`, or
 * `VoiceForegroundService` so active voice calls and `MODE_IN_COMMUNICATION` stay intact.
 */
class ApkInstallHelper(private val appContext: Context) {

    val updatesCacheDir: File
        get() = File(appContext.cacheDir, AppUpdateDefaults.UPDATES_CACHE_SUBDIR)

    val providerAuthority: String
        get() = "${appContext.packageName}.update_provider"

    /**
     * Ensures `cacheDir/updates/` exists and returns it.
     */
    fun ensureUpdatesCacheDir(): File {
        val dir = updatesCacheDir
        if (!dir.exists()) {
            dir.mkdirs()
        }
        return dir
    }

    /**
     * Deletes stale APKs and leftover `.part` files inside `cacheDir/updates/`.
     * Pass [keepFileName] to preserve an actively staged or verified APK.
     */
    fun cleanupStaleApks(keepFileName: String? = null) {
        val dir = updatesCacheDir
        if (!dir.isDirectory) return
        val files = dir.listFiles() ?: return
        for (file in files) {
            if (!file.isFile) continue
            if (keepFileName != null && file.name == keepFileName) continue
            val isStaleUpdateFile = file.name.endsWith(".apk") || file.name.endsWith(".part")
            if (isStaleUpdateFile) {
                runCatching { file.delete() }
            }
        }
    }

    /**
     * Returns whether the app is allowed to request package installations on this OS version.
     * Always returns `true` on Android 7.0–7.1 (API 24–25) where per-app unknown-sources toggle
     * does not exist.
     */
    fun canRequestPackageInstalls(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            runCatching { appContext.packageManager.canRequestPackageInstalls() }.getOrDefault(false)
        } else {
            true
        }
    }

    /**
     * Builds the system Settings intent for per-app Unknown App Sources permission (API 26+).
     * Returns `null` on API 24–25.
     */
    fun createUnknownAppSourcesIntent(context: Context = appContext): Intent? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return null
        return Intent(
            Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            Uri.parse("package:${context.packageName}"),
        ).apply {
            if (context !is Activity) {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        }
    }

    /**
     * Opens Android's per-app "Install unknown apps" settings screen on API 26+.
     */
    fun openUnknownAppSourcesSettings(context: Context): Boolean {
        val intent = createUnknownAppSourcesIntent(context) ?: return false
        return runCatching {
            context.startActivity(intent)
            true
        }.getOrDefault(false)
    }

    /**
     * Builds an `ACTION_VIEW` install intent exposing [apkFile] solely via `FileProvider`
     * with `FLAG_GRANT_READ_URI_PERMISSION`. Never exposes `file://` URIs.
     */
    fun createInstallIntent(apkFile: File, context: Context = appContext): Intent {
        require(apkFile.isFile) { "Verified APK file does not exist." }
        require(AppUpdateManifestValidator.isSafeApkFilename(apkFile.name)) {
            "Refusing to install APK with unsafe filename."
        }
        val canonicalCacheDir = updatesCacheDir.canonicalFile
        val canonicalApk = apkFile.canonicalFile
        val cachePrefix = canonicalCacheDir.path.let {
            if (it.endsWith(File.separator)) it else "$it${File.separator}"
        }
        require(canonicalApk.path.startsWith(cachePrefix)) {
            "Refusing to share APK outside update cache directory."
        }

        val contentUri = FileProvider.getUriForFile(context, providerAuthority, canonicalApk)
        return Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(contentUri, APK_MIME_TYPE)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (context !is Activity) {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        }
    }

    /**
     * Checks unknown-sources permission and launches the system installer for a verified APK.
     */
    fun launchInstall(context: Context, apkFile: File): ApkInstallLaunchResult {
        if (!canRequestPackageInstalls()) {
            return ApkInstallLaunchResult.NeedsUnknownSourcesPermission
        }
        return try {
            val intent = createInstallIntent(apkFile, context)
            context.startActivity(intent)
            ApkInstallLaunchResult.Launched
        } catch (_: ActivityNotFoundException) {
            ApkInstallLaunchResult.Failed("No system package installer is available on this device.")
        } catch (err: Throwable) {
            val redacted = AppUpdateManifestValidator.redactErrorMessage(
                err.message ?: "Unable to launch package installer.",
            )
            ApkInstallLaunchResult.Failed(redacted)
        }
    }

    companion object {
        private const val APK_MIME_TYPE = "application/vnd.android.package-archive"
    }
}
