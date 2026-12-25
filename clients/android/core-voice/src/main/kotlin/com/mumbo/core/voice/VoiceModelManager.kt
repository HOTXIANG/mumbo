package com.mumbo.core.voice

import android.content.Context
import android.os.Build
import kotlinx.serialization.json.Json
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicLong

/** Progress callback emitted while streaming a model artifact to disk. */
data class VoiceModelDownloadProgress(
    val modelId: String,
    val bytesDownloaded: Long,
    val totalBytes: Long,
    val mirrorIndex: Int,
)

/** Outcome of [VoiceModelManager.downloadModel]. */
sealed interface VoiceModelDownloadResult {
    data class Installed(
        val modelId: String,
        val file: File,
        val sha256: String,
        val sizeBytes: Long,
        val mirrorIndex: Int,
    ) : VoiceModelDownloadResult

    data class AlreadyInstalled(
        val modelId: String,
        val file: File,
        val sha256: String,
        val sizeBytes: Long,
    ) : VoiceModelDownloadResult

    data class Failed(
        val modelId: String,
        val code: String,
        val message: String,
    ) : VoiceModelDownloadResult
}

/** Injectable streaming downloader seam for offline unit testing. */
fun interface VoiceModelDownloader {
    /**
     * Streams bytes from the validated HTTPS [url] into [output], aborting if more than
     * [maxBytes] bytes are received. Implementations MUST reject redirect downgrades to
     * non-HTTPS schemes, embedded userinfo, or out-of-range ports.
     */
    fun download(
        url: URI,
        output: OutputStream,
        maxBytes: Long,
        onProgress: (bytesRead: Long) -> Unit,
    )
}

/**
 * Default dependency-free [VoiceModelDownloader] backed by [HttpURLConnection].
 * Disables automatic redirects so every redirect hop is re-validated against HTTPS-only,
 * zero-userinfo, and valid-port invariants.
 */
class HttpVoiceModelDownloader(
    private val connectTimeoutMs: Int = 15_000,
    private val readTimeoutMs: Int = 30_000,
    private val maxRedirects: Int = 5,
) : VoiceModelDownloader {

    override fun download(
        url: URI,
        output: OutputStream,
        maxBytes: Long,
        onProgress: (bytesRead: Long) -> Unit,
    ) {
        var currentUri = VoiceModelValidation.validateMirrorUrl(url.toString())
        var redirects = 0

        while (true) {
            val conn = (currentUri.toURL().openConnection() as? HttpURLConnection)
                ?: throw IOException("Unsupported URL connection type")
            conn.instanceFollowRedirects = false
            conn.connectTimeout = connectTimeoutMs
            conn.readTimeout = readTimeoutMs
            conn.requestMethod = "GET"
            conn.setRequestProperty("Accept", "application/octet-stream")

            try {
                val status = conn.responseCode
                if (status in 300..399) {
                    val location = conn.getHeaderField("Location")
                        ?: throw IOException("Redirect response missing Location header")
                    redirects += 1
                    if (redirects > maxRedirects) {
                        throw IOException("Exceeded maximum redirect hops ($maxRedirects)")
                    }
                    val resolved = currentUri.resolve(location)
                    currentUri = VoiceModelValidation.validateMirrorUrl(resolved.toString())
                    continue
                }
                if (status !in 200..299) {
                    throw IOException("Unexpected HTTP status $status")
                }

                val declaredLength = conn.contentLengthLong
                if (declaredLength > maxBytes) {
                    throw IOException("Remote artifact exceeds expected size limit")
                }

                conn.inputStream.use { input ->
                    val buffer = ByteArray(IO_BUFFER_SIZE)
                    var total = 0L
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        if (read == 0) continue
                        total += read
                        if (total > maxBytes) {
                            throw IOException("Downloaded byte count exceeded expected size_bytes")
                        }
                        output.write(buffer, 0, read)
                        onProgress(total)
                    }
                }
                return
            } finally {
                conn.disconnect()
            }
        }
    }

    private companion object {
        const val IO_BUFFER_SIZE = 32 * 1024
    }
}

/** Strict manifest, model ID, SHA-256, and HTTPS mirror URL validators (ADR 0006 §4). */
object VoiceModelValidation {
    private val MODEL_ID_REGEX = Regex("^[a-z0-9]+(?:[._-][a-z0-9]+)*$")
    private val SHA256_REGEX = Regex("^[0-9a-f]{64}$")
    private val SEMVER_REGEX = Regex(
        "^(0|[1-9]\\d*)\\.(0|[1-9]\\d*)\\.(0|[1-9]\\d*)(?:-[0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*)?(?:\\+[0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*)?$",
    )
    private val HOST_PORT_REGEX = Regex("^([A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?)(?::([0-9]+))?$")

    fun validateModelId(id: String): String {
        require(id.length in 3..96) { "Model id length must be 3..96 characters" }
        require(!id.contains("..")) { "Model id must not contain '..'" }
        require(MODEL_ID_REGEX.matches(id)) { "Model id contains disallowed characters" }
        return id
    }

    fun validateSha256(sha256: String): String {
        require(SHA256_REGEX.matches(sha256)) { "sha256 must be exactly 64 lowercase hex characters" }
        return sha256
    }

    fun validateMirrorUrl(rawUrl: String): URI {
        require(rawUrl.length in 10..2048) { "Mirror URL length out of bounds" }
        require(rawUrl.startsWith("https://")) { "Mirror URL must use lowercase https:// scheme" }
        require(rawUrl.none { it.isWhitespace() || it.code < 0x20 || it.code == 0x7F }) {
            "Mirror URL must not contain whitespace or control characters"
        }

        val afterScheme = rawUrl.removePrefix("https://")
        val authorityEnd = afterScheme.indexOfFirst { it == '/' || it == '?' || it == '#' }
            .let { if (it < 0) afterScheme.length else it }
        val rawAuthority = afterScheme.substring(0, authorityEnd)
        require(rawAuthority.isNotEmpty()) { "Mirror URL host must not be empty" }
        require(!rawAuthority.contains('@')) { "Mirror URL must not embed userinfo" }

        val hostPortMatch = HOST_PORT_REGEX.matchEntire(rawAuthority)
            ?: throw IllegalArgumentException("Mirror URL authority is invalid")
        val host = hostPortMatch.groupValues[1]
        val portText = hostPortMatch.groupValues[2]
        require(host.isNotEmpty() && !host.contains("..")) { "Mirror URL host is invalid" }
        if (portText.isNotEmpty()) {
            val port = portText.toIntOrNull()
                ?: throw IllegalArgumentException("Mirror URL port is invalid")
            require(port in 1..65_535) { "Mirror URL port must be in 1..65535" }
        }

        val uri = try {
            URI(rawUrl)
        } catch (_: Throwable) {
            throw IllegalArgumentException("Mirror URL syntax is invalid")
        }
        require(uri.scheme == "https") { "Mirror URL must use https scheme" }
        require(uri.rawUserInfo == null && uri.userInfo == null) { "Mirror URL must not embed userinfo" }
        require(!uri.host.isNullOrBlank()) { "Mirror URL host must not be blank" }
        if (uri.port != -1) {
            require(uri.port in 1..65_535) { "Mirror URL port must be in 1..65535" }
        }
        return uri
    }

    fun validateModelEntry(entry: VoiceModelEntry) {
        validateModelId(entry.id)
        require(entry.displayName.isNotEmpty() && entry.displayName.length <= 128) {
            "display_name length out of bounds"
        }
        require(MODEL_ID_REGEX.matches(entry.family) && entry.family.length in 2..64) {
            "family format is invalid"
        }
        require(entry.license.isNotEmpty() && entry.license.length <= 64) {
            "license length out of bounds"
        }
        require(entry.sizeBytes in 0L..VoiceAiConstants.MAX_MODEL_BYTES) {
            "size_bytes exceeds ${VoiceAiConstants.MAX_MODEL_BYTES}"
        }
        require(entry.checksumAlgorithm == VoiceAiConstants.REQUIRED_CHECKSUM_ALGORITHM) {
            "checksum_algorithm must be 'sha256'"
        }
        validateSha256(entry.sha256)
        require(entry.mirrorUrls.isNotEmpty() && entry.mirrorUrls.size <= VoiceAiConstants.MAX_MIRROR_URLS) {
            "mirror_urls count must be 1..${VoiceAiConstants.MAX_MIRROR_URLS}"
        }
        require(entry.mirrorUrls.distinct().size == entry.mirrorUrls.size) {
            "mirror_urls must not contain duplicates"
        }
        entry.mirrorUrls.forEach(::validateMirrorUrl)
        require(entry.sampleRateHz == VoiceAiConstants.PIPELINE_SAMPLE_RATE_HZ) {
            "sample_rate_hz must be ${VoiceAiConstants.PIPELINE_SAMPLE_RATE_HZ}"
        }
        require(entry.hopSamples in 1..VoiceAiConstants.MAX_HOP_SAMPLES) {
            "hop_samples out of bounds"
        }
        require(entry.lookaheadSamples in 0..VoiceAiConstants.MAX_LOOKAHEAD_SAMPLES) {
            "lookahead_samples out of bounds"
        }
        require(SEMVER_REGEX.matches(entry.minClientVersion)) {
            "min_client_version must be valid SemVer 2.0.0"
        }
        val notes = entry.notes
        require(notes == null || notes.length <= 1024) { "notes exceeds 1024 characters" }
    }

    fun validateManifest(manifest: VoiceModelManifest) {
        require(manifest.schemaVersion == VoiceAiConstants.MODEL_MANIFEST_SCHEMA_VERSION) {
            "Unsupported manifest schema_version"
        }
        require(manifest.generatedAt.isNotBlank()) { "generated_at must not be blank" }
        require(
            manifest.defaultMirrorUrls.isNotEmpty() &&
                manifest.defaultMirrorUrls.size <= VoiceAiConstants.MAX_MIRROR_URLS,
        ) {
            "default_mirror_urls count out of bounds"
        }
        require(manifest.defaultMirrorUrls.distinct().size == manifest.defaultMirrorUrls.size) {
            "default_mirror_urls must not contain duplicates"
        }
        manifest.defaultMirrorUrls.forEach(::validateMirrorUrl)
        require(manifest.models.isNotEmpty() && manifest.models.size <= VoiceAiConstants.MAX_MANIFEST_MODELS) {
            "models count out of bounds"
        }
        val seenIds = HashSet<String>(manifest.models.size)
        manifest.models.forEach { entry ->
            validateModelEntry(entry)
            require(seenIds.add(entry.id)) { "Duplicate model id in manifest" }
        }
    }

    /** Redacts query strings, fragments, and accidental userinfo before surfacing URLs in error messages. */
    fun redactUrlForError(rawUrl: String): String = try {
        val uri = URI(rawUrl)
        val scheme = uri.scheme ?: "invalid"
        val host = uri.host ?: "<invalid>"
        val port = if (uri.port != -1) ":${uri.port}" else ""
        val path = uri.rawPath.orEmpty()
        "$scheme://$host$port$path"
    } catch (_: Throwable) {
        "<redacted-url>"
    }

    /**
     * Checks whether [file] is a symbolic link without false-positives on OS parent symlinks
     * (e.g., `/var -> /private/var` on macOS).
     */
    fun isSymbolicLinkSafe(file: File): Boolean {
        val canonical = runCatching { file.canonicalFile }.getOrElse { return true }
        val parentCanonical = file.parentFile?.let { runCatching { it.canonicalFile }.getOrNull() }
        if (parentCanonical != null) {
            val expectedCanonical = File(parentCanonical, file.name)
            if (canonical != expectedCanonical) {
                return true
            }
        }
        return isNioSymbolicLinkIfAvailable(file)
    }

    private fun isNioSymbolicLinkIfAvailable(file: File): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            runCatching { java.nio.file.Files.isSymbolicLink(file.toPath()) }.getOrDefault(false)
        } else {
            false
        }
}

/**
 * On-demand voice model manager storing verified artifacts strictly inside `noBackupFilesDir/voice_models/`.
 *
 * Security invariants:
 * - Rejects path-traversal IDs, symlinks, non-HTTPS mirrors, embedded userinfo, and out-of-range ports.
 * - Verifies exact byte length and streaming SHA-256 digest before atomic `renameTo`.
 * - Immediately deletes `.part` files on tamper, truncation, oversize, or I/O failure.
 */
class VoiceModelManager(
    private val modelsDir: File,
    private val downloader: VoiceModelDownloader = HttpVoiceModelDownloader(),
    private val configuredMirrors: List<String> = emptyList(),
) {
    private val strictJson = Json {
        ignoreUnknownKeys = false
        isLenient = false
    }

    init {
        configuredMirrors.forEach(VoiceModelValidation::validateMirrorUrl)
    }

    fun parseManifest(jsonText: String): VoiceModelManifest {
        val manifest = strictJson.decodeFromString(VoiceModelManifest.serializer(), jsonText)
        VoiceModelValidation.validateManifest(manifest)
        return manifest
    }

    fun fileNameFor(entry: VoiceModelEntry): String {
        VoiceModelValidation.validateModelId(entry.id)
        val suffix = when (entry.format) {
            VoiceModelFormat.ONNX -> ".onnx"
            VoiceModelFormat.TAR_GZ -> ".tar.gz"
            VoiceModelFormat.BUILTIN, VoiceModelFormat.RAW_WEIGHTS -> ".bin"
        }
        return "${entry.id}$suffix"
    }

    fun resolveArtifactFile(entry: VoiceModelEntry): File {
        VoiceModelValidation.validateModelId(entry.id)
        return resolveChildSafely(fileNameFor(entry))
    }

    fun isModelInstalled(entry: VoiceModelEntry): Boolean {
        return runCatching {
            VoiceModelValidation.validateModelEntry(entry)
            ensureModelsDirSafe()
            val target = resolveArtifactFile(entry)
            if (!target.exists() || !target.isFile || VoiceModelValidation.isSymbolicLinkSafe(target)) {
                return@runCatching false
            }
            if (target.length() != entry.sizeBytes) {
                return@runCatching false
            }
            computeSha256Hex(target) == entry.sha256
        }.getOrDefault(false)
    }

    fun downloadModel(
        entry: VoiceModelEntry,
        onProgress: (VoiceModelDownloadProgress) -> Unit = {},
    ): VoiceModelDownloadResult {
        try {
            VoiceModelValidation.validateModelEntry(entry)
            ensureModelsDirSafe()
        } catch (err: Throwable) {
            return VoiceModelDownloadResult.Failed(
                modelId = sanitizeIdForError(entry.id),
                code = "invalid_manifest",
                message = err.message ?: "Model manifest validation failed",
            )
        }

        val target = try {
            resolveArtifactFile(entry)
        } catch (err: Throwable) {
            return VoiceModelDownloadResult.Failed(
                modelId = entry.id,
                code = "unsafe_path",
                message = err.message ?: "Refused unsafe destination path",
            )
        }

        if (target.exists()) {
            if (VoiceModelValidation.isSymbolicLinkSafe(target)) {
                return VoiceModelDownloadResult.Failed(
                    modelId = entry.id,
                    code = "unsafe_path",
                    message = "Refused symbolic link at model destination",
                )
            }
            if (target.isFile && target.length() == entry.sizeBytes && runCatching { computeSha256Hex(target) }.getOrNull() == entry.sha256) {
                return VoiceModelDownloadResult.AlreadyInstalled(
                    modelId = entry.id,
                    file = target,
                    sha256 = entry.sha256,
                    sizeBytes = entry.sizeBytes,
                )
            }
            // Existing file failed integrity/size verification; remove before re-downloading.
            target.delete()
        }

        val candidateUrls = try {
            buildCandidateMirrorUrls(entry)
        } catch (_: Throwable) {
            return VoiceModelDownloadResult.Failed(
                modelId = entry.id,
                code = "invalid_mirror",
                message = "Mirror URL validation failed",
            )
        }

        var lastCode = "download_failed"
        var lastMessage = "All configured mirrors failed"

        candidateUrls.forEachIndexed { mirrorIdx, uri ->
            val partFile = resolveChildSafely("${fileNameFor(entry)}.part.${TEMP_COUNTER.getAndIncrement()}")
            if (VoiceModelValidation.isSymbolicLinkSafe(partFile)) {
                partFile.delete()
                return VoiceModelDownloadResult.Failed(
                    modelId = entry.id,
                    code = "unsafe_path",
                    message = "Refused symbolic link for temporary download file",
                )
            }

            var installed = false
            try {
                val digest = MessageDigest.getInstance("SHA-256")
                var bytesWritten = 0L

                FileOutputStream(partFile, false).use { rawOut ->
                    val hashingOut = object : OutputStream() {
                        override fun write(b: Int) {
                            if (bytesWritten + 1L > entry.sizeBytes) {
                                throw IOException("Artifact exceeded declared size_bytes")
                            }
                            digest.update(b.toByte())
                            rawOut.write(b)
                            bytesWritten += 1L
                        }

                        override fun write(b: ByteArray, off: Int, len: Int) {
                            if (len <= 0) return
                            if (bytesWritten + len.toLong() > entry.sizeBytes) {
                                throw IOException("Artifact exceeded declared size_bytes")
                            }
                            digest.update(b, off, len)
                            rawOut.write(b, off, len)
                            bytesWritten += len.toLong()
                        }
                    }

                    downloader.download(
                        url = uri,
                        output = hashingOut,
                        maxBytes = entry.sizeBytes,
                        onProgress = { progress ->
                            onProgress(
                                VoiceModelDownloadProgress(
                                    modelId = entry.id,
                                    bytesDownloaded = progress,
                                    totalBytes = entry.sizeBytes,
                                    mirrorIndex = mirrorIdx,
                                ),
                            )
                        },
                    )
                    rawOut.fd.sync()
                }

                if (bytesWritten != entry.sizeBytes) {
                    lastCode = "size_mismatch"
                    lastMessage = "Size mismatch from ${VoiceModelValidation.redactUrlForError(uri.toString())}: expected ${entry.sizeBytes}, got $bytesWritten"
                    return@forEachIndexed
                }

                val actualSha = digest.digest().toLowerHex()
                if (actualSha != entry.sha256) {
                    lastCode = "sha256_mismatch"
                    lastMessage = "SHA-256 verification failed from ${VoiceModelValidation.redactUrlForError(uri.toString())}"
                    return@forEachIndexed
                }

                if (VoiceModelValidation.isSymbolicLinkSafe(target)) {
                    lastCode = "unsafe_path"
                    lastMessage = "Refused symbolic link at model destination"
                    return@forEachIndexed
                }

                if (!partFile.renameTo(target)) {
                    // Fallback replace only when target is a regular non-symlink file inside modelsDir.
                    if (target.exists() && !VoiceModelValidation.isSymbolicLinkSafe(target)) {
                        target.delete()
                    }
                    if (!partFile.renameTo(target)) {
                        lastCode = "rename_failed"
                        lastMessage = "Atomic rename into model cache failed"
                        return@forEachIndexed
                    }
                }

                installed = true
                return VoiceModelDownloadResult.Installed(
                    modelId = entry.id,
                    file = target,
                    sha256 = actualSha,
                    sizeBytes = bytesWritten,
                    mirrorIndex = mirrorIdx,
                )
            } catch (_: IllegalArgumentException) {
                lastCode = "invalid_mirror"
                lastMessage = "Mirror rejected during download from ${VoiceModelValidation.redactUrlForError(uri.toString())}"
            } catch (err: IOException) {
                val isSizeError = err.message?.contains("size", ignoreCase = true) == true
                lastCode = if (isSizeError) "size_mismatch" else "io_error"
                val detail = if (isSizeError) "declared size limit exceeded" else "I/O error"
                lastMessage = "Download failed from ${VoiceModelValidation.redactUrlForError(uri.toString())}: $detail"
            } catch (_: Throwable) {
                lastCode = "download_failed"
                lastMessage = "Download failed from ${VoiceModelValidation.redactUrlForError(uri.toString())}"
            } finally {
                if (!installed && partFile.exists()) {
                    partFile.delete()
                }
            }
        }

        return VoiceModelDownloadResult.Failed(
            modelId = entry.id,
            code = lastCode,
            message = lastMessage,
        )
    }

    fun deleteModel(entry: VoiceModelEntry): Boolean {
        return runCatching {
            ensureModelsDirSafe()
            val target = resolveArtifactFile(entry)
            if (target.exists() && !VoiceModelValidation.isSymbolicLinkSafe(target)) {
                target.delete()
            } else {
                false
            }
        }.getOrDefault(false)
    }

    fun clearAllModels(): Int {
        if (!modelsDir.exists() || VoiceModelValidation.isSymbolicLinkSafe(modelsDir)) {
            return 0
        }
        var deleted = 0
        modelsDir.listFiles()?.forEach { child ->
            if (!VoiceModelValidation.isSymbolicLinkSafe(child) && child.isFile && child.delete()) {
                deleted += 1
            }
        }
        return deleted
    }

    private fun buildCandidateMirrorUrls(entry: VoiceModelEntry): List<URI> {
        val candidates = LinkedHashMap<String, URI>()
        if (configuredMirrors.isNotEmpty()) {
            val fileSegment = entry.mirrorUrls.first()
                .substringBefore('?')
                .substringBefore('#')
                .substringAfterLast('/')
            if (fileSegment.isNotEmpty() && !fileSegment.contains("..") && !fileSegment.contains('\\')) {
                configuredMirrors.forEach { base ->
                    val validatedBase = VoiceModelValidation.validateMirrorUrl(base)
                    if (validatedBase.rawQuery == null && validatedBase.rawFragment == null) {
                        val joined = if (base.endsWith("/")) "$base$fileSegment" else "$base/$fileSegment"
                        val validatedJoined = VoiceModelValidation.validateMirrorUrl(joined)
                        candidates.putIfAbsent(validatedJoined.toString(), validatedJoined)
                    }
                }
            }
        }
        entry.mirrorUrls.forEach { raw ->
            val validated = VoiceModelValidation.validateMirrorUrl(raw)
            candidates.putIfAbsent(validated.toString(), validated)
        }
        return candidates.values.toList()
    }

    private fun ensureModelsDirSafe() {
        if (modelsDir.exists()) {
            require(modelsDir.isDirectory) { "Voice models path is not a directory" }
            require(!VoiceModelValidation.isSymbolicLinkSafe(modelsDir)) {
                "Voice models directory must not be a symbolic link"
            }
        } else {
            check(modelsDir.mkdirs()) { "Failed to create voice models directory" }
            require(!VoiceModelValidation.isSymbolicLinkSafe(modelsDir)) {
                "Voice models directory must not be a symbolic link"
            }
        }
    }

    private fun resolveChildSafely(fileName: String): File {
        require(fileName.isNotEmpty() && !fileName.contains('/') && !fileName.contains('\\') && !fileName.contains("..")) {
            "Unsafe model file name"
        }
        val rootCanonical = modelsDir.canonicalFile
        val child = File(modelsDir, fileName)
        val childCanonical = child.canonicalFile
        require(childCanonical.parentFile == rootCanonical) {
            "Resolved model path escapes voice_models directory"
        }
        require(!VoiceModelValidation.isSymbolicLinkSafe(child)) {
            "Refused symbolic link inside voice_models directory"
        }
        return child
    }

    private fun computeSha256Hex(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(16 * 1024)
        FileInputStream(file).use { input ->
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().toLowerHex()
    }

    private fun sanitizeIdForError(raw: String): String =
        raw.take(64).replace(Regex("[^A-Za-z0-9._-]"), "_")

    private fun ByteArray.toLowerHex(): String {
        val hexChars = "0123456789abcdef"
        val out = CharArray(size * 2)
        for (i in indices) {
            val v = this[i].toInt() and 0xFF
            out[i * 2] = hexChars[v ushr 4]
            out[i * 2 + 1] = hexChars[v and 0x0F]
        }
        return String(out)
    }

    companion object {
        const val MODELS_DIR_NAME: String = "voice_models"
        private val TEMP_COUNTER = AtomicLong(1L)

        /** Creates a manager rooted strictly inside `context.noBackupFilesDir/voice_models/`. */
        fun fromContext(
            context: Context,
            downloader: VoiceModelDownloader = HttpVoiceModelDownloader(),
            configuredMirrors: List<String> = emptyList(),
        ): VoiceModelManager = VoiceModelManager(
            modelsDir = File(context.noBackupFilesDir, MODELS_DIR_NAME),
            downloader = downloader,
            configuredMirrors = configuredMirrors,
        )
    }
}
