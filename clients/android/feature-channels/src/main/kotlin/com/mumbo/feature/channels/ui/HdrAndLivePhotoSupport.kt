package com.mumbo.feature.channels.ui

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.content.pm.ActivityInfo
import android.graphics.Bitmap
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.os.Build
import android.view.Surface
import android.view.TextureView
import android.view.Window
import androidx.annotation.RequiresApi
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Adjust
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.VolumeOff
import androidx.compose.material.icons.filled.VolumeUp
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.DialogWindowProvider
import java.io.File

/**
 * Safely checks whether [bitmap] carries an Ultra HDR gain map on API 34+ (Android 14+).
 * Always returns `false` on API 24–33.
 */
internal fun bitmapHasGainmap(bitmap: Bitmap?): Boolean {
    if (bitmap == null) return false
    return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
        HdrGainmapApi34.hasGainmap(bitmap)
    } else {
        false
    }
}

@RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
private object HdrGainmapApi34 {
    fun hasGainmap(bitmap: Bitmap): Boolean = runCatching { bitmap.hasGainmap() }.getOrDefault(false)
}

/**
 * Checks whether the current [Window] / display supports HDR output on API 34+.
 * Always returns `false` on API 24–33.
 */
internal fun isDisplayHdrCapable(context: Context, window: Window?): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return false
    return runCatching {
        val configHdr = context.resources.configuration.isScreenHdr
        if (configHdr) return@runCatching true
        val display = if (window != null) {
            window.decorView.display
        } else {
            context.findActivity()?.window?.decorView?.display
        }
        display?.isHdr == true
    }.getOrDefault(false)
}

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}

/**
 * Switches the enclosing dialog or activity window's `colorMode` to `ActivityInfo.COLOR_MODE_HDR`
 * while displaying Ultra HDR content on API 34+, and deterministically restores the prior
 * `colorMode` in [DisposableEffect.onDispose]. Safe no-op on API 24–33 or non-HDR displays.
 */
@Composable
internal fun HdrWindowColorModeEffect(enableHdr: Boolean) {
    val view = LocalView.current
    val context = LocalContext.current
    DisposableEffect(view, context, enableHdr) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            return@DisposableEffect onDispose {}
        }
        val window = (view.parent as? DialogWindowProvider)?.window ?: context.findActivity()?.window
        if (window == null) {
            return@DisposableEffect onDispose {}
        }
        val previousColorMode = window.colorMode
        if (enableHdr && isDisplayHdrCapable(context, window)) {
            runCatching { window.colorMode = ActivityInfo.COLOR_MODE_HDR }
        }
        onDispose {
            runCatching { window.colorMode = previousColorMode }
        }
    }
}

/**
 * Translucent `LIVE` pill badge matching `docs/ui-reference/hdr-and-live-photos/README.md`:
 * `Black@0.56f` scrim + `0.75.dp` `White@0.28f` border (WCAG AA >= 4.94:1 over `#FFFFFF`).
 */
@Composable
internal fun LivePhotoBadgePill(
    isPlaying: Boolean,
    compact: Boolean,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    Surface(
        shape = g2CapsuleShape(),
        color = palette.hdrLiveBadgeBg,
        border = BorderStroke(
            width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
            color = palette.hdrLiveBadgeBorder,
        ),
        modifier = modifier
            .semantics {
                contentDescription = if (isPlaying) "Live Photo playing" else "Live Photo"
            },
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(if (compact) 3.dp else 3.5.dp),
            modifier = Modifier.padding(
                horizontal = if (compact) 6.dp else 7.5.dp,
                vertical = if (compact) 2.5.dp else 3.5.dp,
            ),
        ) {
            Icon(
                imageVector = if (isPlaying) Icons.Default.PlayArrow else Icons.Default.Adjust,
                contentDescription = null,
                tint = Color.White,
                modifier = Modifier.size(if (compact) 10.5.dp else 12.dp),
            )
            Text(
                text = "LIVE",
                color = Color.White,
                fontSize = if (compact) 9.sp else 10.sp,
                fontWeight = FontWeight.Bold,
                letterSpacing = 0.3.sp,
                maxLines = 1,
            )
        }
    }
}

/**
 * Subtle `HDR` pill badge matching `docs/ui-reference/hdr-and-live-photos/README.md`:
 * `Black@0.56f` scrim + `0.75.dp` `White@0.28f` border (WCAG AA >= 4.94:1 over `#FFFFFF`).
 */
@Composable
internal fun HdrBadgePill(
    compact: Boolean,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    Surface(
        shape = g2CapsuleShape(),
        color = palette.hdrLiveBadgeBg,
        border = BorderStroke(
            width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
            color = palette.hdrLiveBadgeBorder,
        ),
        modifier = modifier
            .semantics { contentDescription = "HDR" },
    ) {
        Text(
            text = "HDR",
            color = Color.White,
            fontSize = if (compact) 8.5.sp else 9.5.sp,
            fontWeight = FontWeight.Bold,
            letterSpacing = 0.4.sp,
            maxLines = 1,
            modifier = Modifier.padding(
                horizontal = if (compact) 5.5.dp else 6.5.dp,
                vertical = if (compact) 2.5.dp else 3.5.dp,
            ),
        )
    }
}

/**
 * Circular audio mute/unmute toggle shown while a Live Photo companion video plays.
 * `Black@0.58f` scrim + `0.75.dp` `White@0.28f` border (WCAG AA >= 5.32:1 over `#FFFFFF`).
 */
@Composable
internal fun LivePhotoAudioToggleButton(
    isMuted: Boolean,
    isChinese: Boolean,
    compact: Boolean,
    onToggle: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val diameter = if (compact) 22.dp else 26.dp
    val iconSize = if (compact) 11.dp else 13.dp
    val label = IMessageChatPresentation.liveAudioToggleContentDescription(isMuted, isChinese)
    Surface(
        shape = g2CapsuleShape(),
        color = palette.liveAudioToggleBg,
        border = BorderStroke(
            width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
            color = palette.liveAudioToggleBorder,
        ),
        modifier = modifier
            .size(diameter)
            .clip(g2CapsuleShape())
            .clickable(onClick = onToggle)
            .semantics { contentDescription = label },
    ) {
        Box(contentAlignment = Alignment.Center) {
            Icon(
                imageVector = if (isMuted) Icons.Default.VolumeOff else Icons.Default.VolumeUp,
                contentDescription = null,
                tint = Color.White,
                modifier = Modifier.size(iconSize),
            )
        }
    }
}

/**
 * Calm expired-media placeholder card (`HTTP 410 Gone` / `attachment_expired`) replicating
 * `MumboExpiredMediaPlaceholderView` from `docs/ui-reference/hdr-and-live-photos/README.md`:
 * zero broken image icon, zero spinner, zero Retry button, WCAG AA contrast in Light & Dark.
 */
@Composable
internal fun ExpiredMediaPlaceholderCard(
    compact: Boolean,
    retentionSeconds: Long?,
    isChinese: Boolean,
    cornerRadius: Dp,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val shape = RoundedCornerShape(cornerRadius)
    val title = IMessageChatPresentation.expiredMediaTitle(isChinese)
    val retentionLine = if (compact) {
        null
    } else {
        IMessageChatPresentation.formatRetentionLabel(retentionSeconds, isChinese)
    }
    val combinedDescription = if (retentionLine != null) "$title. $retentionLine" else title

    Box(
        contentAlignment = Alignment.Center,
        modifier = modifier
            .fillMaxSize()
            .clip(shape)
            .background(palette.expiredMediaBg)
            .border(
                width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                color = palette.expiredMediaBorder,
                shape = shape,
            )
            .semantics(mergeDescendants = true) {
                contentDescription = combinedDescription
            },
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(if (compact) 4.dp else 6.dp),
            modifier = Modifier.padding(if (compact) 8.dp else 14.dp),
        ) {
            Icon(
                imageVector = Icons.Default.History,
                contentDescription = null,
                tint = palette.expiredMediaIcon,
                modifier = Modifier.size(if (compact) 18.dp else 22.dp),
            )
            Text(
                text = title,
                color = palette.expiredMediaTitle,
                fontSize = if (compact) 11.sp else 12.sp,
                fontWeight = FontWeight.SemiBold,
                textAlign = TextAlign.Center,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
            )
            if (retentionLine != null) {
                Text(
                    text = retentionLine,
                    color = palette.expiredMediaCaption,
                    fontSize = 10.5.sp,
                    textAlign = TextAlign.Center,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

private class LiveVideoPlayerHolder(
    var player: MediaPlayer? = null,
    var surface: Surface? = null,
    var released: Boolean = false,
) {
    fun updateVolume(muted: Boolean) {
        val p = player ?: return
        if (!released) {
            val vol = if (muted) 0f else 1f
            runCatching { p.setVolume(vol, vol) }
        }
    }

    fun release() {
        released = true
        val p = player
        player = null
        if (p != null) {
            runCatching { p.setOnPreparedListener(null) }
            runCatching { p.setOnCompletionListener(null) }
            runCatching { p.setOnErrorListener(null) }
            runCatching {
                if (p.isPlaying) {
                    p.stop()
                }
            }
            runCatching { p.reset() }
            runCatching { p.release() }
        }
        val s = surface
        surface = null
        if (s != null) {
            runCatching { s.release() }
        }
    }
}

/**
 * Native Android platform video surface (`TextureView` + `MediaPlayer`, zero third-party deps)
 * for local `0600` Live Photo companion video files.
 *
 * - Uses `USAGE_MEDIA` audio attributes (never touches LiveKit voice capture/routing).
 * - Releases `MediaPlayer` and `Surface` deterministically on surface destroy, release, or dispose.
 * - Invokes [onError] so callers fall back cleanly to the still image if codecs are unavailable.
 */
@Composable
internal fun LivePhotoVideoSurface(
    videoFile: File,
    muted: Boolean,
    centerCrop: Boolean,
    loop: Boolean = false,
    replayToken: Int = 0,
    onCompleted: () -> Unit = {},
    onError: () -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val holder = remember(videoFile.absolutePath, replayToken) { LiveVideoPlayerHolder() }
    val lifecycleOwner = LocalLifecycleOwner.current
    val currentMuted by rememberUpdatedState(muted)
    val currentOnCompleted by rememberUpdatedState(onCompleted)
    val currentOnError by rememberUpdatedState(onError)

    LaunchedEffect(holder, muted) {
        holder.updateVolume(muted)
    }

    // Release MediaPlayer immediately when the host lifecycle pauses/stops (backgrounded).
    DisposableEffect(lifecycleOwner, holder) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE || event == Lifecycle.Event.ON_STOP) {
                holder.release()
                currentOnCompleted()
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
        }
    }

    DisposableEffect(holder) {
        onDispose {
            holder.release()
        }
    }

    AndroidView(
        modifier = modifier,
        factory = { ctx ->
            TextureView(ctx).apply {
                isOpaque = false
                surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                    override fun onSurfaceTextureAvailable(
                        surfaceTexture: SurfaceTexture,
                        width: Int,
                        height: Int,
                    ) {
                        startPlayback(
                            textureView = this@apply,
                            surfaceTexture = surfaceTexture,
                            holder = holder,
                            videoFile = videoFile,
                            getMuted = { currentMuted },
                            centerCrop = centerCrop,
                            loop = loop,
                            onCompleted = { currentOnCompleted() },
                            onError = { currentOnError() },
                        )
                    }

                    override fun onSurfaceTextureSizeChanged(
                        surfaceTexture: SurfaceTexture,
                        width: Int,
                        height: Int,
                    ) {
                        val p = holder.player ?: return
                        if (!holder.released) {
                            runCatching {
                                applyVideoTransform(
                                    textureView = this@apply,
                                    videoWidth = p.videoWidth,
                                    videoHeight = p.videoHeight,
                                    centerCrop = centerCrop,
                                )
                            }
                        }
                    }

                    override fun onSurfaceTextureDestroyed(surfaceTexture: SurfaceTexture): Boolean {
                        holder.release()
                        return true
                    }

                    override fun onSurfaceTextureUpdated(surfaceTexture: SurfaceTexture) = Unit
                }
            }
        },
        update = {
            holder.updateVolume(currentMuted)
        },
        onRelease = { view ->
            view.surfaceTextureListener = null
            holder.release()
        },
    )
}

private fun startPlayback(
    textureView: TextureView,
    surfaceTexture: SurfaceTexture,
    holder: LiveVideoPlayerHolder,
    videoFile: File,
    getMuted: () -> Boolean,
    centerCrop: Boolean,
    loop: Boolean,
    onCompleted: () -> Unit,
    onError: () -> Unit,
) {
    if (!videoFile.isFile) {
        onError()
        return
    }
    holder.release()
    holder.released = false

    val surface = runCatching { Surface(surfaceTexture) }.getOrNull()
    if (surface == null) {
        onError()
        return
    }
    holder.surface = surface

    val player = MediaPlayer()
    holder.player = player

    val initOk = runCatching {
        player.setAudioAttributes(
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                .build(),
        )
        player.setSurface(surface)
        player.isLooping = loop
        val vol = if (getMuted()) 0f else 1f
        player.setVolume(vol, vol)
        player.setDataSource(videoFile.absolutePath)
        player.setOnPreparedListener { mp ->
            if (holder.released) return@setOnPreparedListener
            runCatching {
                applyVideoTransform(
                    textureView = textureView,
                    videoWidth = mp.videoWidth,
                    videoHeight = mp.videoHeight,
                    centerCrop = centerCrop,
                )
                val v = if (getMuted()) 0f else 1f
                mp.setVolume(v, v)
                mp.start()
            }.onFailure {
                holder.release()
                onError()
            }
        }
        player.setOnCompletionListener {
            if (!loop && !holder.released) {
                onCompleted()
            }
        }
        player.setOnErrorListener { _, _, _ ->
            holder.release()
            onError()
            true
        }
        player.prepareAsync()
        true
    }.getOrDefault(false)

    if (!initOk) {
        holder.release()
        onError()
    }
}

private fun applyVideoTransform(
    textureView: TextureView,
    videoWidth: Int,
    videoHeight: Int,
    centerCrop: Boolean,
) {
    val viewW = textureView.width.toFloat()
    val viewH = textureView.height.toFloat()
    if (viewW <= 0f || viewH <= 0f || videoWidth <= 0 || videoHeight <= 0) return

    val videoAspect = videoWidth.toFloat() / videoHeight.toFloat()
    val viewAspect = viewW / viewH
    val scaleX: Float
    val scaleY: Float
    if (centerCrop) {
        if (videoAspect > viewAspect) {
            scaleX = videoAspect / viewAspect
            scaleY = 1f
        } else {
            scaleX = 1f
            scaleY = viewAspect / videoAspect
        }
    } else {
        if (videoAspect > viewAspect) {
            scaleX = 1f
            scaleY = viewAspect / videoAspect
        } else {
            scaleX = videoAspect / viewAspect
            scaleY = 1f
        }
    }
    val matrix = Matrix()
    matrix.setScale(scaleX, scaleY, viewW / 2f, viewH / 2f)
    textureView.setTransform(matrix)
}
