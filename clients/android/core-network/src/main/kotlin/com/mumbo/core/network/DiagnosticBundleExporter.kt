package com.mumbo.core.network

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Constants for 1-click double-redacted diagnostic bundle export (`schema_version = 1`).
 */
object DiagnosticBundleDefaults {
    const val SCHEMA_VERSION: Int = 1
    const val DEFAULT_FILE_NAME: String = "mumbo-diagnostics-redacted.json"
    const val MAX_BUNDLE_BYTES: Int = 64 * 1024
    const val MAX_LOG_ENTRIES: Int = 100
}

@Serializable
data class DiagnosticBundleMetadata(
    val platform: String = "android",
    @SerialName("app_version")
    val appVersion: String,
    @SerialName("build_number")
    val buildNumber: String,
    @SerialName("os_version")
    val osVersion: String,
    @SerialName("exported_at")
    val exportedAt: String,
    @SerialName("safe_mode_active")
    val safeModeActive: Boolean,
    @SerialName("crash_loop_count")
    val crashLoopCount: Int,
    @SerialName("update_channel")
    val updateChannel: String,
    @SerialName("last_update_check_at")
    val lastUpdateCheckAt: String? = null,
    @SerialName("update_state_summary")
    val updateStateSummary: String,
    @SerialName("entry_count")
    val entryCount: Int,
    @SerialName("has_crash_breadcrumb")
    val hasCrashBreadcrumb: Boolean,
)

@Serializable
data class DiagnosticLogEntry(
    val timestamp: String,
    val level: String,
    val category: String,
    val message: String,
)

@Serializable
data class DiagnosticBundle(
    @SerialName("schema_version")
    val schemaVersion: Int = DiagnosticBundleDefaults.SCHEMA_VERSION,
    val metadata: DiagnosticBundleMetadata,
    @SerialName("crash_breadcrumb")
    val crashBreadcrumb: CrashBreadcrumb? = null,
    val entries: List<DiagnosticLogEntry> = emptyList(),
)

/**
 * Pure-JVM diagnostic bundle builder aligned with Apple's `MumboDiagnosticsExporter` schema
 * (`docs/ui-reference/reliability-and-ota-diagnostics/README.md` §5).
 *
 * Every text field is double-redacted through [DiagnosticsRedactor] before JSON encoding.
 */
object DiagnosticBundleExporter {
    private val prettyJson = Json {
        prettyPrint = true
        encodeDefaults = true
        explicitNulls = true
    }

    fun makeRedactedBundle(
        appVersion: String,
        buildNumber: String,
        osVersion: String,
        safeModeActive: Boolean,
        crashLoopCount: Int,
        updateChannel: String,
        lastUpdateCheckAtMs: Long?,
        updateStateSummary: String,
        crashBreadcrumb: CrashBreadcrumb? = null,
        entries: List<DiagnosticLogEntry> = emptyList(),
        exportedAtMs: Long = System.currentTimeMillis(),
        platform: String = "android",
    ): DiagnosticBundle {
        val safeBreadcrumb = crashBreadcrumb?.redacted()
        val safeEntries = entries
            .takeLast(DiagnosticBundleDefaults.MAX_LOG_ENTRIES)
            .map { entry ->
                DiagnosticLogEntry(
                    timestamp = DiagnosticsRedactor.doubleRedact(entry.timestamp),
                    level = DiagnosticsRedactor.doubleRedact(entry.level),
                    category = DiagnosticsRedactor.doubleRedact(entry.category),
                    message = DiagnosticsRedactor.doubleRedact(entry.message),
                )
            }

        val lastCheckIso = lastUpdateCheckAtMs
            ?.takeIf { it > 0L }
            ?.let(PrivateCrashFileOps::formatIsoUtc)

        val metadata = DiagnosticBundleMetadata(
            platform = DiagnosticsRedactor.doubleRedact(platform),
            appVersion = DiagnosticsRedactor.doubleRedact(appVersion),
            buildNumber = DiagnosticsRedactor.doubleRedact(buildNumber),
            osVersion = DiagnosticsRedactor.doubleRedact(osVersion),
            exportedAt = PrivateCrashFileOps.formatIsoUtc(exportedAtMs),
            safeModeActive = safeModeActive,
            crashLoopCount = crashLoopCount.coerceAtLeast(0),
            updateChannel = DiagnosticsRedactor.doubleRedact(updateChannel),
            lastUpdateCheckAt = lastCheckIso?.let(DiagnosticsRedactor::doubleRedact),
            updateStateSummary = DiagnosticsRedactor.doubleRedact(updateStateSummary),
            entryCount = safeEntries.size,
            hasCrashBreadcrumb = safeBreadcrumb != null,
        )

        return DiagnosticBundle(
            schemaVersion = DiagnosticBundleDefaults.SCHEMA_VERSION,
            metadata = metadata,
            crashBreadcrumb = safeBreadcrumb,
            entries = safeEntries,
        )
    }

    fun exportBundleJson(
        appVersion: String,
        buildNumber: String,
        osVersion: String,
        safeModeActive: Boolean,
        crashLoopCount: Int,
        updateChannel: String,
        lastUpdateCheckAtMs: Long?,
        updateStateSummary: String,
        crashBreadcrumb: CrashBreadcrumb? = null,
        entries: List<DiagnosticLogEntry> = emptyList(),
        exportedAtMs: Long = System.currentTimeMillis(),
        platform: String = "android",
        maxBytes: Int = DiagnosticBundleDefaults.MAX_BUNDLE_BYTES,
    ): String {
        val baseBundle = makeRedactedBundle(
            appVersion = appVersion,
            buildNumber = buildNumber,
            osVersion = osVersion,
            safeModeActive = safeModeActive,
            crashLoopCount = crashLoopCount,
            updateChannel = updateChannel,
            lastUpdateCheckAtMs = lastUpdateCheckAtMs,
            updateStateSummary = updateStateSummary,
            crashBreadcrumb = crashBreadcrumb,
            entries = entries,
            exportedAtMs = exportedAtMs,
            platform = platform,
        )

        val mutableEntries = baseBundle.entries.toMutableList()
        var current = baseBundle
        var encoded = prettyJson.encodeToString(DiagnosticBundle.serializer(), current)
        while (encoded.toByteArray(Charsets.UTF_8).size > maxBytes && mutableEntries.isNotEmpty()) {
            mutableEntries.removeAt(0)
            current = current.copy(
                metadata = current.metadata.copy(entryCount = mutableEntries.size),
                entries = mutableEntries.toList(),
            )
            encoded = prettyJson.encodeToString(DiagnosticBundle.serializer(), current)
        }

        if (encoded.toByteArray(Charsets.UTF_8).size > maxBytes && current.crashBreadcrumb != null) {
            val tightBytes = CrashBreadcrumbCodec.encodeBounded(
                breadcrumb = current.crashBreadcrumb,
                maxBytes = CrashBreadcrumbDefaults.MAX_PAYLOAD_BYTES,
            )
            val tightCrumb = CrashBreadcrumbCodec.decodeRedacted(tightBytes)
            current = current.copy(
                metadata = current.metadata.copy(hasCrashBreadcrumb = tightCrumb != null),
                crashBreadcrumb = tightCrumb,
            )
            encoded = prettyJson.encodeToString(DiagnosticBundle.serializer(), current)
        }

        return encoded
    }
}
