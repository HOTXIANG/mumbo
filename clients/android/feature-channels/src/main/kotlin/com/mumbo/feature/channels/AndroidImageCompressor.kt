package com.mumbo.feature.channels

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Gainmap
import android.graphics.Matrix
import android.media.ExifInterface
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import androidx.annotation.RequiresApi
import com.mumbo.core.network.AttachmentUploadLimits
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.util.Locale
import kotlin.math.max
import kotlin.math.roundToInt

data class CompressedImageResult(
    val bytes: ByteArray,
    val mimeType: String,
    val filename: String,
    val width: Int,
    val height: Int,
    val previewBytes: ByteArray = bytes,
    val hasGainMap: Boolean = false,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is CompressedImageResult) return false
        return mimeType == other.mimeType &&
            filename == other.filename &&
            width == other.width &&
            height == other.height &&
            hasGainMap == other.hasGainMap &&
            bytes.contentEquals(other.bytes) &&
            previewBytes.contentEquals(other.previewBytes)
    }

    override fun hashCode(): Int {
        var result = bytes.contentHashCode()
        result = 31 * result + mimeType.hashCode()
        result = 31 * result + filename.hashCode()
        result = 31 * result + width
        result = 31 * result + height
        result = 31 * result + hasGainMap.hashCode()
        result = 31 * result + previewBytes.contentHashCode()
        return result
    }

    override fun toString(): String {
        return "CompressedImageResult(size=${bytes.size}, mimeType=$mimeType, filename=$filename, " +
            "width=$width, height=$height, hasGainMap=$hasGainMap)"
    }
}

sealed class ImageCompressionException(message: String, cause: Throwable? = null) :
    RuntimeException(message, cause) {
    class InvalidImageData(reason: String = "Selected file is not a valid supported image.") :
        ImageCompressionException(reason)

    class UnsupportedFormat(mimeType: String) :
        ImageCompressionException("Unsupported image format: $mimeType")

    class EncodingFailed(reason: String = "Failed to compress image for upload.") :
        ImageCompressionException(reason)

    class ExceedsSizeLimit(val maxBytes: Int, val actualBytes: Int) :
        ImageCompressionException(
            String.format(
                Locale.US,
                "Image is too large (%.1f MB; max %.1f MB).",
                actualBytes / 1_048_576.0,
                maxBytes / 1_048_576.0,
            ),
        )
}

data class PickedImageSource(
    val bytes: ByteArray,
    val displayName: String,
    val mimeType: String?,
)

/**
 * Off-main-thread image loader and compressor using Android platform APIs only
 * (`BitmapFactory`, `Bitmap`, `Matrix`, and `android.media.ExifInterface` available on API 24+).
 *
 * - Rejects unsupported / non-image payloads (SVG, HTML, executables) via magic-byte sniffing.
 * - Preserves animated GIFs directly when within the upload byte cap (`<= 10 MiB`).
 * - Applies two-pass `inSampleSize` downsampling, EXIF orientation normalization (tags 2–8),
 *   aspect-preserving scaling to `<= 2048 px`, and metadata-stripping JPEG re-encoding.
 */
object AndroidImageCompressor {

    private const val MAX_RAW_READ_BYTES: Int = 32 * 1024 * 1024 // 32 MiB input read cap

    suspend fun readUriBytes(
        contentResolver: ContentResolver,
        uri: Uri,
        maxReadBytes: Int = MAX_RAW_READ_BYTES,
    ): PickedImageSource = withContext(Dispatchers.IO) {
        val displayName = runCatching {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { cursor ->
                    val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameIndex >= 0 && cursor.moveToFirst()) cursor.getString(nameIndex) else null
                }
        }.getOrNull().orEmpty().ifBlank { "image.jpg" }

        val mimeType = runCatching { contentResolver.getType(uri) }.getOrNull()
        val stream = contentResolver.openInputStream(uri)
            ?: throw ImageCompressionException.InvalidImageData("Unable to open selected image.")
        val bytes = stream.use { input ->
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            var total = 0
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                total += read
                if (total > maxReadBytes) {
                    throw ImageCompressionException.ExceedsSizeLimit(
                        maxBytes = maxReadBytes,
                        actualBytes = total,
                    )
                }
                output.write(buffer, 0, read)
            }
            output.toByteArray()
        }
        PickedImageSource(bytes = bytes, displayName = displayName, mimeType = mimeType)
    }

    suspend fun compress(
        rawBytes: ByteArray,
        filename: String = "image.jpg",
        mimeTypeHint: String? = null,
        maxDimension: Int = AttachmentUploadLimits.MAX_IMAGE_DIMENSION,
        maxBytes: Int = AttachmentUploadLimits.MAX_UPLOAD_BYTES,
        initialQuality: Int = AttachmentUploadLimits.DEFAULT_JPEG_QUALITY,
        preserveHdrGainMap: Boolean = true,
    ): CompressedImageResult = withContext(Dispatchers.Default) {
        compressSync(
            rawBytes = rawBytes,
            filename = filename,
            mimeTypeHint = mimeTypeHint,
            maxDimension = maxDimension,
            maxBytes = maxBytes,
            initialQuality = initialQuality,
            preserveHdrGainMap = preserveHdrGainMap,
        )
    }

    internal fun compressSync(
        rawBytes: ByteArray,
        filename: String = "image.jpg",
        mimeTypeHint: String? = null,
        maxDimension: Int = AttachmentUploadLimits.MAX_IMAGE_DIMENSION,
        maxBytes: Int = AttachmentUploadLimits.MAX_UPLOAD_BYTES,
        initialQuality: Int = AttachmentUploadLimits.DEFAULT_JPEG_QUALITY,
        preserveHdrGainMap: Boolean = true,
    ): CompressedImageResult {
        if (rawBytes.isEmpty()) {
            throw ImageCompressionException.InvalidImageData()
        }
        val sniffedMime = sniffImageMimeType(rawBytes)
            ?: throw ImageCompressionException.UnsupportedFormat(
                mimeTypeHint?.ifBlank { "unknown" } ?: "unknown",
            )
        if (sniffedMime !in AttachmentUploadLimits.ALLOWED_MIME_TYPES) {
            throw ImageCompressionException.UnsupportedFormat(sniffedMime)
        }

        val boundedMaxDim = max(64, maxDimension)

        // Pass 1: Read dimensions only without allocating pixel memory.
        val boundsOptions = BitmapFactory.Options().apply {
            inJustDecodeBounds = true
        }
        BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, boundsOptions)
        val origWidth = boundsOptions.outWidth
        val origHeight = boundsOptions.outHeight
        if (origWidth <= 0 || origHeight <= 0) {
            throw ImageCompressionException.InvalidImageData()
        }

        // Preserve animated GIFs directly when within upload size limit.
        if (sniffedMime == "image/gif" && isAnimatedGif(rawBytes) && rawBytes.size <= maxBytes) {
            return CompressedImageResult(
                bytes = rawBytes,
                mimeType = "image/gif",
                filename = normalizedFilename(filename, "gif"),
                width = origWidth,
                height = origHeight,
                previewBytes = rawBytes,
            )
        }

        val sampleSize = calculateInSampleSize(origWidth, origHeight, boundedMaxDim)
        val orientation = readExifOrientation(rawBytes)

        // Pass 2: Decode downsampled bitmap.
        val decodeOptions = BitmapFactory.Options().apply {
            inSampleSize = sampleSize
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        var working: Bitmap = BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, decodeOptions)
            ?: throw ImageCompressionException.InvalidImageData()

        try {
            val savedGainmap: Any? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                GainmapSupportApi34.extractGainmapIfRequested(working, preserveHdrGainMap)
            } else {
                null
            }

            val oriented = applyExifOrientation(working, orientation)
            val orientationMatrix = if (oriented !== working) buildExifOrientationMatrix(orientation) else null
            if (oriented !== working) {
                working.recycle()
                working = oriented
            }

            var scaledWidth = working.width
            var scaledHeight = working.height
            var didScale = false
            val maxSide = max(working.width, working.height)
            if (maxSide > boundedMaxDim) {
                val scale = boundedMaxDim.toFloat() / maxSide.toFloat()
                val targetWidth = max(1, (working.width * scale).roundToInt())
                val targetHeight = max(1, (working.height * scale).roundToInt())
                val scaled = Bitmap.createScaledBitmap(working, targetWidth, targetHeight, true)
                if (scaled !== working) {
                    working.recycle()
                    working = scaled
                    scaledWidth = targetWidth
                    scaledHeight = targetHeight
                    didScale = true
                }
            }

            val hasOutputGainMap = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                GainmapSupportApi34.applyGainmap(
                    target = working,
                    sourceGainmap = savedGainmap,
                    preserveHdrGainMap = preserveHdrGainMap,
                    orientationMatrix = orientationMatrix,
                    didScale = didScale,
                    targetWidth = scaledWidth,
                    targetHeight = scaledHeight,
                )
            } else {
                false
            }

            val minQuality = AttachmentUploadLimits.MIN_JPEG_QUALITY
            var quality = initialQuality.coerceIn(minQuality, 95)
            var encoded: ByteArray? = null

            // Iteratively lower JPEG quality to fit within maxBytes; re-encoding strips EXIF metadata.
            while (true) {
                val out = ByteArrayOutputStream()
                val ok = working.compress(Bitmap.CompressFormat.JPEG, quality, out)
                if (!ok) {
                    throw ImageCompressionException.EncodingFailed()
                }
                val candidate = out.toByteArray()
                encoded = candidate
                if (candidate.size <= maxBytes || quality <= minQuality) {
                    break
                }
                quality = (quality - 15).coerceAtLeast(minQuality)
            }

            val finalBytes = encoded ?: throw ImageCompressionException.EncodingFailed()
            if (finalBytes.size > maxBytes) {
                throw ImageCompressionException.ExceedsSizeLimit(
                    maxBytes = maxBytes,
                    actualBytes = finalBytes.size,
                )
            }

            return CompressedImageResult(
                bytes = finalBytes,
                mimeType = "image/jpeg",
                filename = normalizedFilename(filename, "jpg"),
                width = working.width,
                height = working.height,
                previewBytes = finalBytes,
                hasGainMap = hasOutputGainMap,
            )
        } finally {
            if (!working.isRecycled) {
                working.recycle()
            }
        }
    }

    internal fun sniffImageMimeType(bytes: ByteArray): String? {
        if (bytes.size >= 3 &&
            (bytes[0].toInt() and 0xFF) == 0xFF &&
            (bytes[1].toInt() and 0xFF) == 0xD8 &&
            (bytes[2].toInt() and 0xFF) == 0xFF
        ) {
            return "image/jpeg"
        }
        if (bytes.size >= 8 &&
            (bytes[0].toInt() and 0xFF) == 0x89 &&
            bytes[1] == 'P'.code.toByte() &&
            bytes[2] == 'N'.code.toByte() &&
            bytes[3] == 'G'.code.toByte() &&
            bytes[4] == 0x0D.toByte() &&
            bytes[5] == 0x0A.toByte() &&
            bytes[6] == 0x1A.toByte() &&
            bytes[7] == 0x0A.toByte()
        ) {
            return "image/png"
        }
        if (bytes.size >= 6 &&
            bytes[0] == 'G'.code.toByte() &&
            bytes[1] == 'I'.code.toByte() &&
            bytes[2] == 'F'.code.toByte() &&
            bytes[3] == '8'.code.toByte() &&
            (bytes[4] == '7'.code.toByte() || bytes[4] == '9'.code.toByte()) &&
            bytes[5] == 'a'.code.toByte()
        ) {
            return "image/gif"
        }
        if (bytes.size >= 12 &&
            bytes[0] == 'R'.code.toByte() &&
            bytes[1] == 'I'.code.toByte() &&
            bytes[2] == 'F'.code.toByte() &&
            bytes[3] == 'F'.code.toByte() &&
            bytes[8] == 'W'.code.toByte() &&
            bytes[9] == 'E'.code.toByte() &&
            bytes[10] == 'B'.code.toByte() &&
            bytes[11] == 'P'.code.toByte()
        ) {
            return "image/webp"
        }
        return null
    }

    /** Counts GIF image descriptor blocks safely without scanning LZW data bytes. */
    internal fun isAnimatedGif(bytes: ByteArray): Boolean {
        if (bytes.size < 14) return false
        var pos = 10
        val packed = bytes[pos].toInt() and 0xFF
        pos += 3 // packed byte + background color index + pixel aspect ratio
        if ((packed and 0x80) != 0) {
            val gctSize = 3 * (1 shl ((packed and 0x07) + 1))
            pos += gctSize
        }
        var frameCount = 0
        while (pos < bytes.size) {
            val introducer = bytes[pos++].toInt() and 0xFF
            when (introducer) {
                0x3B -> break // Trailer
                0x21 -> {
                    // Extension block: skip label + sub-blocks
                    if (pos >= bytes.size) break
                    pos++
                    while (pos < bytes.size) {
                        val blockSize = bytes[pos++].toInt() and 0xFF
                        if (blockSize == 0) break
                        pos += blockSize
                    }
                }

                0x2C -> {
                    frameCount++
                    if (frameCount >= 2) return true
                    if (pos + 9 > bytes.size) break
                    val imgPacked = bytes[pos + 8].toInt() and 0xFF
                    pos += 9
                    if ((imgPacked and 0x80) != 0) {
                        val lctSize = 3 * (1 shl ((imgPacked and 0x07) + 1))
                        pos += lctSize
                    }
                    if (pos >= bytes.size) break
                    pos++ // LZW minimum code size
                    while (pos < bytes.size) {
                        val blockSize = bytes[pos++].toInt() and 0xFF
                        if (blockSize == 0) break
                        pos += blockSize
                    }
                }

                else -> break
            }
        }
        return false
    }

    internal fun calculateInSampleSize(width: Int, height: Int, maxDimension: Int): Int {
        var inSampleSize = 1
        val halfHeight = height / 2
        val halfWidth = width / 2
        while (halfHeight / inSampleSize >= maxDimension || halfWidth / inSampleSize >= maxDimension) {
            inSampleSize *= 2
        }
        return inSampleSize.coerceAtLeast(1)
    }

    private fun readExifOrientation(bytes: ByteArray): Int {
        return runCatching {
            ByteArrayInputStream(bytes).use { stream ->
                ExifInterface(stream).getAttributeInt(
                    ExifInterface.TAG_ORIENTATION,
                    ExifInterface.ORIENTATION_NORMAL,
                )
            }
        }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
    }

    private fun buildExifOrientationMatrix(orientation: Int): Matrix? {
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.postRotate(90f)
                matrix.postScale(-1f, 1f)
            }

            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.postRotate(-90f)
                matrix.postScale(-1f, 1f)
            }

            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(-90f)
            else -> return null
        }
        return matrix
    }

    private fun applyExifOrientation(source: Bitmap, orientation: Int): Bitmap {
        val matrix = buildExifOrientationMatrix(orientation) ?: return source
        return runCatching {
            Bitmap.createBitmap(source, 0, 0, source.width, source.height, matrix, true)
        }.getOrDefault(source)
    }

    @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
    private object GainmapSupportApi34 {
        fun extractGainmapIfRequested(bitmap: Bitmap, preserveHdrGainMap: Boolean): Any? {
            if (!preserveHdrGainMap) return null
            return runCatching {
                if (!bitmap.hasGainmap()) return@runCatching null
                bitmap.gainmap
            }.getOrNull()
        }

        fun applyGainmap(
            target: Bitmap,
            sourceGainmap: Any?,
            preserveHdrGainMap: Boolean,
            orientationMatrix: Matrix?,
            didScale: Boolean,
            targetWidth: Int,
            targetHeight: Int,
        ): Boolean {
            if (!preserveHdrGainMap || sourceGainmap !is Gainmap) {
                runCatching { target.setGainmap(null) }
                return false
            }
            return runCatching {
                val baseContents = sourceGainmap.gainmapContents
                if (baseContents.isRecycled) return@runCatching false

                var workingContents = baseContents
                if (orientationMatrix != null) {
                    val rotated = Bitmap.createBitmap(
                        workingContents,
                        0,
                        0,
                        workingContents.width,
                        workingContents.height,
                        orientationMatrix,
                        true,
                    )
                    workingContents = rotated
                }
                if (didScale) {
                    val gmTargetW = max(1, (targetWidth / 2f).roundToInt())
                    val gmTargetH = max(1, (targetHeight / 2f).roundToInt())
                    if (workingContents.width > gmTargetW || workingContents.height > gmTargetH) {
                        val scaled = Bitmap.createScaledBitmap(workingContents, gmTargetW, gmTargetH, true)
                        if (scaled !== workingContents && workingContents !== baseContents) {
                            workingContents.recycle()
                        }
                        workingContents = scaled
                    }
                }

                val nextGainmap = if (workingContents === baseContents) {
                    sourceGainmap
                } else {
                    Gainmap(workingContents).apply {
                        val ratioMin = sourceGainmap.ratioMin
                        val ratioMax = sourceGainmap.ratioMax
                        val gamma = sourceGainmap.gamma
                        val epsilonSdr = sourceGainmap.epsilonSdr
                        val epsilonHdr = sourceGainmap.epsilonHdr
                        setRatioMin(ratioMin[0], ratioMin[1], ratioMin[2])
                        setRatioMax(ratioMax[0], ratioMax[1], ratioMax[2])
                        setGamma(gamma[0], gamma[1], gamma[2])
                        setEpsilonSdr(epsilonSdr[0], epsilonSdr[1], epsilonSdr[2])
                        setEpsilonHdr(epsilonHdr[0], epsilonHdr[1], epsilonHdr[2])
                        minDisplayRatioForHdrTransition = sourceGainmap.minDisplayRatioForHdrTransition
                        displayRatioForFullHdr = sourceGainmap.displayRatioForFullHdr
                    }
                }
                target.setGainmap(nextGainmap)
                target.hasGainmap()
            }.onFailure {
                runCatching { target.setGainmap(null) }
            }.getOrDefault(false)
        }
    }

    private fun normalizedFilename(original: String, ext: String): String {
        val leaf = original.substringAfterLast('/').substringAfterLast('\\')
        val stem = leaf.substringBeforeLast('.', leaf)
            .replace("\"", "_")
            .replace("\r", "")
            .replace("\n", "")
            .trim()
            .ifEmpty { "image" }
        return "$stem.$ext"
    }
}
