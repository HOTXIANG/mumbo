package com.mumbo.core.network

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.io.BufferedInputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.net.URI
import java.security.MessageDigest
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Canonical constants for Mumbo in-app updates (`ADR 0007`, `protocol/update-manifest.schema.json`).
 */
object AppUpdateDefaults {
    const val STABLE_MANIFEST_URL =
        "https://github.com/mumbo-org/mumbo/releases/latest/download/update-manifest.json"
    const val PREVIEW_MANIFEST_URL =
        "https://github.com/mumbo-org/mumbo/releases/download/preview/update-manifest.json"

    const val SCHEMA_VERSION = 1
    const val MAX_ARTIFACT_SIZE_BYTES = 1_073_741_824L // 1 GiB
    const val MAX_MANIFEST_SIZE_BYTES = 1_048_576L // 1 MiB
    const val MAX_ARTIFACT_COUNT = 32
    const val MAX_MIRROR_URL_COUNT = 16
    const val MAX_RELEASE_NOTES_LENGTH = 16_384
    const val MAX_REDIRECT_HOPS = 5
    const val DEFAULT_AUTO_CHECK_INTERVAL_MS = 14_400_000L // 4h
    const val UPDATES_CACHE_SUBDIR = "updates"
}

@Serializable
enum class UpdateChannel(
    val wireValue: String,
    val displayName: String,
    val defaultManifestUrl: String,
) {
    @SerialName("stable")
    STABLE("stable", "Stable", AppUpdateDefaults.STABLE_MANIFEST_URL),

    @SerialName("preview")
    PREVIEW("preview", "Preview", AppUpdateDefaults.PREVIEW_MANIFEST_URL),
    ;

    companion object {
        fun fromWireValue(value: String): UpdateChannel? =
            entries.firstOrNull { it.wireValue == value }
    }
}

@Serializable
enum class UpdatePlatform(val wireValue: String) {
    @SerialName("macos")
    MACOS("macos"),

    @SerialName("ios")
    IOS("ios"),

    @SerialName("windows")
    WINDOWS("windows"),

    @SerialName("linux")
    LINUX("linux"),

    @SerialName("android")
    ANDROID("android"),

    @SerialName("web")
    WEB("web"),
    ;

    companion object {
        fun fromWireValue(value: String): UpdatePlatform? =
            entries.firstOrNull { it.wireValue == value }
    }
}

@Serializable
enum class UpdateArch(val wireValue: String) {
    @SerialName("universal")
    UNIVERSAL("universal"),

    @SerialName("arm64")
    ARM64("arm64"),

    @SerialName("x64")
    X64("x64"),

    @SerialName("noarch")
    NOARCH("noarch"),
    ;

    companion object {
        fun fromWireValue(value: String): UpdateArch? =
            entries.firstOrNull { it.wireValue == value }

        fun fromAndroidAbi(abi: String?): UpdateArch? = when (abi?.trim()?.lowercase(Locale.US)) {
            "arm64-v8a", "arm64", "aarch64" -> ARM64
            "x86_64", "amd64", "x64" -> X64
            "universal" -> UNIVERSAL
            "noarch" -> NOARCH
            else -> null
        }
    }
}

@Serializable
enum class UpdateArtifactFormat(val wireValue: String) {
    @SerialName("dmg")
    DMG("dmg"),

    @SerialName("zip")
    ZIP("zip"),

    @SerialName("tar_gz")
    TAR_GZ("tar_gz"),

    @SerialName("apk")
    APK("apk"),

    @SerialName("app_store_link")
    APP_STORE_LINK("app_store_link"),

    @SerialName("release_link")
    RELEASE_LINK("release_link"),

    @SerialName("web_bundle")
    WEB_BUNDLE("web_bundle"),
    ;

    companion object {
        fun fromWireValue(value: String): UpdateArtifactFormat? =
            entries.firstOrNull { it.wireValue == value }
    }
}

@Serializable
enum class UpdateInstallMode(val wireValue: String) {
    @SerialName("in_app_replace")
    IN_APP_REPLACE("in_app_replace"),

    @SerialName("apk_package_installer")
    APK_PACKAGE_INSTALLER("apk_package_installer"),

    @SerialName("external_release_link")
    EXTERNAL_RELEASE_LINK("external_release_link"),

    @SerialName("web_reload")
    WEB_RELOAD("web_reload"),
    ;

    companion object {
        fun fromWireValue(value: String): UpdateInstallMode? =
            entries.firstOrNull { it.wireValue == value }
    }
}

@Serializable
data class UpdateArtifact(
    val platform: UpdatePlatform,
    val arch: UpdateArch,
    val format: UpdateArtifactFormat,
    @SerialName("install_mode")
    val installMode: UpdateInstallMode,
    val url: String,
    @SerialName("mirror_urls")
    val mirrorUrls: List<String> = emptyList(),
    val filename: String? = null,
    val sha256: String? = null,
    @SerialName("size_bytes")
    val sizeBytes: Long? = null,
    @SerialName("min_os_version")
    val minOsVersion: String? = null,
)

@Serializable
data class UpdateManifest(
    @SerialName("schema_version")
    val schemaVersion: Int,
    val channel: UpdateChannel,
    val version: String,
    val tag: String,
    @SerialName("generated_at")
    val generatedAt: String,
    @SerialName("min_supported_version")
    val minSupportedVersion: String? = null,
    @SerialName("release_notes_url")
    val releaseNotesUrl: String? = null,
    @SerialName("release_notes_markdown")
    val releaseNotesMarkdown: String? = null,
    val artifacts: List<UpdateArtifact>,
)

sealed class UpdateCheckResult {
    data class UpToDate(
        val currentVersion: String,
        val latestVersion: String?,
        val channel: UpdateChannel,
        val checkedAtMs: Long,
    ) : UpdateCheckResult()

    data class UpdateAvailable(
        val manifest: UpdateManifest,
        val artifact: UpdateArtifact,
        val currentVersion: String,
        val isMandatory: Boolean,
        val checkedAtMs: Long,
    ) : UpdateCheckResult()

    data class NoCompatibleArtifact(
        val manifest: UpdateManifest,
        val currentVersion: String,
        val checkedAtMs: Long,
    ) : UpdateCheckResult()
}

sealed class UpdateDownloadState {
    data object Idle : UpdateDownloadState()

    data class Downloading(
        val bytesReceived: Long,
        val totalBytes: Long,
        val progress: Float,
    ) : UpdateDownloadState()

    data class Verifying(
        val sha256Prefix: String?,
    ) : UpdateDownloadState()

    data class Verified(
        val file: File,
        val sha256: String,
        val sizeBytes: Long,
    ) : UpdateDownloadState()

    data object Cancelled : UpdateDownloadState()

    data class Failed(
        val message: String,
        val retryable: Boolean = true,
    ) : UpdateDownloadState()
}

sealed class AppUpdateException(message: String, cause: Throwable? = null) :
    RuntimeException(message, cause) {

    class InvalidUrl(reason: String) : AppUpdateException(reason)

    class InvalidManifest(reason: String, cause: Throwable? = null) :
        AppUpdateException(reason, cause)

    class InvalidArtifact(reason: String) : AppUpdateException(reason)

    class ChecksumMismatch(expected: String, actual: String) :
        AppUpdateException("SHA-256 verification failed (expected ${expected.take(12)}…, got ${actual.take(12)}…).")

    class SizeMismatch(expected: Long, actual: Long) :
        AppUpdateException("Downloaded size mismatch (expected $expected bytes, got $actual bytes).")

    class HttpError(val statusCode: Int, urlRedacted: String) :
        AppUpdateException("Update request failed (HTTP $statusCode) for $urlRedacted.")

    class RedirectBlocked(reason: String) : AppUpdateException(reason)

    class DownloadFailed(reason: String, cause: Throwable? = null) :
        AppUpdateException(reason, cause)
}

/**
 * Strict SemVer 2.0.0 parser and §11 precedence comparator without leading `v` or leading zeroes.
 */
data class SemanticVersion(
    val major: Int,
    val minor: Int,
    val patch: Int,
    val prerelease: List<String> = emptyList(),
    val buildMetadata: List<String> = emptyList(),
) : Comparable<SemanticVersion> {

    override fun toString(): String = buildString {
        append(major).append('.').append(minor).append('.').append(patch)
        if (prerelease.isNotEmpty()) {
            append('-').append(prerelease.joinToString("."))
        }
        if (buildMetadata.isNotEmpty()) {
            append('+').append(buildMetadata.joinToString("."))
        }
    }

    /**
     * SemVer 2.0.0 §10: build metadata MUST be ignored when determining version precedence or equality.
     */
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is SemanticVersion) return false
        return major == other.major &&
            minor == other.minor &&
            patch == other.patch &&
            prerelease == other.prerelease
    }

    override fun hashCode(): Int {
        var result = major
        result = 31 * result + minor
        result = 31 * result + patch
        result = 31 * result + prerelease.hashCode()
        return result
    }

    /**
     * SemVer 2.0.0 §11 precedence comparison.
     */
    override fun compareTo(other: SemanticVersion): Int {
        major.compareTo(other.major).takeIf { it != 0 }?.let { return it }
        minor.compareTo(other.minor).takeIf { it != 0 }?.let { return it }
        patch.compareTo(other.patch).takeIf { it != 0 }?.let { return it }

        val lhsEmpty = prerelease.isEmpty()
        val rhsEmpty = other.prerelease.isEmpty()
        if (lhsEmpty && rhsEmpty) return 0
        if (lhsEmpty) return 1 // release > prerelease
        if (rhsEmpty) return -1 // prerelease < release

        val count = minOf(prerelease.size, other.prerelease.size)
        for (i in 0 until count) {
            val a = prerelease[i]
            val b = other.prerelease[i]
            if (a == b) continue
            val aNum = isAllAsciiDigits(a)
            val bNum = isAllAsciiDigits(b)
            return when {
                aNum && bNum -> {
                    if (a.length != b.length) a.length.compareTo(b.length) else a.compareTo(b)
                }
                aNum -> -1 // numeric < non-numeric
                bNum -> 1
                else -> a.compareTo(b)
            }
        }
        return prerelease.size.compareTo(other.prerelease.size)
    }

    companion object {
        private val IDENTIFIER_REGEX = Regex("^[0-9A-Za-z-]+$")

        fun parseOrNull(raw: String): SemanticVersion? {
            if (raw.length < 5 || raw.length > 64) return null
            if (raw.startsWith('v') || raw.startsWith('V')) return null
            if (raw.any { it.code > 127 || it.isWhitespace() || it.code < 32 || it.code == 127 }) {
                return null
            }

            val plusParts = raw.split('+')
            if (plusParts.size > 2) return null

            val buildIds = if (plusParts.size == 2) {
                val buildStr = plusParts[1]
                if (buildStr.isEmpty()) return null
                val ids = buildStr.split('.')
                if (ids.any { it.isEmpty() || !IDENTIFIER_REGEX.matches(it) }) return null
                ids
            } else {
                emptyList()
            }

            val hyphenIndex = plusParts[0].indexOf('-')
            val coreStr = if (hyphenIndex >= 0) plusParts[0].substring(0, hyphenIndex) else plusParts[0]
            val coreParts = coreStr.split('.')
            if (coreParts.size != 3) return null

            val major = parseStrictNonNegativeInt(coreParts[0]) ?: return null
            val minor = parseStrictNonNegativeInt(coreParts[1]) ?: return null
            val patch = parseStrictNonNegativeInt(coreParts[2]) ?: return null

            val preIds = if (hyphenIndex >= 0) {
                val preStr = plusParts[0].substring(hyphenIndex + 1)
                if (preStr.isEmpty()) return null
                val ids = preStr.split('.')
                for (id in ids) {
                    if (id.isEmpty() || !IDENTIFIER_REGEX.matches(id)) return null
                    if (isAllAsciiDigits(id) && id.length > 1 && id.startsWith('0')) return null
                }
                ids
            } else {
                emptyList()
            }

            return SemanticVersion(
                major = major,
                minor = minor,
                patch = patch,
                prerelease = preIds,
                buildMetadata = buildIds,
            )
        }

        fun isValid(raw: String): Boolean = parseOrNull(raw) != null

        private fun isAllAsciiDigits(value: String): Boolean =
            value.isNotEmpty() && value.all { it in '0'..'9' }

        private fun parseStrictNonNegativeInt(token: String): Int? {
            if (!isAllAsciiDigits(token)) return null
            if (token.length > 1 && token.startsWith('0')) return null
            return token.toIntOrNull()
        }
    }
}

/**
 * Strict validator for `protocol/update-manifest.schema.json` v1 and safe update URLs/filenames.
 */
object AppUpdateManifestValidator {
    private val ROOT_KEYS = setOf(
        "schema_version",
        "channel",
        "version",
        "tag",
        "generated_at",
        "min_supported_version",
        "release_notes_url",
        "release_notes_markdown",
        "artifacts",
    )

    private val ARTIFACT_KEYS = setOf(
        "platform",
        "arch",
        "format",
        "install_mode",
        "url",
        "mirror_urls",
        "filename",
        "sha256",
        "size_bytes",
        "min_os_version",
    )

    private val RELEASE_TAG_REGEX = Regex("^[^\\s\\x00-\\x1f\\x7f]{1,64}$")
    private val HTTPS_URL_REGEX = Regex(
        "^https://[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*(?::[0-9]{1,5})?(?:[/?#][^\\s]*)?$",
    )
    private val SAFE_FILENAME_REGEX = Regex("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
    private val SHA256_HEX_REGEX = Regex("^[0-9a-f]{64}$")
    private val RFC3339_REGEX = Regex(
        "^(\\d{4})-(\\d{2})-(\\d{2})T(\\d{2}):(\\d{2}):(\\d{2})(?:\\.\\d{1,9})?(Z|[+-]\\d{2}:\\d{2})$",
    )
    private val URL_IN_ERROR_REGEX = Regex("https?://[^\\s)]+")
    private val HEX_CHARS = charArrayOf(
        '0', '1', '2', '3', '4', '5', '6', '7',
        '8', '9', 'a', 'b', 'c', 'd', 'e', 'f',
    )

    /**
     * Enforces lowercase `https://`, length `10..2048`, valid host labels, optional port `1..65535`,
     * no embedded userinfo (`@` in authority), and no whitespace or control characters.
     */
    fun isValidHttpsUrl(raw: String): Boolean {
        if (raw.length < 10 || raw.length > 2048) return false
        if (!raw.startsWith("https://")) return false
        if (raw.any { it.isWhitespace() || it.code < 32 || it.code == 127 }) return false
        if (!HTTPS_URL_REGEX.matches(raw)) return false

        val afterScheme = raw.substring("https://".length)
        val authorityEnd = afterScheme.indexOfAny(charArrayOf('/', '?', '#'))
        val authority = if (authorityEnd >= 0) afterScheme.substring(0, authorityEnd) else afterScheme
        if (authority.isEmpty() || authority.contains('@')) return false

        val colonIdx = authority.lastIndexOf(':')
        if (colonIdx >= 0) {
            val portStr = authority.substring(colonIdx + 1)
            val port = portStr.toIntOrNull() ?: return false
            if (port !in 1..65535) return false
        }

        val parsed = runCatching { URI(raw) }.getOrNull() ?: return false
        if (parsed.scheme != "https") return false
        if (parsed.rawUserInfo != null || parsed.userInfo != null) return false
        return !parsed.host.isNullOrEmpty()
    }

    fun isValidSha256Hex(raw: String): Boolean =
        raw.length == 64 && SHA256_HEX_REGEX.matches(raw)

    fun isSafeFilename(raw: String): Boolean {
        if (raw.isEmpty() || raw.length > 128) return false
        if (raw.contains('/') || raw.contains('\\') || raw.contains("..")) return false
        return SAFE_FILENAME_REGEX.matches(raw)
    }

    fun isSafeApkFilename(raw: String): Boolean =
        isSafeFilename(raw) && raw.endsWith(".apk")

    fun isValidRfc3339DateTime(raw: String): Boolean {
        val match = RFC3339_REGEX.matchEntire(raw) ?: return false
        val year = match.groupValues[1].toIntOrNull() ?: return false
        val month = match.groupValues[2].toIntOrNull() ?: return false
        val day = match.groupValues[3].toIntOrNull() ?: return false
        val hour = match.groupValues[4].toIntOrNull() ?: return false
        val minute = match.groupValues[5].toIntOrNull() ?: return false
        val second = match.groupValues[6].toIntOrNull() ?: return false
        val offset = match.groupValues[7]

        if (month !in 1..12 || day !in 1..31) return false
        if (hour !in 0..23 || minute !in 0..59 || second !in 0..59) return false

        if (offset != "Z") {
            val offHour = offset.substring(1, 3).toIntOrNull() ?: return false
            val offMin = offset.substring(4, 6).toIntOrNull() ?: return false
            if (offHour !in 0..23 || offMin !in 0..59) return false
        }

        val cal = Calendar.getInstance(TimeZone.getTimeZone("UTC")).apply {
            isLenient = false
            clear()
            set(Calendar.YEAR, year)
            set(Calendar.MONTH, month - 1)
            set(Calendar.DAY_OF_MONTH, day)
            set(Calendar.HOUR_OF_DAY, hour)
            set(Calendar.MINUTE, minute)
            set(Calendar.SECOND, second)
        }
        return runCatching {
            cal.timeInMillis
            cal.get(Calendar.YEAR) == year &&
                cal.get(Calendar.MONTH) == month - 1 &&
                cal.get(Calendar.DAY_OF_MONTH) == day
        }.getOrDefault(false)
    }

    /**
     * Strips query strings, fragments, and embedded userinfo from a URL before showing in UI errors.
     */
    fun redactUrlForError(raw: String): String {
        val trimmed = raw.trim()
        val parsed = runCatching { URI(trimmed) }.getOrNull()
        if (parsed != null && !parsed.scheme.isNullOrBlank() && !parsed.host.isNullOrBlank()) {
            val portPart = if (parsed.port > 0) ":${parsed.port}" else ""
            val pathPart = parsed.rawPath.orEmpty()
            return "${parsed.scheme}://${parsed.host}$portPart$pathPart"
        }
        return trimmed
            .substringBefore('?')
            .substringBefore('#')
            .replace(Regex("^(https?://)[^/@\\s]+@"), "$1")
    }

    /**
     * Redacts any URLs embedded inside arbitrary error messages so tokens/credentials never leak.
     */
    fun redactErrorMessage(raw: String): String =
        URL_IN_ERROR_REGEX.replace(raw) { match -> redactUrlForError(match.value) }

    fun bytesToLowerHex(bytes: ByteArray): String {
        val out = CharArray(bytes.size * 2)
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xFF
            out[i * 2] = HEX_CHARS[v ushr 4]
            out[i * 2 + 1] = HEX_CHARS[v and 0x0F]
        }
        return String(out)
    }

    fun shortSha256(sha256: String?): String? {
        val clean = sha256?.trim() ?: return null
        if (!isValidSha256Hex(clean)) return null
        return "${clean.take(12)}…"
    }

    /**
     * Resolves the manifest URL for a channel or validated custom HTTPS manifest/mirror URL.
     * Mirrors Apple's `AppUpdateService.resolveManifestURL` behavior.
     */
    fun resolveManifestUrl(channel: UpdateChannel, customManifestUrl: String?): String {
        val raw = customManifestUrl?.trim().orEmpty()
        if (raw.isEmpty()) {
            return channel.defaultManifestUrl
        }
        if (!isValidHttpsUrl(raw)) {
            throw AppUpdateException.InvalidUrl(
                "Custom manifest/mirror URL must use HTTPS without userinfo or whitespace.",
            )
        }
        val parsed = runCatching { URI(raw) }.getOrNull()
            ?: throw AppUpdateException.InvalidUrl("Custom manifest/mirror URL is invalid.")
        val lowerPath = parsed.rawPath.orEmpty().lowercase(Locale.US)
        val candidate = if (lowerPath.endsWith(".json")) {
            raw
        } else {
            if (parsed.rawQuery != null || parsed.rawFragment != null) {
                throw AppUpdateException.InvalidUrl(
                    "Custom mirror base URL must not contain query parameters or fragments.",
                )
            }
            val normalized = if (raw.endsWith('/')) raw else "$raw/"
            "${normalized}update-manifest.json"
        }
        if (!isValidHttpsUrl(candidate)) {
            throw AppUpdateException.InvalidUrl("Resolved manifest URL is invalid.")
        }
        return candidate
    }

    /**
     * Parses and strictly validates an `update-manifest.json` v1 payload against every invariant
     * in `protocol/update-manifest.schema.json`.
     */
    fun parseAndValidate(rawJson: String): UpdateManifest {
        if (rawJson.length > AppUpdateDefaults.MAX_MANIFEST_SIZE_BYTES) {
            throw AppUpdateException.InvalidManifest("Manifest exceeds 1 MiB size limit.")
        }
        val rootElement = try {
            strictJson.parseToJsonElement(rawJson)
        } catch (err: Exception) {
            throw AppUpdateException.InvalidManifest(
                "Malformed manifest JSON: ${redactErrorMessage(err.message ?: "parse error")}",
                err,
            )
        }
        val root = rootElement as? JsonObject
            ?: throw AppUpdateException.InvalidManifest("Manifest root must be a JSON object.")

        rejectUnknownKeys(root, ROOT_KEYS, "/")

        val schemaVersion = requireStrictInt(root, "schema_version", "/schema_version")
        if (schemaVersion != AppUpdateDefaults.SCHEMA_VERSION) {
            throw AppUpdateException.InvalidManifest(
                "Unsupported schema_version: $schemaVersion (expected ${AppUpdateDefaults.SCHEMA_VERSION}).",
            )
        }

        val channelRaw = requireStrictString(root, "channel", "/channel")
        val channel = UpdateChannel.fromWireValue(channelRaw)
            ?: throw AppUpdateException.InvalidManifest("Unknown channel: '$channelRaw'.")

        val version = requireStrictString(root, "version", "/version")
        if (!SemanticVersion.isValid(version)) {
            throw AppUpdateException.InvalidManifest("Invalid SemVer 2.0.0 version: '$version'.")
        }

        val tag = requireStrictString(root, "tag", "/tag")
        if (!RELEASE_TAG_REGEX.matches(tag)) {
            throw AppUpdateException.InvalidManifest("Invalid release tag.")
        }

        val generatedAt = requireStrictString(root, "generated_at", "/generated_at")
        if (!isValidRfc3339DateTime(generatedAt)) {
            throw AppUpdateException.InvalidManifest("Invalid RFC 3339 generated_at timestamp.")
        }

        val minSupportedVersion = optionalStrictString(root, "min_supported_version", "/min_supported_version")
        if (minSupportedVersion != null && !SemanticVersion.isValid(minSupportedVersion)) {
            throw AppUpdateException.InvalidManifest(
                "Invalid SemVer 2.0.0 min_supported_version: '$minSupportedVersion'.",
            )
        }

        val releaseNotesUrl = optionalStrictString(root, "release_notes_url", "/release_notes_url")
        if (releaseNotesUrl != null && !isValidHttpsUrl(releaseNotesUrl)) {
            throw AppUpdateException.InvalidManifest("release_notes_url must be a valid HTTPS URL without userinfo.")
        }

        val releaseNotesMarkdown = optionalStrictString(root, "release_notes_markdown", "/release_notes_markdown")
        if (releaseNotesMarkdown != null && releaseNotesMarkdown.length > AppUpdateDefaults.MAX_RELEASE_NOTES_LENGTH) {
            throw AppUpdateException.InvalidManifest(
                "release_notes_markdown exceeds ${AppUpdateDefaults.MAX_RELEASE_NOTES_LENGTH} characters.",
            )
        }

        val artifactsElement = root["artifacts"]
            ?: throw AppUpdateException.InvalidManifest("Missing required field /artifacts.")
        val artifactsArray = artifactsElement as? JsonArray
            ?: throw AppUpdateException.InvalidManifest("/artifacts must be a JSON array.")
        if (artifactsArray.isEmpty() || artifactsArray.size > AppUpdateDefaults.MAX_ARTIFACT_COUNT) {
            throw AppUpdateException.InvalidManifest(
                "/artifacts must contain between 1 and ${AppUpdateDefaults.MAX_ARTIFACT_COUNT} entries.",
            )
        }

        val seenTuples = HashSet<Triple<UpdatePlatform, UpdateArch, UpdateArtifactFormat>>()
        val artifacts = artifactsArray.mapIndexed { idx, entryElement ->
            val artifact = parseAndValidateArtifact(entryElement, idx)
            val tuple = Triple(artifact.platform, artifact.arch, artifact.format)
            if (!seenTuples.add(tuple)) {
                throw AppUpdateException.InvalidManifest(
                    "Duplicate artifact tuple (${artifact.platform.wireValue}, ${artifact.arch.wireValue}, ${artifact.format.wireValue}) at /artifacts/$idx.",
                )
            }
            artifact
        }

        return UpdateManifest(
            schemaVersion = schemaVersion,
            channel = channel,
            version = version,
            tag = tag,
            generatedAt = generatedAt,
            minSupportedVersion = minSupportedVersion,
            releaseNotesUrl = releaseNotesUrl,
            releaseNotesMarkdown = releaseNotesMarkdown,
            artifacts = artifacts,
        )
    }

    private fun parseAndValidateArtifact(element: JsonElement, index: Int): UpdateArtifact {
        val basePath = "/artifacts/$index"
        val obj = element as? JsonObject
            ?: throw AppUpdateException.InvalidManifest("$basePath must be a JSON object.")

        rejectUnknownKeys(obj, ARTIFACT_KEYS, basePath)

        val platformRaw = requireStrictString(obj, "platform", "$basePath/platform")
        val platform = UpdatePlatform.fromWireValue(platformRaw)
            ?: throw AppUpdateException.InvalidManifest("Unknown platform '$platformRaw' at $basePath/platform.")

        val archRaw = requireStrictString(obj, "arch", "$basePath/arch")
        val arch = UpdateArch.fromWireValue(archRaw)
            ?: throw AppUpdateException.InvalidManifest("Unknown arch '$archRaw' at $basePath/arch.")

        val formatRaw = requireStrictString(obj, "format", "$basePath/format")
        val format = UpdateArtifactFormat.fromWireValue(formatRaw)
            ?: throw AppUpdateException.InvalidManifest("Unknown format '$formatRaw' at $basePath/format.")

        val installModeRaw = requireStrictString(obj, "install_mode", "$basePath/install_mode")
        val installMode = UpdateInstallMode.fromWireValue(installModeRaw)
            ?: throw AppUpdateException.InvalidManifest(
                "Unknown install_mode '$installModeRaw' at $basePath/install_mode.",
            )

        val url = requireStrictString(obj, "url", "$basePath/url")
        if (!isValidHttpsUrl(url)) {
            throw AppUpdateException.InvalidManifest("Artifact URL at $basePath/url must be HTTPS without userinfo.")
        }

        val mirrorUrls = if (obj.containsKey("mirror_urls")) {
            val mirrorsEl = obj["mirror_urls"]
            val mirrorsArr = mirrorsEl as? JsonArray
                ?: throw AppUpdateException.InvalidManifest("$basePath/mirror_urls must be a JSON array.")
            if (mirrorsArr.size > AppUpdateDefaults.MAX_MIRROR_URL_COUNT) {
                throw AppUpdateException.InvalidManifest(
                    "$basePath/mirror_urls exceeds ${AppUpdateDefaults.MAX_MIRROR_URL_COUNT} entries.",
                )
            }
            val seenMirrors = HashSet<String>()
            mirrorsArr.mapIndexed { mIdx, mirrorEl ->
                val prim = mirrorEl as? JsonPrimitive
                if (prim == null || !prim.isString) {
                    throw AppUpdateException.InvalidManifest("$basePath/mirror_urls/$mIdx must be a string.")
                }
                val mirrorUrl = prim.content
                if (!isValidHttpsUrl(mirrorUrl)) {
                    throw AppUpdateException.InvalidManifest(
                        "Mirror URL at $basePath/mirror_urls/$mIdx must be HTTPS without userinfo.",
                    )
                }
                if (!seenMirrors.add(mirrorUrl)) {
                    throw AppUpdateException.InvalidManifest(
                        "Duplicate mirror URL at $basePath/mirror_urls/$mIdx.",
                    )
                }
                mirrorUrl
            }
        } else {
            emptyList()
        }

        val minOsVersion = optionalStrictString(obj, "min_os_version", "$basePath/min_os_version")
        if (minOsVersion != null && (minOsVersion.isEmpty() || minOsVersion.length > 32)) {
            throw AppUpdateException.InvalidManifest("$basePath/min_os_version must be 1..32 characters.")
        }

        val filename: String?
        val sha256: String?
        val sizeBytes: Long?

        if (installMode == UpdateInstallMode.EXTERNAL_RELEASE_LINK) {
            if (obj.containsKey("filename")) {
                throw AppUpdateException.InvalidManifest(
                    "$basePath/filename must be omitted for external_release_link.",
                )
            }
            if (obj.containsKey("sha256")) {
                throw AppUpdateException.InvalidManifest(
                    "$basePath/sha256 must be omitted for external_release_link.",
                )
            }
            if (obj.containsKey("size_bytes")) {
                throw AppUpdateException.InvalidManifest(
                    "$basePath/size_bytes must be omitted for external_release_link.",
                )
            }
            filename = null
            sha256 = null
            sizeBytes = null
        } else {
            val f = requireStrictString(obj, "filename", "$basePath/filename")
            if (!isSafeFilename(f)) {
                throw AppUpdateException.InvalidManifest(
                    "Unsafe filename at $basePath/filename.",
                )
            }
            val digest = requireStrictString(obj, "sha256", "$basePath/sha256")
            if (!isValidSha256Hex(digest)) {
                throw AppUpdateException.InvalidManifest(
                    "Invalid SHA-256 digest at $basePath/sha256 (must be 64 lowercase hex chars).",
                )
            }
            val size = requireStrictLong(obj, "size_bytes", "$basePath/size_bytes")
            if (size < 1L || size > AppUpdateDefaults.MAX_ARTIFACT_SIZE_BYTES) {
                throw AppUpdateException.InvalidManifest(
                    "size_bytes at $basePath/size_bytes must be between 1 and ${AppUpdateDefaults.MAX_ARTIFACT_SIZE_BYTES}.",
                )
            }
            filename = f
            sha256 = digest
            sizeBytes = size
        }

        return UpdateArtifact(
            platform = platform,
            arch = arch,
            format = format,
            installMode = installMode,
            url = url,
            mirrorUrls = mirrorUrls,
            filename = filename,
            sha256 = sha256,
            sizeBytes = sizeBytes,
            minOsVersion = minOsVersion,
        )
    }

    private fun rejectUnknownKeys(obj: JsonObject, allowed: Set<String>, path: String) {
        val unknown = obj.keys.firstOrNull { it !in allowed }
        if (unknown != null) {
            throw AppUpdateException.InvalidManifest("Unexpected property '$unknown' at $path.")
        }
    }

    private fun requireStrictString(obj: JsonObject, key: String, path: String): String {
        val element = obj[key]
            ?: throw AppUpdateException.InvalidManifest("Missing required field $path.")
        val prim = element as? JsonPrimitive
        if (prim == null || !prim.isString) {
            throw AppUpdateException.InvalidManifest("$path must be a string.")
        }
        return prim.content
    }

    private fun optionalStrictString(obj: JsonObject, key: String, path: String): String? {
        if (!obj.containsKey(key)) return null
        val element = obj[key]
        val prim = element as? JsonPrimitive
        if (prim == null || !prim.isString || element is JsonNull) {
            throw AppUpdateException.InvalidManifest("$path must be a string.")
        }
        return prim.content
    }

    private fun requireStrictInt(obj: JsonObject, key: String, path: String): Int {
        val longVal = requireStrictLong(obj, key, path)
        if (longVal < Int.MIN_VALUE || longVal > Int.MAX_VALUE) {
            throw AppUpdateException.InvalidManifest("$path is out of integer range.")
        }
        return longVal.toInt()
    }

    private fun requireStrictLong(obj: JsonObject, key: String, path: String): Long {
        val element = obj[key]
            ?: throw AppUpdateException.InvalidManifest("Missing required field $path.")
        val prim = element as? JsonPrimitive
        if (prim == null || prim.isString) {
            throw AppUpdateException.InvalidManifest("$path must be an integer.")
        }
        val content = prim.content
        if (content == "true" || content == "false" || content.contains('.') || content.contains('e', ignoreCase = true)) {
            throw AppUpdateException.InvalidManifest("$path must be an integer.")
        }
        return prim.longOrNull
            ?: throw AppUpdateException.InvalidManifest("$path must be an integer.")
    }

    private val strictJson = Json {
        ignoreUnknownKeys = false
        isLenient = false
        explicitNulls = true
    }
}

/**
 * Pure-JVM Android in-app update service (`ADR 0007`, zero Android SDK dependency).
 *
 * Enforces:
 * - HTTPS-only manifest, artifact, mirror, and redirect URLs (no userinfo, no `http://` downgrade).
 * - Strict `update-manifest.json` v1 validation.
 * - Streaming APK downloads bounded by `size_bytes` (`1..1_073_741_824`) with SHA-256 verification.
 * - Atomic delete-on-failure / delete-on-cancel staging inside `targetDir`.
 */
class AppUpdateService(
    httpClient: OkHttpClient = defaultHttpClient(),
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val nowMs: () -> Long = { System.currentTimeMillis() },
) {
    // Always enforce manual redirect validation so redirects can never downgrade HTTPS -> HTTP
    // or inject embedded userinfo.
    private val client: OkHttpClient = httpClient.newBuilder()
        .followRedirects(false)
        .followSslRedirects(false)
        .build()

    /**
     * Fetches and validates `update-manifest.json` from the configured channel or custom HTTPS URL.
     */
    suspend fun fetchManifest(
        channel: UpdateChannel = UpdateChannel.STABLE,
        customManifestUrl: String? = null,
    ): UpdateManifest = withContext(ioDispatcher) {
        val manifestUrl = AppUpdateManifestValidator.resolveManifestUrl(channel, customManifestUrl)
        executeWithValidatedRedirects(manifestUrl) { response ->
            if (!response.isSuccessful) {
                throw AppUpdateException.HttpError(
                    statusCode = response.code,
                    urlRedacted = AppUpdateManifestValidator.redactUrlForError(response.request.url.toString()),
                )
            }
            val body = response.body
                ?: throw AppUpdateException.InvalidManifest("Empty manifest response body.")
            val declaredLength = body.contentLength()
            if (declaredLength > AppUpdateDefaults.MAX_MANIFEST_SIZE_BYTES) {
                throw AppUpdateException.InvalidManifest("Manifest exceeds 1 MiB size limit.")
            }
            val rawBytes = readBoundedBytes(
                input = body.byteStream(),
                maxBytes = AppUpdateDefaults.MAX_MANIFEST_SIZE_BYTES,
                exceedMessage = "Manifest exceeds 1 MiB size limit.",
            )
            AppUpdateManifestValidator.parseAndValidate(rawBytes.toString(Charsets.UTF_8))
        }
    }

    /**
     * Checks whether a newer compatible Android APK update is available compared to [currentVersion].
     */
    suspend fun checkForUpdate(
        currentVersion: String,
        channel: UpdateChannel = UpdateChannel.STABLE,
        customManifestUrl: String? = null,
        preferredAbi: String? = "arm64-v8a",
    ): UpdateCheckResult {
        val manifest = fetchManifest(channel = channel, customManifestUrl = customManifestUrl)
        return evaluateManifest(
            manifest = manifest,
            currentVersion = currentVersion,
            preferredAbi = preferredAbi,
            checkedAtMs = nowMs(),
        )
    }

    /**
     * Pure evaluation of a validated [UpdateManifest] against [currentVersion] and [preferredAbi].
     */
    fun evaluateManifest(
        manifest: UpdateManifest,
        currentVersion: String,
        preferredAbi: String? = "arm64-v8a",
        checkedAtMs: Long = nowMs(),
    ): UpdateCheckResult {
        val current = SemanticVersion.parseOrNull(currentVersion)
            ?: throw AppUpdateException.InvalidManifest("Invalid current version '$currentVersion'.")
        val latest = SemanticVersion.parseOrNull(manifest.version)
            ?: throw AppUpdateException.InvalidManifest("Invalid manifest version '${manifest.version}'.")

        val isMandatory = manifest.minSupportedVersion?.let { minRaw ->
            val minVer = SemanticVersion.parseOrNull(minRaw) ?: return@let false
            current < minVer
        } ?: false

        if (latest <= current && !isMandatory) {
            return UpdateCheckResult.UpToDate(
                currentVersion = currentVersion,
                latestVersion = manifest.version,
                channel = manifest.channel,
                checkedAtMs = checkedAtMs,
            )
        }

        val artifact = selectAndroidArtifact(manifest, preferredAbi)
            ?: return UpdateCheckResult.NoCompatibleArtifact(
                manifest = manifest,
                currentVersion = currentVersion,
                checkedAtMs = checkedAtMs,
            )

        return UpdateCheckResult.UpdateAvailable(
            manifest = manifest,
            artifact = artifact,
            currentVersion = currentVersion,
            isMandatory = isMandatory,
            checkedAtMs = checkedAtMs,
        )
    }

    /**
     * Selects the best matching Android APK artifact (`platform == android`, `format == apk`,
     * `install_mode == apk_package_installer`, safe `.apk` filename).
     */
    fun selectAndroidArtifact(
        manifest: UpdateManifest,
        preferredAbi: String? = "arm64-v8a",
    ): UpdateArtifact? {
        val preferredArch = UpdateArch.fromAndroidAbi(preferredAbi)
        val candidates = manifest.artifacts.filter { artifact ->
            artifact.platform == UpdatePlatform.ANDROID &&
                artifact.format == UpdateArtifactFormat.APK &&
                artifact.installMode == UpdateInstallMode.APK_PACKAGE_INSTALLER &&
                artifact.filename != null &&
                AppUpdateManifestValidator.isSafeApkFilename(artifact.filename) &&
                artifact.sha256 != null &&
                AppUpdateManifestValidator.isValidSha256Hex(artifact.sha256) &&
                artifact.sizeBytes != null &&
                artifact.sizeBytes in 1L..AppUpdateDefaults.MAX_ARTIFACT_SIZE_BYTES
        }
        if (candidates.isEmpty()) return null

        return candidates.minByOrNull { artifact ->
            when {
                preferredArch != null && artifact.arch == preferredArch -> 0
                artifact.arch == UpdateArch.UNIVERSAL -> 1
                artifact.arch == UpdateArch.NOARCH -> 2
                artifact.arch == UpdateArch.ARM64 -> 3
                else -> 4
            }
        }
    }

    /**
     * Downloads and strictly verifies an Android APK artifact into [targetDir].
     * Tries `artifact.url` followed by `artifact.mirrorUrls` in order.
     * Deletes any temporary `.part` file immediately on checksum mismatch, size mismatch, error, or cancellation.
     */
    suspend fun downloadArtifact(
        artifact: UpdateArtifact,
        targetDir: File,
        onProgress: (bytesReceived: Long, totalBytes: Long) -> Unit = { _, _ -> },
        onVerifying: () -> Unit = {},
    ): File = withContext(ioDispatcher) {
        if (artifact.platform != UpdatePlatform.ANDROID ||
            artifact.format != UpdateArtifactFormat.APK ||
            artifact.installMode != UpdateInstallMode.APK_PACKAGE_INSTALLER
        ) {
            throw AppUpdateException.InvalidArtifact(
                "Artifact is not a downloadable Android APK package.",
            )
        }
        val filename = artifact.filename
            ?: throw AppUpdateException.InvalidArtifact("Artifact is missing filename.")
        if (!AppUpdateManifestValidator.isSafeApkFilename(filename)) {
            throw AppUpdateException.InvalidArtifact("Artifact filename failed path-traversal validation.")
        }
        val expectedSha256 = artifact.sha256
            ?: throw AppUpdateException.InvalidArtifact("Artifact is missing SHA-256 digest.")
        if (!AppUpdateManifestValidator.isValidSha256Hex(expectedSha256)) {
            throw AppUpdateException.InvalidArtifact("Artifact SHA-256 digest must be 64 lowercase hex characters.")
        }
        val expectedSize = artifact.sizeBytes
            ?: throw AppUpdateException.InvalidArtifact("Artifact is missing size_bytes.")
        if (expectedSize !in 1L..AppUpdateDefaults.MAX_ARTIFACT_SIZE_BYTES) {
            throw AppUpdateException.InvalidArtifact(
                "Artifact size_bytes must be between 1 and ${AppUpdateDefaults.MAX_ARTIFACT_SIZE_BYTES}.",
            )
        }

        val candidateUrls = buildList {
            add(artifact.url)
            addAll(artifact.mirrorUrls)
        }
        for (candidateUrl in candidateUrls) {
            if (!AppUpdateManifestValidator.isValidHttpsUrl(candidateUrl)) {
                throw AppUpdateException.InvalidUrl(
                    "Artifact URL must use HTTPS without userinfo or whitespace.",
                )
            }
        }

        if (!targetDir.exists() && !targetDir.mkdirs()) {
            throw AppUpdateException.DownloadFailed("Unable to create update staging directory.")
        }
        val canonicalDir = targetDir.canonicalFile
        val targetFile = File(canonicalDir, filename).canonicalFile
        val dirPrefix = canonicalDir.path.let { if (it.endsWith(File.separator)) it else "$it${File.separator}" }
        if (!targetFile.path.startsWith(dirPrefix)) {
            throw AppUpdateException.InvalidArtifact("Resolved APK path escapes update cache directory.")
        }

        var lastError: Throwable? = null
        for (candidateUrl in candidateUrls) {
            currentCoroutineContext().ensureActive()
            val partFile = File(canonicalDir, "$filename.${UUID.randomUUID()}.part")
            try {
                executeWithValidatedRedirects(candidateUrl) { response ->
                    if (!response.isSuccessful) {
                        throw AppUpdateException.HttpError(
                            statusCode = response.code,
                            urlRedacted = AppUpdateManifestValidator.redactUrlForError(
                                response.request.url.toString(),
                            ),
                        )
                    }
                    val body = response.body
                        ?: throw AppUpdateException.DownloadFailed("Empty APK response body.")
                    val contentLength = body.contentLength()
                    if (contentLength > expectedSize || contentLength > AppUpdateDefaults.MAX_ARTIFACT_SIZE_BYTES) {
                        throw AppUpdateException.SizeMismatch(expected = expectedSize, actual = contentLength)
                    }

                    val digest = MessageDigest.getInstance("SHA-256")
                    var bytesRead = 0L
                    var lastReportedBytes = -1L
                    val buffer = ByteArray(DEFAULT_STREAM_BUFFER_SIZE)

                    body.byteStream().use { input ->
                        FileOutputStream(partFile).use { output ->
                            while (true) {
                                currentCoroutineContext().ensureActive()
                                val count = input.read(buffer)
                                if (count < 0) break
                                bytesRead += count
                                if (bytesRead > expectedSize || bytesRead > AppUpdateDefaults.MAX_ARTIFACT_SIZE_BYTES) {
                                    throw AppUpdateException.SizeMismatch(
                                        expected = expectedSize,
                                        actual = bytesRead,
                                    )
                                }
                                digest.update(buffer, 0, count)
                                output.write(buffer, 0, count)
                                if (bytesRead - lastReportedBytes >= PROGRESS_REPORT_STEP_BYTES ||
                                    bytesRead == expectedSize
                                ) {
                                    lastReportedBytes = bytesRead
                                    onProgress(bytesRead, expectedSize)
                                }
                            }
                            output.flush()
                        }
                    }

                    if (bytesRead != expectedSize) {
                        throw AppUpdateException.SizeMismatch(expected = expectedSize, actual = bytesRead)
                    }

                    onVerifying()
                    val actualSha256 = AppUpdateManifestValidator.bytesToLowerHex(digest.digest())
                    if (actualSha256 != expectedSha256) {
                        targetFile.delete()
                        throw AppUpdateException.ChecksumMismatch(
                            expected = expectedSha256,
                            actual = actualSha256,
                        )
                    }
                }

                // Move verified temp file into place atomically (delete old target first if present).
                if (targetFile.exists() && !targetFile.delete()) {
                    throw AppUpdateException.DownloadFailed("Unable to replace existing staged APK.")
                }
                if (!partFile.renameTo(targetFile)) {
                    // Fallback copy + verify within the same directory if rename failed.
                    partFile.copyTo(targetFile, overwrite = true)
                    partFile.delete()
                    if (!verifyFileSha256(targetFile, expectedSha256, expectedSize)) {
                        targetFile.delete()
                        throw AppUpdateException.DownloadFailed("Failed to finalize verified APK file.")
                    }
                }
                return@withContext targetFile
            } catch (cancel: CancellationException) {
                partFile.delete()
                throw cancel
            } catch (err: Throwable) {
                partFile.delete()
                // Do not retry other mirrors on hard integrity/security violations.
                if (err is AppUpdateException.ChecksumMismatch ||
                    err is AppUpdateException.RedirectBlocked ||
                    err is AppUpdateException.InvalidUrl ||
                    err is AppUpdateException.InvalidArtifact
                ) {
                    throw err
                }
                lastError = err
            }
        }

        val redactedReason = AppUpdateManifestValidator.redactErrorMessage(
            lastError?.message ?: "All download sources failed.",
        )
        throw lastError as? AppUpdateException
            ?: AppUpdateException.DownloadFailed(redactedReason, lastError)
    }

    private suspend fun <T> executeWithValidatedRedirects(
        initialUrl: String,
        block: suspend (Response) -> T,
    ): T {
        var currentUrl = initialUrl
        var redirectsFollowed = 0

        while (true) {
            currentCoroutineContext().ensureActive()
            if (!AppUpdateManifestValidator.isValidHttpsUrl(currentUrl)) {
                throw AppUpdateException.RedirectBlocked(
                    "Refusing non-HTTPS or unsafe update URL.",
                )
            }
            val parsedUrl = currentUrl.toHttpUrlOrNull()
                ?: throw AppUpdateException.InvalidUrl("Invalid update URL.")

            val request = Request.Builder()
                .url(parsedUrl)
                .header("Accept", "application/json, application/vnd.android.package-archive, application/octet-stream")
                .build()

            val response = client.newCall(request).awaitCancellable()
            response.use { res ->
                if (res.code in REDIRECT_STATUS_CODES) {
                    val location = res.header("Location")
                        ?: throw AppUpdateException.RedirectBlocked(
                            "Redirect response (HTTP ${res.code}) missing Location header.",
                        )
                    if (redirectsFollowed >= AppUpdateDefaults.MAX_REDIRECT_HOPS) {
                        throw AppUpdateException.RedirectBlocked(
                            "Too many redirects while fetching update (max ${AppUpdateDefaults.MAX_REDIRECT_HOPS}).",
                        )
                    }
                    val resolvedTarget = res.request.url.resolve(location)?.toString()
                        ?: location
                    if (!AppUpdateManifestValidator.isValidHttpsUrl(resolvedTarget)) {
                        throw AppUpdateException.RedirectBlocked(
                            "Blocked insecure or unsafe redirect target.",
                        )
                    }
                    currentUrl = resolvedTarget
                    redirectsFollowed += 1
                } else {
                    return block(res)
                }
            }
        }
    }

    private suspend fun Call.awaitCancellable(): Response =
        suspendCancellableCoroutine { cont ->
            cont.invokeOnCancellation {
                runCatching { cancel() }
            }
            enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (cont.isCancelled) return
                    val redacted = AppUpdateManifestValidator.redactErrorMessage(
                        e.message ?: "Network error",
                    )
                    cont.resumeWithException(AppUpdateException.DownloadFailed(redacted, e))
                }

                override fun onResponse(call: Call, response: Response) {
                    cont.resume(response)
                }
            })
        }

    private suspend fun readBoundedBytes(
        input: java.io.InputStream,
        maxBytes: Long,
        exceedMessage: String,
    ): ByteArray {
        val out = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(8192)
        var total = 0L
        input.use { stream ->
            while (true) {
                currentCoroutineContext().ensureActive()
                val read = stream.read(buffer)
                if (read < 0) break
                total += read
                if (total > maxBytes) {
                    throw AppUpdateException.InvalidManifest(exceedMessage)
                }
                out.write(buffer, 0, read)
            }
        }
        return out.toByteArray()
    }

    companion object {
        private const val DEFAULT_STREAM_BUFFER_SIZE = 64 * 1024
        private const val PROGRESS_REPORT_STEP_BYTES = 32L * 1024L
        private val REDIRECT_STATUS_CODES = setOf(301, 302, 303, 307, 308)

        fun defaultHttpClient(): OkHttpClient = OkHttpClient.Builder()
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .callTimeout(10, TimeUnit.MINUTES)
            .followRedirects(false)
            .followSslRedirects(false)
            .build()

        /**
         * Streams [file] through SHA-256 and verifies exact byte size (when provided) and lowercase hex digest.
         */
        fun verifyFileSha256(
            file: File,
            expectedSha256: String,
            expectedSizeBytes: Long? = null,
        ): Boolean {
            if (!file.isFile) return false
            if (!AppUpdateManifestValidator.isValidSha256Hex(expectedSha256)) return false
            if (expectedSizeBytes != null && file.length() != expectedSizeBytes) return false

            val digest = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(DEFAULT_STREAM_BUFFER_SIZE)
            BufferedInputStream(FileInputStream(file)).use { input ->
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    digest.update(buffer, 0, count)
                }
            }
            return AppUpdateManifestValidator.bytesToLowerHex(digest.digest()) == expectedSha256
        }

        fun formattedByteCount(bytes: Long): String {
            if (bytes < 0L) return "0 B"
            if (bytes < 1024L) return "$bytes B"
            val kb = bytes / 1024.0
            if (kb < 1024.0) return String.format(Locale.US, "%.1f KB", kb)
            val mb = kb / 1024.0
            if (mb < 1024.0) return String.format(Locale.US, "%.1f MB", mb)
            val gb = mb / 1024.0
            return String.format(Locale.US, "%.2f GB", gb)
        }

        /**
         * Returns `true` when an automatic OTA update check should run given the toggle state,
         * last successful/attempted check timestamp, current wall clock, and interval (`4 h` default).
         */
        fun shouldRunAutoCheck(
            autoCheckEnabled: Boolean,
            lastCheckedAtMs: Long?,
            nowMs: Long,
            intervalMs: Long = AppUpdateDefaults.DEFAULT_AUTO_CHECK_INTERVAL_MS,
        ): Boolean {
            if (!autoCheckEnabled || intervalMs <= 0L) return false
            if (lastCheckedAtMs == null || lastCheckedAtMs <= 0L) return true
            val elapsedMs = nowMs - lastCheckedAtMs
            if (elapsedMs < 0L) return true
            return elapsedMs >= intervalMs
        }
    }
}
