package com.mumbo.feature.channels.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Message
import androidx.compose.material.icons.filled.Block
import androidx.compose.material.icons.filled.Tune
import androidx.compose.material3.Button
import com.mumbo.core.network.preferredDisplayHandle
import com.mumbo.core.network.preferredDisplayLabel
import androidx.compose.material3.Button
import com.mumbo.core.network.preferredDisplayHandle
import com.mumbo.core.network.preferredDisplayLabelDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Popup
import androidx.compose.ui.window.PopupPositionProvider
import androidx.compose.ui.window.PopupProperties
import com.mumbo.core.network.UserProfile
import com.mumbo.feature.channels.ReadReceiptPolicy
import kotlinx.coroutines.CancellationException
import kotlin.math.roundToInt

/** The user whose profile is open. [anchorInWindow] places the tablet popup at the tapped pill. */
data class ProfileInspectorTarget(
    val identity: String,
    val displayName: String,
    val anchorInWindow: Rect? = null,
)

/**
 * Profile inspector matching Apple's `UserProfileInspectorPopover`: avatar, name, badges, bio, and
 * Message, Audio, and Ignore actions. Shows an anchored popup when [ProfileInspectorTarget] has an
 * anchor, otherwise a bottom sheet.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun UserProfileInspector(
    target: ProfileInspectorTarget,
    isSelf: Boolean,
    isIgnored: Boolean,
    isOnline: Boolean,
    onStartDirectMessage: () -> Unit,
    onToggleIgnore: () -> Unit,
    onDismiss: () -> Unit,
    onOpenAudioSettings: (() -> Unit)? = null,
    loadProfile: (suspend (userId: String) -> UserProfile)? = null,
    loadAvatar: (suspend (userId: String) -> ByteArray?)? = null,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val content: @Composable (Modifier) -> Unit = { modifier ->
        UserProfileInspectorContent(
            target = target,
            isSelf = isSelf,
            isIgnored = isIgnored,
            isOnline = isOnline,
            onStartDirectMessage = {
                onDismiss()
                onStartDirectMessage()
            },
            onOpenAudioSettings = onOpenAudioSettings?.let { open ->
                {
                    onDismiss()
                    open()
                }
            },
            onToggleIgnore = onToggleIgnore,
            loadProfile = loadProfile,
            loadAvatar = loadAvatar,
            isChinese = isChinese,
            modifier = modifier,
        )
    }

    val anchor = target.anchorInWindow
    if (anchor != null) {
        val density = LocalDensity.current
        val positionProvider = remember(anchor, density) {
            val gapPx = with(density) { 6.dp.roundToPx() }
            object : PopupPositionProvider {
                override fun calculatePosition(
                    anchorBounds: IntRect,
                    windowSize: IntSize,
                    layoutDirection: LayoutDirection,
                    popupContentSize: IntSize,
                ): IntOffset = resolveInspectorPopupPosition(anchor, windowSize, popupContentSize, gapPx)
            }
        }
        Popup(
            popupPositionProvider = positionProvider,
            onDismissRequest = onDismiss,
            properties = PopupProperties(focusable = true),
        ) {
            val shape = glassRoundedShape(18.dp)
            Surface(
                shape = shape,
                color = palette.secondaryBackground,
                contentColor = palette.labelPrimary,
                border = palette.glassBorderStroke(),
                shadowElevation = 12.dp,
                modifier = Modifier.width(300.dp),
            ) {
                content(Modifier.padding(16.dp))
            }
        }
    } else {
        val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
            sheetState.targetValue == SheetValue.Expanded
        ModalBottomSheet(
            onDismissRequest = onDismiss,
            sheetState = sheetState,
            shape = mochiSheetShape(),
            containerColor = mochiSheetContainerColor(
                palette,
                isExpanded = isExpanded,
                reducedTransparency = reducedTransparency,
            ),
            contentColor = palette.labelPrimary,
            scrimColor = palette.sheetScrim,
        ) {
            content(Modifier.padding(start = 20.dp, end = 20.dp, bottom = 28.dp))
        }
    }
}

/** Below the pill when it fits, otherwise above, and always inside the window. */
internal fun resolveInspectorPopupPosition(
    anchor: Rect,
    windowSize: IntSize,
    popupSize: IntSize,
    gapPx: Int,
): IntOffset {
    val below = anchor.bottom.roundToInt() + gapPx
    val above = anchor.top.roundToInt() - gapPx - popupSize.height
    val y = if (below + popupSize.height <= windowSize.height) below else above
    return IntOffset(
        x = anchor.left.roundToInt().coerceIn(0, (windowSize.width - popupSize.width).coerceAtLeast(0)),
        y = y.coerceIn(0, (windowSize.height - popupSize.height).coerceAtLeast(0)),
    )
}

@Composable
private fun UserProfileInspectorContent(
    target: ProfileInspectorTarget,
    isSelf: Boolean,
    isIgnored: Boolean,
    isOnline: Boolean,
    onStartDirectMessage: () -> Unit,
    onOpenAudioSettings: (() -> Unit)?,
    onToggleIgnore: () -> Unit,
    loadProfile: (suspend (userId: String) -> UserProfile)?,
    loadAvatar: (suspend (userId: String) -> ByteArray?)?,
    isChinese: Boolean,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val currentLoadProfile by rememberUpdatedState(loadProfile)
    var profile by remember(target.identity) { mutableStateOf<UserProfile?>(null) }
    var errorMessage by remember(target.identity) { mutableStateOf<String?>(null) }
    var attempt by remember(target.identity) { mutableIntStateOf(0) }

    LaunchedEffect(target.identity, attempt) {
        val loader = currentLoadProfile ?: return@LaunchedEffect
        errorMessage = null
        try {
            profile = loader(target.identity)
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (err: Exception) {
            errorMessage = err.message ?: if (isChinese) "无法加载资料" else "Unable to load profile."
        }
    }

    val displayName = preferredDisplayLabel(
        displayName = profile?.displayName ?: target.displayName,
        username = null,
        userId = target.identity,
        isGuest = !target.identity.startsWith("usr_"),
    )
    val handle = preferredDisplayHandle(
        username = null,
        userId = target.identity,
    )
    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            DirectAvatarWithPresence(
                identity = target.identity,
                displayName = displayName,
                size = 56.dp,
                isOnline = isOnline,
                ringColor = palette.secondaryBackground,
                // Request the image only once the profile confirms that there is one.
                hasAvatar = profile?.hasAvatar ?: false,
                avatarEtag = profile?.avatarEtag,
                loadAvatar = loadAvatar?.let { load -> { userId, _ -> load(userId) } },
            )
            Column(
                verticalArrangement = Arrangement.spacedBy(3.dp),
                modifier = Modifier.weight(1f),
            ) {
                Text(
                    text = displayName,
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (handle != null) {
                    Text(
                        text = "@$handle",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                if (isSelf || isOnline || isIgnored) {
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        if (isSelf) ProfileBadge(if (isChinese) "你" else "You", palette.selfAccent)
                        if (isOnline) ProfileBadge(if (isChinese) "在线" else "Online", palette.activeGreen)
                        if (isIgnored) ProfileBadge(if (isChinese) "已忽略" else "Ignored", palette.warningOrange)
                    }
                }
            }
        }

        if (loadProfile != null) {
            HorizontalDivider(color = palette.glassBorder)
            ProfileBio(
                bio = profile?.bio,
                errorMessage = errorMessage,
                onRetry = { attempt += 1 },
                isChinese = isChinese,
            )
        }

        if (!isSelf) {
            HorizontalDivider(color = palette.glassBorder)
            Row(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Button(
                    onClick = onStartDirectMessage,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = palette.accentBlue,
                        contentColor = Color.White,
                    ),
                    contentPadding = ButtonDefaults.TextButtonContentPadding,
                    modifier = Modifier.weight(1f),
                ) {
                    ProfileActionLabel(
                        icon = { Icon(Icons.AutoMirrored.Filled.Message, null, Modifier.size(16.dp)) },
                        text = if (isChinese) "私聊" else "Message",
                    )
                }
                if (onOpenAudioSettings != null) {
                    OutlinedButton(
                        onClick = onOpenAudioSettings,
                        border = BorderStroke(1.dp, palette.glassBorder),
                        colors = ButtonDefaults.outlinedButtonColors(contentColor = palette.labelPrimary),
                        contentPadding = ButtonDefaults.TextButtonContentPadding,
                        modifier = Modifier.weight(1f),
                    ) {
                        ProfileActionLabel(
                            icon = { Icon(Icons.Default.Tune, null, Modifier.size(16.dp)) },
                            text = if (isChinese) "音频" else "Audio",
                        )
                    }
                }
                OutlinedButton(
                    onClick = onToggleIgnore,
                    border = BorderStroke(1.dp, palette.glassBorder),
                    colors = ButtonDefaults.outlinedButtonColors(
                        contentColor = if (isIgnored) palette.warningOrange else palette.labelPrimary,
                    ),
                    contentPadding = ButtonDefaults.TextButtonContentPadding,
                    modifier = Modifier.weight(1f),
                ) {
                    ProfileActionLabel(
                        icon = { Icon(Icons.Default.Block, null, Modifier.size(16.dp)) },
                        text = if (isIgnored) {
                            if (isChinese) "取消忽略" else "Unignore"
                        } else {
                            if (isChinese) "忽略" else "Ignore"
                        },
                    )
                }
            }
        }
    }
}

@Composable
private fun ProfileBio(
    bio: String?,
    errorMessage: String?,
    onRetry: () -> Unit,
    isChinese: Boolean,
) {
    val palette = rememberNeoMumblePalette()
    val openLink = rememberLinkOpener(isChinese)
    when {
        bio == null && errorMessage != null -> Column {
            Text(
                text = errorMessage,
                style = MaterialTheme.typography.bodySmall,
                color = palette.labelSecondary,
            )
            TextButton(onClick = onRetry) {
                Text(text = if (isChinese) "重试" else "Retry", color = palette.accentBlue)
            }
        }

        bio == null -> Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            CircularProgressIndicator(
                color = palette.accentBlue,
                strokeWidth = 2.dp,
                modifier = Modifier.size(14.dp),
            )
            Text(
                text = if (isChinese) "正在加载资料…" else "Loading profile…",
                style = MaterialTheme.typography.bodySmall,
                color = palette.labelSecondary,
            )
        }

        bio.isBlank() -> Text(
            text = if (isChinese) "暂无简介" else "No bio set.",
            style = MaterialTheme.typography.bodyMedium,
            color = palette.labelSecondary,
        )

        else -> Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(
                text = if (isChinese) "简介" else "BIO",
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                color = palette.labelSecondary,
            )
            val linkColor = palette.accentBlue
            val formattedBio = remember(bio, linkColor, openLink) {
                buildAnnotatedString { appendWithLinks(bio, linkColor, openLink) }
            }
            SelectionContainer(
                modifier = Modifier
                    .heightIn(max = 160.dp)
                    .verticalScroll(rememberScrollState()),
            ) {
                Text(
                    text = formattedBio,
                    style = MaterialTheme.typography.bodyMedium,
                    color = palette.labelPrimary,
                )
            }
        }
    }
}

@Composable
private fun ProfileActionLabel(icon: @Composable () -> Unit, text: String) {
    icon()
    Spacer(modifier = Modifier.width(6.dp))
    Text(text = text, maxLines = 1, overflow = TextOverflow.Ellipsis)
}

@Composable
private fun ProfileBadge(text: String, color: Color) {
    val palette = rememberNeoMumblePalette()
    Surface(
        shape = CircleShape,
        color = color.copy(alpha = 0.18f),
        border = BorderStroke(1.dp, color.copy(alpha = 0.45f)),
    ) {
        Text(
            text = text,
            fontSize = 11.sp,
            fontWeight = FontWeight.Medium,
            color = palette.labelPrimary,
            modifier = Modifier.padding(horizontal = 7.dp, vertical = 1.dp),
        )
    }
}
