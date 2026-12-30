package com.mumbo.core.network

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermission
import java.text.SimpleDateFormat
import java.util.Date
import java.util.EnumSet
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.atomic.AtomicLong

/**
 * Constants governing bounded, redacted crash breadcrumb persistence.
 */
object CrashBreadcrumbDefaults {
    const val CRASH_DIR_NAME: String = "crash"
    const val BREADCRUMB_FILE_NAME: String = "last-crash-breadcrumb.json"
    const val MAX_PAYLOAD_BYTES: Int = 4_096
    const val MAX_CALL_STACK_FRAMES: Int = 16
    const val MAX_FIELD_LENGTH: Int = 512
}

/**
 * Bounded, redacted uncaught-exception breadcrumb stored strictly under
 * `context.noBackupFilesDir/crash/last-crash-breadcrumb.json`.
 */
@Serializable
data class CrashBreadcrumb(
    @SerialName("schema_version")
    val schemaVersion: Int = 1,
    val timestamp: String,
    @SerialName("app_version")
    val appVersion: String,
    @SerialName("build_number")
    val buildNumber: String,
    val platform: String = "android",
    @SerialName("os_version")
    val osVersion: String,
    @SerialName("exception_name")
    val exceptionName: String,
    val reason: String,
    @SerialName("call_stack_symbols")
    val callStackSymbols: List<String>,
    val truncated: Boolean = false,
) {
    /**
     * Returns a copy with every text field scrubbed through double redaction.
     */
    fun redacted(): CrashBreadcrumb = copy(
        timestamp = DiagnosticsRedactor.doubleRedact(timestamp),
        appVersion = DiagnosticsRedactor.doubleRedact(appVersion),
        buildNumber = DiagnosticsRedactor.doubleRedact(buildNumber),
        platform = DiagnosticsRedactor.doubleRedact(platform),
        osVersion = DiagnosticsRedactor.doubleRedact(osVersion),
        exceptionName = DiagnosticsRedactor.doubleRedact(exceptionName),
        reason = DiagnosticsRedactor.doubleRedact(reason),
        callStackSymbols = callStackSymbols.map(DiagnosticsRedactor::doubleRedact),
    )

    /**
     * Human-readable single-line summary for Safe Mode recovery UI.
     */
    fun summaryLine(): String {
        val safeName = DiagnosticsRedactor.doubleRedact(exceptionName)
        val safeReason = DiagnosticsRedactor.doubleRedact(reason)
        return if (safeReason.isEmpty()) safeName else "$safeName: $safeReason"
    }
}

/**
 * Shared API 24+-safe private file operations (symlink rejection, owner-only `0700`/`0600`
 * permissions, bounded reads, and atomic temp-file + rename writes).
 */
internal object PrivateCrashFileOps {
    private val tempCounter = AtomicLong(1L)

    fun formatIsoUtc(epochMs: Long): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US)
        fmt.timeZone = TimeZone.getTimeZone("UTC")
        return fmt.format(Date(epochMs))
    }

    /**
     * Detects symlinks using canonical path comparison (API 24+) plus `Files.isSymbolicLink`
     * when available (API 26+ / standard JVM).
     */
    fun isSymlink(file: File): Boolean {
        val canonicalMismatch = runCatching {
            val parent = file.parentFile ?: return@runCatching false
            val parentCanonical = parent.canonicalFile
            val expected = File(parentCanonical, file.name)
            file.canonicalFile != expected
        }.getOrDefault(true)
        if (canonicalMismatch) return true
        return runCatching {
            Files.isSymbolicLink(file.toPath())
        }.getOrDefault(false)
    }

    /**
     * Restricts [file] to owner-only permissions (`0700` for directories, `0600` for regular files).
     * Uses both `java.io.File` helpers and POSIX attributes when supported by the runtime.
     */
    fun applyOwnerOnlyPermissions(file: File, isDirectory: Boolean) {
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
        runCatching {
            val perms = if (isDirectory) {
                EnumSet.of(
                    PosixFilePermission.OWNER_READ,
                    PosixFilePermission.OWNER_WRITE,
                    PosixFilePermission.OWNER_EXECUTE,
                )
            } else {
                EnumSet.of(
                    PosixFilePermission.OWNER_READ,
                    PosixFilePermission.OWNER_WRITE,
                )
            }
            Files.setPosixFilePermissions(file.toPath(), perms)
        }
    }

    fun ensurePrivateDirectory(
        dir: File,
        permissionApplier: (File, Boolean) -> Unit,
    ): Boolean {
        if (isSymlink(dir)) return false
        if (!dir.exists() && !dir.mkdirs()) return false
        if (!dir.isDirectory || isSymlink(dir)) return false
        permissionApplier(dir, true)
        return true
    }

    fun writeAtomicPrivateBytes(
        dir: File,
        target: File,
        bytes: ByteArray,
        permissionApplier: (File, Boolean) -> Unit,
    ): Boolean {
        if (!ensurePrivateDirectory(dir, permissionApplier)) return false
        if (isSymlink(target) || target.isDirectory) return false

        val tempFile = File(dir, ".${target.name}.${tempCounter.getAndIncrement()}.tmp")
        return try {
            FileOutputStream(tempFile).use { output ->
                output.write(bytes)
                output.flush()
                runCatching { output.fd.sync() }
            }
            permissionApplier(tempFile, false)
            if (isSymlink(tempFile) || isSymlink(target)) {
                tempFile.delete()
                return false
            }
            if (!tempFile.renameTo(target)) {
                if (target.exists() && !target.delete()) {
                    tempFile.delete()
                    return false
                }
                if (!tempFile.renameTo(target)) {
                    tempFile.delete()
                    return false
                }
            }
            permissionApplier(target, false)
            true
        } catch (_: Throwable) {
            runCatching { tempFile.delete() }
            false
        }
    }

    fun readBoundedRegularFile(file: File, maxBytes: Int): ByteArray? {
        if (maxBytes <= 0) return null
        if (isSymlink(file) || !file.exists() || !file.isFile) return null
        return runCatching {
            FileInputStream(file).use { input ->
                val out = java.io.ByteArrayOutputStream()
                val buffer = ByteArray(1024)
                var total = 0
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    total += count
                    if (total > maxBytes) {
                        return@use null
                    }
                    out.write(buffer, 0, count)
                }
                out.toByteArray()
            }
        }.getOrNull()
    }

    fun deleteRegularFile(file: File): Boolean {
        if (isSymlink(file) || file.isDirectory) return false
        if (!file.exists()) return true
        return runCatching { file.delete() }.getOrDefault(false)
    }

    fun truncateChars(value: String, maxChars: Int): Pair<String, Boolean> {
        if (maxChars <= 0) return "" to value.isNotEmpty()
        if (value.length <= maxChars) return value to false
        var end = maxChars
        if (end > 0 && Character.isHighSurrogate(value[end - 1])) {
            end -= 1
        }
        return value.substring(0, end) to true
    }
}

/**
 * Codec ensuring every serialized breadcrumb is double-redacted and strictly bounded
 * in both frame count and UTF-8 byte length.
 */
object CrashBreadcrumbCodec {
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    fun encodeBounded(
        breadcrumb: CrashBreadcrumb,
        maxBytes: Int = CrashBreadcrumbDefaults.MAX_PAYLOAD_BYTES,
        maxFrames: Int = CrashBreadcrumbDefaults.MAX_CALL_STACK_FRAMES,
        maxFieldLength: Int = CrashBreadcrumbDefaults.MAX_FIELD_LENGTH,
    ): ByteArray {
        val scrubbed = breadcrumb.redacted()
        var wasTruncated = scrubbed.truncated

        val (safeTimestamp, tTs) = PrivateCrashFileOps.truncateChars(scrubbed.timestamp, 64)
        val (safeVersion, tVer) = PrivateCrashFileOps.truncateChars(scrubbed.appVersion, 64)
        val (safeBuild, tBuild) = PrivateCrashFileOps.truncateChars(scrubbed.buildNumber, 64)
        val (safePlatform, tPlat) = PrivateCrashFileOps.truncateChars(scrubbed.platform, 32)
        var (safeOs, tOs) = PrivateCrashFileOps.truncateChars(scrubbed.osVersion, 128)
        var (safeName, tName) = PrivateCrashFileOps.truncateChars(scrubbed.exceptionName, maxFieldLength)
        var (safeReason, tReason) = PrivateCrashFileOps.truncateChars(scrubbed.reason, maxFieldLength)

        val cappedFrames = scrubbed.callStackSymbols.take(maxFrames.coerceAtLeast(0))
        if (scrubbed.callStackSymbols.size > cappedFrames.size) {
            wasTruncated = true
        }
        val frames = cappedFrames.map { frame ->
            val (trimmed, didTrim) = PrivateCrashFileOps.truncateChars(frame, maxFieldLength)
            if (didTrim) wasTruncated = true
            trimmed
        }.toMutableList()

        if (tTs || tVer || tBuild || tPlat || tOs || tName || tReason) {
            wasTruncated = true
        }

        fun serialize(): ByteArray {
            val candidate = CrashBreadcrumb(
                schemaVersion = scrubbed.schemaVersion,
                timestamp = safeTimestamp,
                appVersion = safeVersion,
                buildNumber = safeBuild,
                platform = safePlatform,
                osVersion = safeOs,
                exceptionName = safeName,
                reason = safeReason,
                callStackSymbols = frames.toList(),
                truncated = wasTruncated,
            )
            return json.encodeToString(CrashBreadcrumb.serializer(), candidate).toByteArray(Charsets.UTF_8)
        }

        var encoded = serialize()
        if (maxBytes <= 0) return encoded

        while (encoded.size > maxBytes && frames.isNotEmpty()) {
            frames.removeAt(frames.lastIndex)
            wasTruncated = true
            encoded = serialize()
        }

        while (encoded.size > maxBytes && safeReason.isNotEmpty()) {
            val nextLen = (safeReason.length / 2).coerceAtLeast(0)
            safeReason = PrivateCrashFileOps.truncateChars(safeReason, nextLen).first
            wasTruncated = true
            encoded = serialize()
        }

        while (encoded.size > maxBytes && safeName.length > 16) {
            val nextLen = (safeName.length / 2).coerceAtLeast(16)
            safeName = PrivateCrashFileOps.truncateChars(safeName, nextLen).first
            wasTruncated = true
            encoded = serialize()
        }

        while (encoded.size > maxBytes && safeOs.length > 16) {
            val nextLen = (safeOs.length / 2).coerceAtLeast(16)
            safeOs = PrivateCrashFileOps.truncateChars(safeOs, nextLen).first
            wasTruncated = true
            encoded = serialize()
        }

        return encoded
    }

    fun decodeRedacted(
        bytes: ByteArray,
        maxBytes: Int = CrashBreadcrumbDefaults.MAX_PAYLOAD_BYTES,
    ): CrashBreadcrumb? {
        if (bytes.isEmpty() || bytes.size > maxBytes) return null
        return runCatching {
            val decoded = json.decodeFromString(CrashBreadcrumb.serializer(), bytes.toString(Charsets.UTF_8))
            decoded.redacted()
        }.getOrNull()
    }
}

/**
 * Pure-JVM store persisting a single bounded, double-redacted crash breadcrumb under [crashDir]
 * (`context.noBackupFilesDir/crash/` on Android). Never touches sibling auth storage.
 */
class CrashBreadcrumbStore(
    val crashDir: File,
    private val nowIsoUtc: () -> String = { PrivateCrashFileOps.formatIsoUtc(System.currentTimeMillis()) },
    private val maxPayloadBytes: Int = CrashBreadcrumbDefaults.MAX_PAYLOAD_BYTES,
    private val maxFrames: Int = CrashBreadcrumbDefaults.MAX_CALL_STACK_FRAMES,
    private val applyOwnerOnlyPermissions: (File, Boolean) -> Unit = PrivateCrashFileOps::applyOwnerOnlyPermissions,
) {
    val breadcrumbFile: File
        get() = File(crashDir, CrashBreadcrumbDefaults.BREADCRUMB_FILE_NAME)

    fun save(breadcrumb: CrashBreadcrumb): Boolean = runCatching {
        val encoded = CrashBreadcrumbCodec.encodeBounded(
            breadcrumb = breadcrumb,
            maxBytes = maxPayloadBytes,
            maxFrames = maxFrames,
        )
        PrivateCrashFileOps.writeAtomicPrivateBytes(
            dir = crashDir,
            target = breadcrumbFile,
            bytes = encoded,
            permissionApplier = applyOwnerOnlyPermissions,
        )
    }.getOrDefault(false)

    fun saveThrowable(
        throwable: Throwable,
        appVersion: String,
        buildNumber: String,
        osVersion: String,
        platform: String = "android",
        timestamp: String = nowIsoUtc(),
    ): Boolean = runCatching {
        val exceptionName = throwable.javaClass.name
        val baseMessage = throwable.message.orEmpty()
        val causeName = throwable.cause?.takeIf { it !== throwable }?.javaClass?.name
        val reason = if (causeName != null && baseMessage.isNotEmpty()) {
            "$baseMessage (caused by $causeName)"
        } else if (causeName != null) {
            "caused by $causeName"
        } else {
            baseMessage
        }
        val stackFrames = throwable.stackTrace.take(maxFrames.coerceAtLeast(0)).map { frame ->
            val file = frame.fileName ?: "Unknown"
            "${frame.className}.${frame.methodName}($file:${frame.lineNumber})"
        }
        val wasTruncated = throwable.stackTrace.size > stackFrames.size
        save(
            CrashBreadcrumb(
                schemaVersion = 1,
                timestamp = timestamp,
                appVersion = appVersion,
                buildNumber = buildNumber,
                platform = platform,
                osVersion = osVersion,
                exceptionName = exceptionName,
                reason = reason,
                callStackSymbols = stackFrames,
                truncated = wasTruncated,
            ),
        )
    }.getOrDefault(false)

    /**
     * Reads and re-redacts the persisted breadcrumb (defense-in-depth). Returns `null` if
     * missing, symlinked, oversized, or corrupt.
     */
    fun loadRedacted(): CrashBreadcrumb? = runCatching {
        val bytes = PrivateCrashFileOps.readBoundedRegularFile(breadcrumbFile, maxPayloadBytes)
            ?: return@runCatching null
        CrashBreadcrumbCodec.decodeRedacted(bytes, maxPayloadBytes)
    }.getOrNull()

    fun clear(): Boolean = runCatching {
        PrivateCrashFileOps.deleteRegularFile(breadcrumbFile)
    }.getOrDefault(false)
}
