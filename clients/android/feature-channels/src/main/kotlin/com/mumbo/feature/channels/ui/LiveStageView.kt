package com.mumbo.feature.channels.ui

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AltRoute
import androidx.compose.material.icons.filled.AspectRatio
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.CloseFullscreen
import androidx.compose.material.icons.filled.LiveTv
import androidx.compose.material.icons.filled.OpenInFull
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.ScreenShare
import androidx.compose.material.icons.filled.Sensors
import androidx.compose.material.icons.filled.Speed
import androidx.compose.material.icons.filled.VolumeOff
import androidx.compose.material.icons.filled.VolumeUp
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.mumbo.core.network.LiveStream
import com.mumbo.core.network.LiveStreamSource
import com.mumbo.core.voice.LiveVideoTrackInfo
import com.mumbo.core.voice.StreamAudioOverride
import com.mumbo.core.voice.VideoQoSSnapshot
import java.util.Locale
import kotlin.math.roundToInt

/**
 * Compact `LIVE` / `LIVE 2` badge pill matching `docs/ui-reference/live-stage-whip/README.md` §3:
 * `#EB3845` capsule, 5dp white dot, bold tracked uppercase label.
 */
@Composable
fun LiveBadgePill(
    count: Int,
    modifier: Modifier = Modifier,
) {
    if (count <= 0) return
    val reducedMotion = rememberMochiReducedMotion()
    val label = if (count > 1) "LIVE $count" else "LIVE"
    val accessibility = if (count == 1) "1 live stream active" else "$count live streams active"

    Surface(
        shape = CircleShape,
        color = NeoMumbleTokens.LiveRed,
        modifier = modifier.semantics { contentDescription = accessibility },
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Box(
                modifier = Modifier
                    .size(5.dp)
                    .clip(CircleShape)
                    .background(Color.White),
            )
            AnimatedContent(
                targetState = label,
                transitionSpec = {
                    MumboMotionTokens.numericCountContentTransform(
                        reducedMotion = reducedMotion,
                        increasing = true,
                    )
                },
                label = "liveBadgeCount",
            ) { currentLabel ->
                Text(
                    text = currentLabel,
                    color = Color.White,
                    fontSize = 9.sp,
                    fontWeight = FontWeight.Bold,
                    letterSpacing = 0.3.sp,
                    maxLines = 1,
                    style = MaterialTheme.typography.labelSmall.copy(
                        fontFeatureSettings = "tnum",
                    ),
                )
            }
        }
    }
}

/**
 * Static/scroll-safe split-node routing badge faithfully replicating Apple's
 * `SplitNodeRoutingBadge` (`docs/ui-reference/distributed-media-nodes/README.md` §3).
 * Uses flat tinted fills and a 1dp hairline border with zero blur or AGSL shaders.
 */
@Composable
fun SplitNodeRoutingBadge(
    label: String,
    isError: Boolean = false,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val tint = if (isError) palette.warningOrange else palette.accentBlue
    val fill = tint.copy(alpha = 0.14f)
    val borderColor = tint.copy(alpha = 0.28f)
    val icon = if (isError) Icons.Default.Warning else Icons.Default.AltRoute
    val accessibility = if (isError) "Split Live-Stream node error: $label" else "Routed to $label"

    Surface(
        shape = CircleShape,
        color = fill,
        border = BorderStroke(1.dp, borderColor),
        modifier = modifier.semantics { contentDescription = accessibility },
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.5.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = tint,
                modifier = Modifier.size(11.dp),
            )
            Text(
                text = label,
                color = tint,
                fontSize = 10.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/**
 * Compact non-destructive banner shown when the secondary Live-Stream node (Node B) is
 * unavailable while primary Voice (Node A) remains connected.
 * Replicates `docs/ui-reference/distributed-media-nodes/screenshots/live-stage-stream-error-{light,dark}.png`.
 */
@Composable
internal fun SplitStreamErrorBanner(
    message: String,
    splitNodeBadgeLabel: String?,
    onRetry: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val bannerShape = glassRoundedShape(NeoMumbleTokens.LiveCardCornerRadius)
    val tintAlpha = if (palette.isDark) 0.14f else 0.10f

    Surface(
        shape = bannerShape,
        color = palette.glassSurface,
        border = BorderStroke(1.dp, palette.warningOrange.copy(alpha = 0.32f)),
        modifier = modifier
            .fillMaxWidth()
            .semantics {
                contentDescription = "Live-Stream node unavailable. Voice remains connected."
            },
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(palette.warningOrange.copy(alpha = tintAlpha))
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Icon(
                imageVector = Icons.Default.Warning,
                contentDescription = null,
                tint = palette.warningOrange,
                modifier = Modifier.size(18.dp),
            )
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Text(
                        text = "Live-Stream node unavailable",
                        fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                    if (!splitNodeBadgeLabel.isNullOrBlank()) {
                        SplitNodeRoutingBadge(
                            label = splitNodeBadgeLabel,
                            isError = true,
                        )
                    }
                }
                Text(
                    text = "Voice remains connected. $message",
                    fontSize = 11.sp,
                    color = palette.labelSecondary,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            if (onRetry != null) {
                Spacer(modifier = Modifier.width(2.dp))
                Button(
                    onClick = onRetry,
                    shape = RoundedCornerShape(8.dp),
                    colors = ButtonDefaults.buttonColors(
                        containerColor = palette.warningOrange,
                        contentColor = Color.White,
                    ),
                    contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp),
                    modifier = Modifier
                        .height(30.dp)
                        .semantics { contentDescription = "Retry Live-Stream node connection" },
                ) {
                    Text(
                        text = "Retry",
                        fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                    )
                }
            }
        }
    }
}

/**
 * Native Compose LiveStage viewer replicating `docs/ui-reference/live-stage-whip/README.md`
 * and Apple's `LiveStageView.swift` (on-demand Watch cards by default, up to 2 concurrent
 * stream switcher thumbnails, independent stream audio volume/mute, theatre/fullscreen modes,
 * and toggleable redacted QoS stats HUD).
 *
 * Video rendering is injected via [videoContent] so Compose previews and tests stay offline.
 */
@Composable
fun LiveStageView(
    channelName: String,
    streams: List<LiveStream>,
    liveVideoTracks: List<LiveVideoTrackInfo>,
    videoQoSByTrackSid: Map<String, VideoQoSSnapshot>,
    watchedStreamId: String?,
    subscribedStreamIds: Set<String>,
    streamAudioOverrideLookup: (String) -> StreamAudioOverride,
    isGlobalDeafened: Boolean,
    reducedMotion: Boolean,
    onWatchStream: (String) -> Unit,
    onStopWatchingStream: (String) -> Unit,
    onStreamVolumeChange: (String, Float) -> Unit,
    onStreamMuteChange: (String, Boolean) -> Unit,
    videoContent: (@Composable (trackSid: String, modifier: Modifier) -> Unit)? = null,
    voiceNodeBadgeLabel: String? = null,
    splitNodeBadgeLabel: String? = null,
    splitStreamErrorMessage: String? = null,
    onRetrySplitStream: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val cleanSplitError = splitStreamErrorMessage?.trim()?.takeIf { it.isNotEmpty() }
    val hasStageBanner = streams.isNotEmpty() || cleanSplitError != null
    var lastSplitError by remember { mutableStateOf("") }
    if (cleanSplitError != null) {
        lastSplitError = cleanSplitError
    }

    var isTheatreMode by remember { mutableStateOf(false) }
    var isFullscreen by remember { mutableStateOf(false) }
    var showStatsHud by remember { mutableStateOf(false) }

    val watchedStream = watchedStreamId?.let { id -> streams.firstOrNull { it.streamId == id } }
    val sizeModifier = if (reducedMotion) {
        Modifier
    } else {
        Modifier.animateContentSize(
            animationSpec = MumboMotionTokens.intSizeSpec(
                kind = MumboMotionTokenKind.BANNER_SLIDE,
                reducedMotion = false,
            ),
        )
    }

    AnimatedVisibility(
        visible = hasStageBanner,
        enter = MumboMotionTokens.bannerSlideEnter(
            fromTop = true,
            reducedMotion = reducedMotion,
        ),
        exit = MumboMotionTokens.bannerSlideExit(
            fromTop = true,
            reducedMotion = reducedMotion,
        ),
        modifier = modifier,
    ) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = NeoMumbleTokens.LiveOuterPadding, vertical = 6.dp)
            .then(sizeModifier),
        verticalArrangement = Arrangement.spacedBy(NeoMumbleTokens.LiveControlSpacing),
    ) {
        AnimatedVisibility(
            visible = cleanSplitError != null,
            enter = MumboMotionTokens.bannerSlideEnter(
                fromTop = true,
                reducedMotion = reducedMotion,
            ),
            exit = MumboMotionTokens.bannerSlideExit(
                fromTop = true,
                reducedMotion = reducedMotion,
            ),
        ) {
            SplitStreamErrorBanner(
                message = cleanSplitError ?: lastSplitError,
                splitNodeBadgeLabel = splitNodeBadgeLabel,
                onRetry = onRetrySplitStream,
            )
        }
        if (streams.isNotEmpty()) {
            AnimatedContent(
                targetState = watchedStream?.streamId,
                transitionSpec = { MumboMotionTokens.stateCrossfadeContentTransform(reducedMotion) },
                label = "liveStageFocus",
            ) { activeStreamId ->
                val resolvedWatched = activeStreamId?.let { id -> streams.firstOrNull { it.streamId == id } }
                if (resolvedWatched == null) {
                    OnDemandWatchShelf(
                        channelName = channelName,
                        streams = streams,
                        voiceNodeBadgeLabel = voiceNodeBadgeLabel,
                        splitNodeBadgeLabel = splitNodeBadgeLabel,
                        onWatchStream = onWatchStream,
                    )
                } else {
                    Column(verticalArrangement = Arrangement.spacedBy(NeoMumbleTokens.LiveControlSpacing)) {
                        val trackInfo = resolveTrackInfo(resolvedWatched, liveVideoTracks)
                        val trackSid = trackInfo?.trackSid ?: resolvedWatched.trackSid
                        val qos = trackSid?.let { videoQoSByTrackSid[it] }
                        val audioOverride = streamAudioOverrideLookup(resolvedWatched.streamId)
                        val stageHeight = if (isTheatreMode) {
                            NeoMumbleTokens.LiveTheatrePlayerHeight
                        } else {
                            NeoMumbleTokens.LiveInlinePlayerHeight
                        }

                        LiveStagePlayerCard(
                            stream = resolvedWatched,
                            trackSid = trackSid,
                            isSubscribed = resolvedWatched.streamId in subscribedStreamIds &&
                                (trackInfo?.isSubscribed != false),
                            qos = qos,
                            audioOverride = audioOverride,
                            isGlobalDeafened = isGlobalDeafened,
                            showStatsHud = showStatsHud,
                            isTheatreMode = isTheatreMode,
                            isFullscreen = false,
                            reducedMotion = reducedMotion,
                            voiceNodeBadgeLabel = voiceNodeBadgeLabel,
                            splitNodeBadgeLabel = splitNodeBadgeLabel,
                            onToggleStats = { showStatsHud = !showStatsHud },
                            onToggleTheatre = { isTheatreMode = !isTheatreMode },
                            onToggleFullscreen = { isFullscreen = true },
                            onClose = { onStopWatchingStream(resolvedWatched.streamId) },
                            onVolumeChange = { onStreamVolumeChange(resolvedWatched.streamId, it) },
                            onMuteChange = { onStreamMuteChange(resolvedWatched.streamId, it) },
                            videoContent = videoContent,
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(stageHeight),
                        )

                        // Secondary stream thumbnail switcher strip (up to 2+ streams).
                        val otherStreams = streams.filterNot { it.streamId == resolvedWatched.streamId }
                        if (otherStreams.isNotEmpty()) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .horizontalScroll(rememberScrollState()),
                                horizontalArrangement = Arrangement.spacedBy(NeoMumbleTokens.LiveControlSpacing),
                            ) {
                                otherStreams.forEach { secondary ->
                                    val isSecondarySubscribed = secondary.streamId in subscribedStreamIds
                                    SecondaryStreamThumbnailCard(
                                        stream = secondary,
                                        isSubscribed = isSecondarySubscribed,
                                        onClick = { onWatchStream(secondary.streamId) },
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    }

    if (isFullscreen && watchedStream != null) {
        val trackInfo = resolveTrackInfo(watchedStream, liveVideoTracks)
        val trackSid = trackInfo?.trackSid ?: watchedStream.trackSid
        val qos = trackSid?.let { videoQoSByTrackSid[it] }
        val audioOverride = streamAudioOverrideLookup(watchedStream.streamId)

        Dialog(
            onDismissRequest = { isFullscreen = false },
            properties = DialogProperties(
                usePlatformDefaultWidth = false,
                dismissOnBackPress = true,
            ),
        ) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color.Black)
                    .padding(12.dp),
            ) {
                LiveStagePlayerCard(
                    stream = watchedStream,
                    trackSid = trackSid,
                    isSubscribed = watchedStream.streamId in subscribedStreamIds &&
                        (trackInfo?.isSubscribed != false),
                    qos = qos,
                    audioOverride = audioOverride,
                    isGlobalDeafened = isGlobalDeafened,
                    showStatsHud = showStatsHud,
                    isTheatreMode = false,
                    isFullscreen = true,
                    reducedMotion = reducedMotion,
                    voiceNodeBadgeLabel = voiceNodeBadgeLabel,
                    splitNodeBadgeLabel = splitNodeBadgeLabel,
                    onToggleStats = { showStatsHud = !showStatsHud },
                    onToggleTheatre = {},
                    onToggleFullscreen = { isFullscreen = false },
                    onClose = {
                        isFullscreen = false
                        onStopWatchingStream(watchedStream.streamId)
                    },
                    onVolumeChange = { onStreamVolumeChange(watchedStream.streamId, it) },
                    onMuteChange = { onStreamMuteChange(watchedStream.streamId, it) },
                    videoContent = videoContent,
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }
    }
}

@Composable
private fun OnDemandWatchShelf(
    channelName: String,
    streams: List<LiveStream>,
    voiceNodeBadgeLabel: String?,
    splitNodeBadgeLabel: String?,
    onWatchStream: (String) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shelfShape = glassRoundedShape(NeoMumbleTokens.LiveStageCornerRadius)

    Surface(
        shape = shelfShape,
        color = palette.glassSurface,
        border = palette.glassBorderStroke(),
        modifier = Modifier
            .fillMaxWidth()
            .neoGlassShadow(palette, shelfShape, elevation = 4.dp)
            .glassSpecularRim(palette, shelfShape),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(12.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
                val isCompact = maxWidth < 460.dp
                Column(
                    modifier = Modifier.fillMaxWidth(),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        LiveBadgePill(count = streams.size)
                        Text(
                            text = "${streams.size} live in $channelName",
                            style = MaterialTheme.typography.labelLarge,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = if (isCompact) Modifier.weight(1f) else Modifier.weight(1f, fill = false),
                        )
                        if (!isCompact) {
                            if (!splitNodeBadgeLabel.isNullOrBlank()) {
                                SplitNodeRoutingBadge(label = splitNodeBadgeLabel)
                            } else if (!voiceNodeBadgeLabel.isNullOrBlank()) {
                                Surface(
                                    shape = CircleShape,
                                    color = palette.countBadgeBackground,
                                ) {
                                    Text(
                                        text = voiceNodeBadgeLabel,
                                        fontSize = 10.sp,
                                        fontWeight = FontWeight.Medium,
                                        color = palette.labelSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.5.dp),
                                    )
                                }
                            }
                            Spacer(modifier = Modifier.weight(1f))
                        }
                        Text(
                            text = if (isCompact) "Tap Watch" else "On-demand · tap Watch",
                            style = MaterialTheme.typography.labelSmall,
                            color = palette.labelSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    if (isCompact && (!splitNodeBadgeLabel.isNullOrBlank() || !voiceNodeBadgeLabel.isNullOrBlank())) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            if (!splitNodeBadgeLabel.isNullOrBlank()) {
                                SplitNodeRoutingBadge(label = splitNodeBadgeLabel)
                            }
                            if (!voiceNodeBadgeLabel.isNullOrBlank() && splitNodeBadgeLabel.isNullOrBlank()) {
                                Surface(
                                    shape = CircleShape,
                                    color = palette.countBadgeBackground,
                                ) {
                                    Text(
                                        text = voiceNodeBadgeLabel,
                                        fontSize = 10.sp,
                                        fontWeight = FontWeight.Medium,
                                        color = palette.labelSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.5.dp),
                                    )
                                }
                            }
                        }
                    }
                }
            }

            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(NeoMumbleTokens.LiveControlSpacing),
            ) {
                streams.forEach { stream ->
                    OnDemandWatchCard(
                        stream = stream,
                        onWatch = { onWatchStream(stream.streamId) },
                    )
                }
            }
        }
    }
}

@Composable
private fun OnDemandWatchCard(
    stream: LiveStream,
    onWatch: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val cardShape = glassRoundedShape(NeoMumbleTokens.LiveCardCornerRadius)
    val iconTint = if (stream.source == LiveStreamSource.WHIP) {
        palette.accentPurple
    } else {
        palette.accentBlue
    }
    val sourceIcon = if (stream.source == LiveStreamSource.WHIP) {
        Icons.Default.Sensors
    } else {
        Icons.Default.ScreenShare
    }
    val subtitleText = buildString {
        append(stream.source.displayName)
        stream.preset?.let { preset ->
            append(" · ")
            append(preset.shortLabel)
        }
    }

    Surface(
        shape = cardShape,
        color = palette.glassElevated,
        border = palette.glassBorderStroke(),
        modifier = Modifier
            .widthIn(min = 216.dp, max = 280.dp)
            .glassSpecularRim(palette, cardShape)
            .clickable(onClick = onWatch),
    ) {
        Row(
            modifier = Modifier.padding(10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(width = 48.dp, height = 38.dp)
                    .clip(RoundedCornerShape(8.dp))
                    .background(iconTint.copy(alpha = if (palette.isDark) 0.24f else 0.14f)),
            ) {
                Icon(
                    imageVector = sourceIcon,
                    contentDescription = null,
                    tint = iconTint,
                    modifier = Modifier.size(20.dp),
                )
            }
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                Text(
                    text = stream.displayTitle,
                    style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = subtitleText,
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Surface(
                shape = RoundedCornerShape(8.dp),
                color = palette.countBadgeBackground,
                modifier = Modifier
                    .clickable(onClick = onWatch)
                    .semantics { contentDescription = "Watch ${stream.displayTitle}" },
            ) {
                Text(
                    text = "Watch",
                    fontSize = 12.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
                )
            }
        }
    }
}

@Composable
private fun LiveStagePlayerCard(
    stream: LiveStream,
    trackSid: String?,
    isSubscribed: Boolean,
    qos: VideoQoSSnapshot?,
    audioOverride: StreamAudioOverride,
    isGlobalDeafened: Boolean,
    showStatsHud: Boolean,
    isTheatreMode: Boolean,
    isFullscreen: Boolean,
    reducedMotion: Boolean,
    voiceNodeBadgeLabel: String? = null,
    splitNodeBadgeLabel: String? = null,
    onToggleStats: () -> Unit,
    onToggleTheatre: () -> Unit,
    onToggleFullscreen: () -> Unit,
    onClose: () -> Unit,
    onVolumeChange: (Float) -> Unit,
    onMuteChange: (Boolean) -> Unit,
    videoContent: (@Composable (trackSid: String, modifier: Modifier) -> Unit)?,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val stageShape = glassRoundedShape(NeoMumbleTokens.LiveStageCornerRadius)
    val preset = stream.preset
    val resolutionLabel = when {
        qos?.width != null && qos.height != null -> "${qos.height}p${qos.fps ?: ""}"
        preset != null -> preset.shortLabel
        else -> null
    }
    val effectiveMuted = audioOverride.isMuted || isGlobalDeafened
    val displayPercent = if (effectiveMuted) 0 else (audioOverride.volume * 100f).roundToInt()

    Box(
        modifier = modifier
            .clip(stageShape)
            .background(
                Brush.linearGradient(
                    colors = listOf(
                        Color(0xFF161D2C),
                        Color(0xFF0E1320),
                    ),
                ),
            )
            .border(1.dp, palette.glassBorder, stageShape),
    ) {
        // Video surface (injected renderer lambda) or clean placeholder.
        if (isSubscribed && trackSid != null && videoContent != null) {
            videoContent(trackSid, Modifier.fillMaxSize())
        } else {
            Column(
                modifier = Modifier.align(Alignment.Center),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(
                    imageVector = if (isSubscribed) Icons.Default.LiveTv else Icons.Default.PlayArrow,
                    contentDescription = null,
                    tint = Color.White.copy(alpha = 0.80f),
                    modifier = Modifier.size(38.dp),
                )
                Text(
                    text = if (isSubscribed) "Waiting for video frames…" else "Live Preview",
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = FontWeight.Medium,
                    color = Color.White.copy(alpha = 0.85f),
                )
            }
        }

        // Top-left header pill
        Surface(
            shape = CircleShape,
            color = Color.Black.copy(alpha = 0.55f),
            border = BorderStroke(1.dp, Color.White.copy(alpha = 0.14f)),
            modifier = Modifier
                .align(Alignment.TopStart)
                .padding(10.dp)
                .widthIn(max = 260.dp)
                .darkOverlaySpecularRim(CircleShape),
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Box(
                    modifier = Modifier
                        .size(7.dp)
                        .clip(CircleShape)
                        .background(NeoMumbleTokens.LiveRed),
                )
                Text(
                    text = stream.source.displayName.uppercase(Locale.US),
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White,
                    letterSpacing = 0.4.sp,
                )
                Text(
                    text = stream.displayTitle,
                    fontSize = 12.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = Color.White,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                resolutionLabel?.let { badge ->
                    Text(
                        text = badge,
                        fontSize = 10.sp,
                        color = Color.White.copy(alpha = 0.78f),
                        style = MaterialTheme.typography.labelSmall.copy(
                            fontFeatureSettings = "tnum",
                        ),
                    )
                }
                if (!splitNodeBadgeLabel.isNullOrBlank()) {
                    Surface(
                        shape = CircleShape,
                        color = NeoMumbleTokens.LiveCyanAccent.copy(alpha = 0.18f),
                    ) {
                        Text(
                            text = splitNodeBadgeLabel,
                            fontSize = 9.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = NeoMumbleTokens.LiveCyanAccent,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                        )
                    }
                }
            }
        }

        // Top-right stage controls pill
        Surface(
            shape = CircleShape,
            color = Color.Black.copy(alpha = 0.55f),
            border = BorderStroke(1.dp, Color.White.copy(alpha = 0.14f)),
            modifier = Modifier
                .align(Alignment.TopEnd)
                .padding(10.dp)
                .darkOverlaySpecularRim(CircleShape),
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 4.dp, vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                IconButton(
                    onClick = onToggleStats,
                    modifier = Modifier.size(30.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.Speed,
                        contentDescription = if (showStatsHud) "Hide stream stats" else "Show stream stats",
                        tint = if (showStatsHud) NeoMumbleTokens.LiveCyanAccent else Color.White,
                        modifier = Modifier.size(16.dp),
                    )
                }
                if (!isFullscreen) {
                    IconButton(
                        onClick = onToggleTheatre,
                        modifier = Modifier.size(30.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.AspectRatio,
                            contentDescription = if (isTheatreMode) "Exit Theatre Mode" else "Enter Theatre Mode",
                            tint = if (isTheatreMode) palette.accentBlue else Color.White,
                            modifier = Modifier.size(16.dp),
                        )
                    }
                }
                IconButton(
                    onClick = onToggleFullscreen,
                    modifier = Modifier.size(30.dp),
                ) {
                    Icon(
                        imageVector = if (isFullscreen) Icons.Default.CloseFullscreen else Icons.Default.OpenInFull,
                        contentDescription = if (isFullscreen) "Exit Fullscreen" else "Open Fullscreen",
                        tint = Color.White,
                        modifier = Modifier.size(16.dp),
                    )
                }
                IconButton(
                    onClick = onClose,
                    modifier = Modifier.size(30.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.Close,
                        contentDescription = "Stop watching ${stream.displayTitle}",
                        tint = Color.White,
                        modifier = Modifier.size(16.dp),
                    )
                }
            }
        }

        // Bottom-left toggleable QoS Stats HUD
        AnimatedVisibility(
            visible = showStatsHud,
            enter = fadeIn(if (reducedMotion) tween(0) else tween(140)),
            exit = fadeOut(if (reducedMotion) tween(0) else tween(120)),
            modifier = Modifier
                .align(Alignment.BottomStart)
                .padding(start = 10.dp, bottom = 52.dp),
        ) {
            VideoQoSHud(
                qos = qos,
                voiceNodeBadgeLabel = voiceNodeBadgeLabel,
                splitNodeBadgeLabel = splitNodeBadgeLabel,
            )
        }

        // Bottom-right independent stream audio pill (0–200% + mute toggle)
        Surface(
            shape = CircleShape,
            color = Color.Black.copy(alpha = 0.58f),
            border = BorderStroke(1.dp, Color.White.copy(alpha = 0.14f)),
            modifier = Modifier
                .align(Alignment.BottomEnd)
                .padding(10.dp)
                .darkOverlaySpecularRim(CircleShape),
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                IconButton(
                    onClick = { onMuteChange(!audioOverride.isMuted) },
                    modifier = Modifier.size(28.dp),
                ) {
                    Icon(
                        imageVector = if (effectiveMuted) Icons.Default.VolumeOff else Icons.Default.VolumeUp,
                        contentDescription = if (effectiveMuted) {
                            "Unmute stream audio for ${stream.displayTitle}"
                        } else {
                            "Mute stream audio for ${stream.displayTitle}"
                        },
                        tint = if (effectiveMuted) NeoMumbleTokens.LiveRed else Color.White,
                        modifier = Modifier.size(16.dp),
                    )
                }
                Slider(
                    value = audioOverride.volume.coerceIn(
                        StreamAudioOverride.MIN_VOLUME,
                        StreamAudioOverride.MAX_VOLUME,
                    ),
                    onValueChange = onVolumeChange,
                    valueRange = StreamAudioOverride.MIN_VOLUME..StreamAudioOverride.MAX_VOLUME,
                    colors = SliderDefaults.colors(
                        thumbColor = Color.White,
                        activeTrackColor = Color.White,
                        inactiveTrackColor = Color.White.copy(alpha = 0.28f),
                    ),
                    modifier = Modifier
                        .width(88.dp)
                        .height(24.dp)
                        .semantics {
                            contentDescription = "Stream audio volume for ${stream.displayTitle}"
                        },
                )
                Text(
                    text = "$displayPercent%",
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Medium,
                    color = Color.White,
                    style = MaterialTheme.typography.labelSmall.copy(
                        fontFeatureSettings = "tnum",
                    ),
                    modifier = Modifier.widthIn(min = 34.dp),
                )
            }
        }
    }
}

@Composable
private fun VideoQoSHud(
    qos: VideoQoSSnapshot?,
    voiceNodeBadgeLabel: String? = null,
    splitNodeBadgeLabel: String? = null,
) {
    val hudShape = glassRoundedShape(NeoMumbleTokens.LiveStatsHudCornerRadius)
    val resText = if (qos?.width != null && qos.height != null) "${qos.width}×${qos.height}" else "—"
    val fpsText = qos?.fps?.toString() ?: "—"
    val bitrateText = qos?.bitrateKbps?.let { kbps ->
        if (kbps >= 1000.0) String.format(Locale.US, "%.1f Mbps", kbps / 1000.0)
        else String.format(Locale.US, "%.0f kbps", kbps)
    } ?: "—"
    val lossText = qos?.packetLossRatio?.let { String.format(Locale.US, "%.1f%%", it * 100.0) } ?: "—"
    val jitterText = qos?.jitterMs?.let { String.format(Locale.US, "%.1f ms", it) } ?: "—"
    val rttText = qos?.rttMs?.let { String.format(Locale.US, "%.0f ms", it) } ?: "—"
    val layerText = qos?.layer ?: "—"
    val codecLabel = qos?.codec?.let { "VIDEO/$it" } ?: "VIDEO"

    Surface(
        shape = hudShape,
        color = Color.Black.copy(alpha = 0.66f),
        border = BorderStroke(1.dp, Color.White.copy(alpha = 0.14f)),
        modifier = Modifier.darkOverlaySpecularRim(hudShape),
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Text(
                    text = "STREAM STATS",
                    fontSize = 9.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White.copy(alpha = 0.72f),
                    letterSpacing = 0.4.sp,
                )
                Text(
                    text = codecLabel,
                    fontSize = 9.sp,
                    fontWeight = FontWeight.Bold,
                    color = NeoMumbleTokens.LiveCyanAccent,
                )
            }
            if (!splitNodeBadgeLabel.isNullOrBlank() || !voiceNodeBadgeLabel.isNullOrBlank()) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    if (!voiceNodeBadgeLabel.isNullOrBlank()) {
                        StatsMetricCell(label = "VOICE", value = voiceNodeBadgeLabel.removePrefix("Voice · "))
                    }
                    if (!splitNodeBadgeLabel.isNullOrBlank()) {
                        StatsMetricCell(label = "STREAM", value = splitNodeBadgeLabel.removePrefix("Stream · "))
                    }
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                StatsMetricCell(label = "RES", value = resText)
                StatsMetricCell(label = "FPS", value = fpsText)
                StatsMetricCell(label = "BITRATE", value = bitrateText)
            }
            Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                StatsMetricCell(label = "LOSS", value = lossText)
                StatsMetricCell(label = "JITTER", value = jitterText)
                StatsMetricCell(label = "RTT", value = rttText)
                StatsMetricCell(label = "LAYER", value = layerText)
            }
        }
    }
}

@Composable
private fun StatsMetricCell(
    label: String,
    value: String,
) {
    Column(verticalArrangement = Arrangement.spacedBy(1.dp)) {
        Text(
            text = label,
            fontSize = 8.sp,
            fontWeight = FontWeight.SemiBold,
            color = Color.White.copy(alpha = 0.60f),
        )
        Text(
            text = value,
            fontSize = 11.sp,
            fontWeight = FontWeight.SemiBold,
            color = Color.White,
            style = MaterialTheme.typography.labelSmall.copy(
                fontFeatureSettings = "tnum",
            ),
        )
    }
}

@Composable
private fun SecondaryStreamThumbnailCard(
    stream: LiveStream,
    isSubscribed: Boolean,
    onClick: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(NeoMumbleTokens.LiveThumbnailCornerRadius)
    val sourceIcon = if (stream.source == LiveStreamSource.WHIP) {
        Icons.Default.Sensors
    } else {
        Icons.Default.ScreenShare
    }

    Box(
        modifier = Modifier
            .size(
                width = NeoMumbleTokens.LiveThumbnailWidth,
                height = NeoMumbleTokens.LiveThumbnailHeight,
            )
            .clip(shape)
            .background(
                if (palette.isDark) Color(0xFF262629) else Color(0xFFE5E5EA),
            )
            .border(1.dp, palette.glassBorder, shape)
            .glassSpecularRim(palette, shape)
            .clickable(onClick = onClick)
            .semantics { contentDescription = "Watch ${stream.displayTitle}" },
    ) {
        Column(
            modifier = Modifier.align(Alignment.Center),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Icon(
                imageVector = sourceIcon,
                contentDescription = null,
                tint = palette.labelSecondary,
                modifier = Modifier.size(16.dp),
            )
            Text(
                text = if (isSubscribed) "Switch" else "Watch",
                fontSize = 10.sp,
                fontWeight = FontWeight.SemiBold,
                color = palette.labelSecondary,
            )
        }

        Surface(
            shape = CircleShape,
            color = Color.Black.copy(alpha = 0.72f),
            modifier = Modifier
                .align(Alignment.BottomStart)
                .padding(5.dp),
        ) {
            Text(
                text = "${stream.source.displayName.uppercase(Locale.US)} ${stream.displayTitle}",
                fontSize = 9.sp,
                fontWeight = FontWeight.SemiBold,
                color = Color.White,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
            )
        }
    }
}

private fun Modifier.darkOverlaySpecularRim(shape: Shape): Modifier = this.border(
    width = NeoMumbleTokens.GlassSpecularStrokeWidth,
    brush = Brush.verticalGradient(
        0.0f to Color.White.copy(alpha = 0.24f),
        0.45f to Color.Transparent,
    ),
    shape = shape,
)

private fun resolveTrackInfo(
    stream: LiveStream,
    liveVideoTracks: List<LiveVideoTrackInfo>,
): LiveVideoTrackInfo? {
    val explicitSid = stream.trackSid?.takeIf { it.isNotBlank() }
    if (explicitSid != null) {
        liveVideoTracks.firstOrNull { it.trackSid == explicitSid }?.let { return it }
    }
    return liveVideoTracks.firstOrNull { it.participantIdentity == stream.participantIdentity }
}
