package com.mumbo.feature.channels.ui

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.filled.Message
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.Button
import com.mumbo.core.network.preferredDisplayHandle
import com.mumbo.core.network.preferredDisplayLabel
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.mumbo.core.network.DirectConversation
import com.mumbo.feature.channels.DirectPickerPerson
import com.mumbo.feature.channels.MentionCandidate
import com.mumbo.feature.channels.MentionPickerContentType
import com.mumbo.feature.channels.MentionsAndDmPolicy
import com.mumbo.feature.channels.ReadReceiptPolicy

/**
 * Distinct amber `@` unread mention badge placed immediately left of the numeric channel badge.
 * Faithfully replicates `MumboMentionBadgeView` (`#B45309`, 5.02:1 contrast in Light & Dark).
 */
@Composable
fun MentionUnreadBadge(
    mentionCount: Int,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    modifier: Modifier = Modifier,
) {
    if (mentionCount <= 0) return
    val accessibilityLabel = when {
        isChinese -> "$mentionCount 条提及未读"
        mentionCount == 1 -> "1 unread mention"
        else -> "$mentionCount unread mentions"
    }
    Surface(
        shape = CircleShape,
        color = MentionTokens.BadgeFill,
        modifier = modifier
            .widthIn(min = MentionTokens.SidebarBadgeMinWidth)
            .height(MentionTokens.SidebarBadgeHeight)
            .clearAndSetSemantics {
                contentDescription = accessibilityLabel
            },
    ) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier.padding(horizontal = 4.dp),
        ) {
            Text(
                text = "@",
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = MentionTokens.BadgeContent,
            )
        }
    }
}

/**
 * Floating glass `@` mention autocomplete overlay anchored above the `#525` composer bar.
 * Faithfully replicates `MumboMentionAutocompletePopover` (`14.dp` radius, `40.dp` rows,
 * max `6` visible rows = `252.dp`, `@all` pinned first with `#B45309` circle, green in-channel dot).
 */
@Composable
fun MentionAutocompleteOverlay(
    candidates: List<MentionCandidate>,
    selectedIndex: Int,
    onSelectCandidate: (MentionCandidate) -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    modifier: Modifier = Modifier,
) {
    if (candidates.isEmpty()) return
    val palette = rememberNeoMumblePalette()
    val reducedMotion = rememberMochiReducedMotion()
    val clampedIndex = selectedIndex.coerceIn(0, candidates.lastIndex)

    MochiStaticGlassChrome(
        fallbackColor = palette.glassElevated,
        cornerRadius = MentionTokens.PopoverCornerRadius,
        border = palette.glassBorderStroke(palette.chatGlassPillBorder),
        shadowElevation = 6.dp,
        modifier = modifier
            .fillMaxWidth()
            .heightIn(max = MentionTokens.PopoverMaxHeight)
            .semantics {
                contentDescription = if (isChinese) "提及建议" else "Mention suggestions"
            },
    ) {
        LazyColumn(
            modifier = Modifier.fillMaxWidth(),
            contentPadding = PaddingValues(
                horizontal = MentionTokens.PopoverHorizontalPadding,
                vertical = MentionTokens.PopoverVerticalPadding,
            ),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            itemsIndexed(
                items = candidates,
                key = { _, item -> if (item.isAll) "__mention_all__" else item.identity },
                contentType = { _, item ->
                    if (item.isAll) MentionPickerContentType.MENTION_ALL else MentionPickerContentType.MENTION_USER
                },
            ) { index, candidate ->
                val isSelected = index == clampedIndex
                val rowShape = RoundedCornerShape(MentionTokens.PopoverRowCornerRadius)
                val targetRowBg = if (isSelected) {
                    MentionTokens.selectionRowColor(palette.accentBlue, palette.isDark)
                } else {
                    Color.Transparent
                }
                val rowBg by animateColorAsState(
                    targetValue = targetRowBg,
                    animationSpec = MumboMotionTokens.colorSpec(
                        kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
                        reducedMotion = reducedMotion,
                    ),
                    label = "mentionRowSelectionBg",
                )
                val candidateHandle = preferredDisplayHandle(
                    username = candidate.alias,
                    userId = candidate.identity,
                )
                val candidateLabel = preferredDisplayLabel(
                    displayName = candidate.displayName,
                    username = candidate.alias,
                    userId = candidate.identity,
                    isGuest = !candidate.identity.startsWith("usr_"),
                )
                val a11yText = if (candidate.isAll) {
                    if (isChinese) "提及所有人（@所有人）" else "Mention everyone (@all)"
                } else {
                    val presenceHint = if (candidate.isInActiveChannel) {
                        if (isChinese) "，当前频道" else ", In channel"
                    } else {
                        ""
                    }
                    if (candidateHandle != null) {
                        "$candidateLabel, @$candidateHandle$presenceHint"
                    } else {
                        "$candidateLabel$presenceHint"
                    }
                }

                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = MentionTokens.PopoverRowHeight)
                        .clip(rowShape)
                        .background(rowBg)
                        .clickable(role = Role.Button) { onSelectCandidate(candidate) }
                        .padding(horizontal = MentionTokens.PopoverRowHorizontalPadding, vertical = 5.dp)
                        .clearAndSetSemantics {
                            contentDescription = a11yText
                            selected = isSelected
                        },
                ) {
                    if (candidate.isAll) {
                        Box(
                            contentAlignment = Alignment.Center,
                            modifier = Modifier
                                .size(MentionTokens.PopoverAvatarSize)
                                .clip(CircleShape)
                                .background(MentionTokens.BadgeFill),
                        ) {
                            Text(
                                text = "@",
                                fontSize = 12.sp,
                                fontWeight = FontWeight.Bold,
                                color = MentionTokens.BadgeContent,
                            )
                        }
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = if (isChinese) "@所有人" else "@all",
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.labelPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            Text(
                                text = if (isChinese) "通知频道内所有人" else "Notify everyone in channel",
                                style = MaterialTheme.typography.labelSmall,
                                color = palette.labelSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        Text(
                            text = "@all",
                            fontSize = 11.sp,
                            fontFamily = FontFamily.Monospace,
                            color = palette.labelTertiary,
                        )
                    } else {
                        ReaderInitialAvatar(
                            identity = candidate.identity,
                            displayName = candidate.displayName,
                            size = MentionTokens.PopoverAvatarSize,
                            ringColor = Color.Transparent,
                            hasAvatar = candidate.hasAvatar,
                            avatarEtag = candidate.avatarEtag,
                            loadAvatar = loadAvatar,
                        )
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            modifier = Modifier.weight(1f),
                        ) {
                            Text(
                                text = candidateLabel,
                                style = MaterialTheme.typography.bodyMedium,
                                fontWeight = FontWeight.Medium,
                                color = palette.labelPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            if (candidateHandle != null) {
                                Text(
                                    text = "@$candidateHandle",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = palette.labelSecondary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                        if (candidate.isInActiveChannel) {
                            Box(
                                modifier = Modifier
                                    .size(MentionTokens.PresenceDotSize)
                                    .clip(CircleShape)
                                    .background(palette.activeGreen),
                            )
                        }
                    }
                }
            }
        }
    }
}

/**
 * Circular avatar with bottom-trailing green online presence dot and surface ring.
 * Online dot is purely decorative; callers announce status via row/header semantics.
 */
@Composable
fun DirectAvatarWithPresence(
    identity: String,
    displayName: String,
    size: Dp,
    isOnline: Boolean,
    ringColor: Color,
    hasAvatar: Boolean? = null,
    avatarEtag: String? = null,
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    Box(modifier = modifier.size(size)) {
        ReaderInitialAvatar(
            identity = identity,
            displayName = displayName,
            size = size,
            ringColor = Color.Transparent,
            hasAvatar = hasAvatar,
            avatarEtag = avatarEtag,
            loadAvatar = loadAvatar,
        )
        if (isOnline) {
            Box(
                modifier = Modifier
                    .align(Alignment.BottomEnd)
                    .offset(x = 1.dp, y = 1.dp)
                    .size(DirectMessageTokens.OnlineDotSize + DirectMessageTokens.OnlineDotBorderWidth * 2)
                    .clip(CircleShape)
                    .background(ringColor)
                    .padding(DirectMessageTokens.OnlineDotBorderWidth)
                    .clip(CircleShape)
                    .background(palette.activeGreen)
                    .clearAndSetSemantics {},
            )
        }
    }
}

/**
 * Accessible red DM unread badge (`#D70015` Light 5.38:1 / `#C62828` Dark 5.62:1 vs `#FFFFFF`,
 * `99+` cap), matching `NeoMumblePalette.unreadBadgeBackground` and Apple `#833`.
 */
@Composable
fun DirectUnreadBadge(
    unreadCount: Int,
    modifier: Modifier = Modifier,
) {
    val badgeText = ReadReceiptPolicy.formatUnreadBadge(unreadCount) ?: return
    val palette = rememberNeoMumblePalette()
    val reducedMotion = rememberMochiReducedMotion()
    val horizontalPadding = if (unreadCount < 10) 0.dp else 5.dp
    Surface(
        shape = CircleShape,
        color = DirectMessageTokens.unreadBadgeFill(palette.isDark),
        modifier = modifier
            .widthIn(min = DirectMessageTokens.BadgeMinWidth)
            .height(DirectMessageTokens.BadgeHeight),
    ) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier.padding(horizontal = horizontalPadding),
        ) {
            AnimatedContent(
                targetState = badgeText,
                transitionSpec = {
                    MumboMotionTokens.numericCountContentTransform(
                        reducedMotion = reducedMotion,
                        increasing = true,
                    )
                },
                label = "dmUnreadBadgeCount",
            ) { labelText ->
                Text(
                    text = labelText,
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = DirectMessageTokens.UnreadBadgeContent,
                    style = MaterialTheme.typography.labelSmall.copy(
                        fontFeatureSettings = "tnum",
                    ),
                )
            }
        }
    }
}

/**
 * Collapsible sidebar "Direct Messages" / "私信" inbox section replicating
 * `MumboDirectMessageSectionView` (`docs/ui-reference/mentions-and-direct-messages/README.md` Part 2).
 */
@Composable
fun DirectMessageSection(
    conversations: List<DirectConversation>,
    activeDirectPeer: String?,
    localIdentity: String?,
    isExpanded: Boolean,
    totalUnreadCount: Int,
    unreadCountLookup: (String) -> Int,
    isPeerOnlineLookup: (String) -> Boolean,
    onToggleExpanded: () -> Unit,
    onOpenNewDirectMessage: () -> Unit,
    onOpenConversation: (peerIdentity: String, displayName: String?) -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val reducedMotion = rememberMochiReducedMotion()
    val chevronDegrees by animateFloatAsState(
        targetValue = MumboMotionTokens.disclosureChevronDegrees(isExpanded = isExpanded),
        animationSpec = MumboMotionTokens.floatSpec(
            kind = MumboMotionTokenKind.INTERACTIVE_PRESS,
            reducedMotion = reducedMotion,
        ),
        label = "dmChevronRotation",
    )
    var lastTotalUnread by remember { mutableIntStateOf(totalUnreadCount.coerceAtLeast(1)) }
    if (totalUnreadCount > 0) {
        lastTotalUnread = totalUnreadCount
    }
    val sectionTitle = if (isChinese) "私信" else "DIRECT MESSAGES"
    val expandHint = if (isExpanded) {
        if (isChinese) "收起私信" else "Collapse direct messages"
    } else {
        if (isChinese) "展开私信" else "Open direct messages"
    }
    val collapsedUnreadLabel = when {
        isChinese -> "$totalUnreadCount 条未读私信"
        totalUnreadCount == 1 -> "1 unread direct message"
        else -> "$totalUnreadCount unread direct messages"
    }

    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = DirectMessageTokens.SectionHeaderHeight)
                .clip(RoundedCornerShape(8.dp))
                .clickable(onClick = onToggleExpanded)
                .padding(horizontal = 4.dp, vertical = 2.dp)
                .semantics {
                    contentDescription = if (!isExpanded && totalUnreadCount > 0) {
                        "$sectionTitle, $collapsedUnreadLabel. $expandHint"
                    } else {
                        "$sectionTitle. $expandHint"
                    }
                },
        ) {
            Icon(
                imageVector = Icons.Default.ChevronRight,
                contentDescription = null,
                tint = palette.labelTertiary,
                modifier = Modifier
                    .size(16.dp)
                    .graphicsLayer { rotationZ = chevronDegrees },
            )
            Spacer(modifier = Modifier.width(4.dp))
            Text(
                text = sectionTitle,
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                letterSpacing = 0.6.sp,
                color = palette.labelSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            AnimatedVisibility(
                visible = !isExpanded && totalUnreadCount > 0,
                enter = MumboMotionTokens.badgePopEnter(reducedMotion),
                exit = MumboMotionTokens.badgePopExit(reducedMotion),
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    DirectUnreadBadge(unreadCount = if (totalUnreadCount > 0) totalUnreadCount else lastTotalUnread)
                    Spacer(modifier = Modifier.width(4.dp))
                }
            }
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(26.dp)
                    .clip(CircleShape)
                    .clickable(onClick = onOpenNewDirectMessage)
                    .semantics {
                        contentDescription = if (isChinese) "发起私信" else "New Direct Message"
                    },
            ) {
                Icon(
                    imageVector = Icons.Default.Add,
                    contentDescription = null,
                    tint = palette.labelSecondary,
                    modifier = Modifier.size(16.dp),
                )
            }
        }

        AnimatedVisibility(
            visible = isExpanded,
            enter = MumboMotionTokens.disclosureEnter(reducedMotion),
            exit = MumboMotionTokens.disclosureExit(reducedMotion),
        ) {
            Column(
                modifier = Modifier.fillMaxWidth(),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
            if (conversations.isEmpty()) {
                Text(
                    text = if (isChinese) "暂无私信会话" else "No direct messages yet",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelTertiary,
                    modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                )
            } else {
                val selfId = localIdentity?.trim().orEmpty()
                for (conversation in conversations) {
                    val peerId = conversation.peerIdentity
                    val peerName = preferredDisplayLabel(
                        displayName = conversation.peerDisplayName,
                        username = null,
                        userId = peerId,
                        isGuest = !peerId.startsWith("usr_"),
                    )
                    val isSelected = activeDirectPeer == peerId
                    val isOnline = isPeerOnlineLookup(peerId)
                    val unread = unreadCountLookup(peerId)
                    var lastRowUnread by remember(peerId) { mutableIntStateOf(unread.coerceAtLeast(1)) }
                    if (unread > 0) {
                        lastRowUnread = unread
                    }
                    val rawPreview = conversation.lastMessagePreview.ifBlank {
                        MentionsAndDmPolicy.IMAGE_PREVIEW_PLACEHOLDER
                    }
                    val isFromSelf = selfId.isNotEmpty() && conversation.lastMessageSenderIdentity.trim() == selfId
                    val previewText = if (isFromSelf) {
                        if (isChinese) "你：$rawPreview" else "You: $rawPreview"
                    } else {
                        rawPreview
                    }
                    val relativeTime = MentionsAndDmPolicy.formatRelativeTime(
                        isoTimestamp = conversation.lastMessageAt,
                        isChineseLocale = isChinese,
                    )
                    val rowShape = RoundedCornerShape(DirectMessageTokens.RowCornerRadius)
                    val targetRowBg = if (isSelected) {
                        DirectMessageTokens.selectedRowFill(palette.accentBlue, palette.isDark)
                    } else {
                        Color.Transparent
                    }
                    val rowBg by animateColorAsState(
                        targetValue = targetRowBg,
                        animationSpec = MumboMotionTokens.colorSpec(
                            kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
                            reducedMotion = reducedMotion,
                        ),
                        label = "dmRowSelectionBg",
                    )
                    val statusWord = if (isOnline) {
                        if (isChinese) "在线" else "Online"
                    } else {
                        if (isChinese) "离线" else "Offline"
                    }
                    val unreadA11y = when {
                        unread <= 0 -> ""
                        isChinese -> "，$unread 条未读私信"
                        unread == 1 -> ", 1 unread direct message"
                        else -> ", $unread unread direct messages"
                    }

                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(rowShape)
                            .background(rowBg)
                            .clickable { onOpenConversation(peerId, peerName) }
                            .padding(
                                horizontal = DirectMessageTokens.RowHorizontalPadding,
                                vertical = DirectMessageTokens.RowVerticalPadding,
                            )
                            .clearAndSetSemantics {
                                contentDescription = "$peerName, $statusWord, $previewText$unreadA11y"
                                selected = isSelected
                            },
                    ) {
                        DirectAvatarWithPresence(
                            identity = peerId,
                            displayName = peerName,
                            size = DirectMessageTokens.RowAvatarSize,
                            isOnline = isOnline,
                            ringColor = if (isSelected) palette.background else palette.secondaryBackground,
                            hasAvatar = conversation.peerHasAvatar,
                            avatarEtag = conversation.peerAvatarEtag,
                            loadAvatar = loadAvatar,
                        )
                        Column(modifier = Modifier.weight(1f)) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Text(
                                    text = peerName,
                                    style = MaterialTheme.typography.bodyMedium,
                                    fontWeight = if (isSelected || unread > 0) FontWeight.SemiBold else FontWeight.Medium,
                                    color = palette.labelPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f),
                                )
                                if (relativeTime.isNotEmpty()) {
                                    Text(
                                        text = relativeTime,
                                        fontSize = 11.sp,
                                        color = palette.labelTertiary,
                                        style = MaterialTheme.typography.labelSmall.copy(
                                            fontFeatureSettings = "tnum",
                                        ),
                                    )
                                }
                            }
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Text(
                                    text = previewText,
                                    style = MaterialTheme.typography.bodySmall,
                                    color = if (unread > 0) palette.labelPrimary else palette.labelSecondary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f),
                                )
                                AnimatedVisibility(
                                    visible = unread > 0,
                                    enter = MumboMotionTokens.badgePopEnter(reducedMotion),
                                    exit = MumboMotionTokens.badgePopExit(reducedMotion),
                                ) {
                                    DirectUnreadBadge(unreadCount = if (unread > 0) unread else lastRowUnread)
                                }
                            }
                        }
                    }
                }
            }
            }
        }
    }
}

/**
 * Dedicated 1:1 Direct Message thread header (`52.dp` min height) with peer avatar,
 * online status, and trailing `"← Back to #<Channel>"` capsule button (keeps voice alive).
 */
@Composable
fun DirectMessageHeader(
    peerIdentity: String,
    peerDisplayName: String,
    isOnline: Boolean,
    backChannelName: String,
    peerHasAvatar: Boolean? = null,
    peerAvatarEtag: String? = null,
    onBackToChannel: () -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val statusText = if (isOnline) {
        if (isChinese) "在线" else "Online"
    } else {
        if (isChinese) "离线" else "Offline"
    }
    val backLabel = if (isChinese) "返回 #$backChannelName" else "Back to #$backChannelName"
    val backHint = if (isChinese) "返回频道" else "Back to channel"

    Surface(
        color = palette.secondaryBackground,
        modifier = modifier.fillMaxWidth(),
    ) {
        Column {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = DirectMessageTokens.HeaderMinHeight)
                    .padding(horizontal = 14.dp, vertical = 8.dp),
            ) {
                DirectAvatarWithPresence(
                    identity = peerIdentity,
                    displayName = peerDisplayName,
                    size = DirectMessageTokens.HeaderAvatarSize,
                    isOnline = isOnline,
                    ringColor = palette.secondaryBackground,
                    hasAvatar = peerHasAvatar,
                    avatarEtag = peerAvatarEtag,
                    loadAvatar = loadAvatar,
                )
                Column(modifier = Modifier.weight(1f)) {
                    val resolvedPeerName = preferredDisplayLabel(
                        displayName = peerDisplayName,
                        username = null,
                        userId = peerIdentity,
                        isGuest = !peerIdentity.startsWith("usr_"),
                    )
                    val peerHandle = preferredDisplayHandle(
                        username = null,
                        userId = peerIdentity,
                    )
                    Text(
                        text = resolvedPeerName,
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = if (peerHandle != null) "@$peerHandle · $statusText" else statusText,
                        style = MaterialTheme.typography.labelSmall,
                        color = palette.labelSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Surface(
                    shape = CircleShape,
                    color = DirectMessageTokens.backButtonFillColor(palette.isDark),
                    modifier = Modifier
                        .heightIn(min = DirectMessageTokens.BackButtonHeight)
                        .clip(CircleShape)
                        .clickable(onClick = onBackToChannel)
                        .semantics {
                            contentDescription = "$backLabel. $backHint"
                        },
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(2.dp),
                        modifier = Modifier.padding(
                            start = 7.dp,
                            end = DirectMessageTokens.BackButtonHorizontalPadding,
                            top = 4.dp,
                            bottom = 4.dp,
                        ),
                    ) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Filled.KeyboardArrowLeft,
                            contentDescription = null,
                            tint = DirectMessageTokens.backButtonTextColor(palette.isDark),
                            modifier = Modifier.size(16.dp),
                        )
                        Text(
                            text = backLabel,
                            fontSize = 12.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = DirectMessageTokens.backButtonTextColor(palette.isDark),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
            HorizontalDivider(color = palette.glassBorder)
        }
    }
}

/**
 * Centered empty state rendered inside a newly opened 1:1 DM thread.
 */
@Composable
fun DirectMessageEmptyState(
    peerIdentity: String,
    peerDisplayName: String,
    peerHasAvatar: Boolean? = null,
    peerAvatarEtag: String? = null,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(10.dp),
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 32.dp, vertical = 24.dp),
    ) {
        ReaderInitialAvatar(
            identity = peerIdentity,
            displayName = peerDisplayName,
            size = DirectMessageTokens.EmptyStateAvatarSize,
            ringColor = palette.glassBorder,
            hasAvatar = peerHasAvatar,
            avatarEtag = peerAvatarEtag,
            loadAvatar = loadAvatar,
        )
        Text(
            text = if (isChinese) "开始与 $peerDisplayName 对话" else "Start a conversation with $peerDisplayName",
            style = MaterialTheme.typography.titleMedium,
            fontWeight = FontWeight.SemiBold,
            color = palette.labelPrimary,
            textAlign = TextAlign.Center,
        )
        Text(
            text = if (isChinese) {
                "仅你与 $peerDisplayName 可见此私信会话。"
            } else {
                "Messages are private between you and $peerDisplayName."
            },
            style = MaterialTheme.typography.bodySmall,
            color = palette.labelSecondary,
            textAlign = TextAlign.Center,
        )
    }
}

/**
 * Subtle lock caption placed above the DM composer (`@all` explicitly disabled).
 */
@Composable
fun DirectMessagePrivacyFooter(
    peerDisplayName: String,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.Center,
        modifier = modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 2.dp),
    ) {
        Icon(
            imageVector = Icons.Default.Lock,
            contentDescription = null,
            tint = palette.labelTertiary,
            modifier = Modifier.size(11.dp),
        )
        Spacer(modifier = Modifier.width(5.dp))
        Text(
            text = if (isChinese) {
                "仅你与 $peerDisplayName 可见此私信，已禁用 @所有人。"
            } else {
                "Direct messages are private between you and $peerDisplayName. @all is disabled."
            },
            fontSize = 11.sp,
            color = palette.labelTertiary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

/**
 * Searchable `+ New Direct Message` bottom sheet (excludes self, flags ignored users).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NewDirectMessageSheet(
    peopleProvider: (query: String) -> List<DirectPickerPerson>,
    onSelectPerson: (DirectPickerPerson) -> Unit,
    onDismiss: () -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded
    var query by remember { mutableStateOf("") }
    val people = remember(query, peopleProvider) { peopleProvider(query) }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        shape = mochiSheetShape(),
        containerColor = mochiSheetContainerColor(palette, isExpanded = isExpanded, reducedTransparency = reducedTransparency),
        contentColor = palette.labelPrimary,
        scrimColor = palette.sheetScrim,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(
                text = if (isChinese) "发起私信" else "New Direct Message",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold,
                color = palette.labelPrimary,
            )
            OutlinedTextField(
                value = query,
                onValueChange = { query = it },
                placeholder = {
                    Text(
                        text = if (isChinese) "搜索成员…" else "Search people…",
                        color = palette.labelTertiary,
                    )
                },
                leadingIcon = {
                    Icon(
                        imageVector = Icons.Default.Search,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                    )
                },
                trailingIcon = {
                    if (query.isNotEmpty()) {
                        IconButton(onClick = { query = "" }) {
                            Icon(
                                imageVector = Icons.Default.Close,
                                contentDescription = if (isChinese) "清除" else "Clear",
                                tint = palette.labelTertiary,
                            )
                        }
                    }
                },
                singleLine = true,
                shape = RoundedCornerShape(12.dp),
                colors = OutlinedTextFieldDefaults.colors(
                    focusedBorderColor = palette.accentBlue,
                    unfocusedBorderColor = palette.glassBorder,
                    focusedTextColor = palette.labelPrimary,
                    unfocusedTextColor = palette.labelPrimary,
                ),
                modifier = Modifier.fillMaxWidth(),
            )

            if (people.isEmpty()) {
                Text(
                    text = if (isChinese) "未找到匹配的成员" else "No matching people",
                    style = MaterialTheme.typography.bodyMedium,
                    color = palette.labelTertiary,
                    textAlign = TextAlign.Center,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(vertical = 24.dp),
                )
            } else {
                LazyColumn(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 320.dp),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    items(
                        items = people,
                        key = { it.identity },
                        contentType = { MentionPickerContentType.DM_PICKER_PERSON },
                    ) { person ->
                        val statusText = if (person.isOnline) {
                            if (isChinese) "在线" else "Online"
                        } else {
                            if (isChinese) "离线" else "Offline"
                        }
                        val ignoredText = if (person.isIgnored) {
                            if (isChinese) "，已忽略" else ", Ignored"
                        } else {
                            ""
                        }
                        val personLabel = preferredDisplayLabel(
                            displayName = person.displayName,
                            username = null,
                            userId = person.identity,
                            isGuest = !person.identity.startsWith("usr_"),
                        )
                        val personHandle = preferredDisplayHandle(
                            username = null,
                            userId = person.identity,
                        )
                        val personA11y = if (personHandle != null) {
                            "$personLabel, @$personHandle, $statusText$ignoredText"
                        } else {
                            "$personLabel, $statusText$ignoredText"
                        }
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(10.dp),
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = DirectMessageTokens.PickerRowHeight)
                                .clip(RoundedCornerShape(10.dp))
                                .clickable { onSelectPerson(person) }
                                .padding(horizontal = 8.dp, vertical = 6.dp)
                                .clearAndSetSemantics {
                                    contentDescription = personA11y
                                },
                        ) {
                            DirectAvatarWithPresence(
                                identity = person.identity,
                                displayName = personLabel,
                                size = DirectMessageTokens.PickerAvatarSize,
                                isOnline = person.isOnline,
                                ringColor = palette.secondaryBackground,
                                hasAvatar = person.hasAvatar,
                                avatarEtag = person.avatarEtag,
                                loadAvatar = loadAvatar,
                            )
                            Column(modifier = Modifier.weight(1f)) {
                                Text(
                                    text = personLabel,
                                    style = MaterialTheme.typography.bodyMedium,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.labelPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                                if (personHandle != null) {
                                    Text(
                                        text = "@$personHandle",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = palette.labelSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                            }
                            if (person.isIgnored) {
                                Surface(
                                    shape = CircleShape,
                                    color = palette.countBadgeBackground,
                                ) {
                                    Text(
                                        text = if (isChinese) "已忽略" else "Ignored",
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Medium,
                                        color = palette.labelSecondary,
                                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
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

/**
 * Material 3 notification preference sheet matching `VoiceEnhancementSettingsSheet.kt` style.
 * Hosts the `"Chat mention"` / `"提及我"` toggle (respects Android `POST_NOTIFICATIONS`).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NotificationPreferencesSheet(
    notifyChatMention: Boolean,
    onNotifyChatMentionChange: (Boolean) -> Unit,
    onDismiss: () -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        shape = mochiSheetShape(),
        containerColor = mochiSheetContainerColor(palette, isExpanded = isExpanded, reducedTransparency = reducedTransparency),
        contentColor = palette.labelPrimary,
        scrimColor = palette.sheetScrim,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp)
                .padding(bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Icon(
                    imageVector = Icons.Default.Notifications,
                    contentDescription = null,
                    tint = palette.accentBlue,
                )
                Text(
                    text = if (isChinese) "事件通知" else "Event Notifications",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
            }

            SettingsGlassGroup {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Column(modifier = Modifier.weight(1f).padding(end = 12.dp)) {
                        Text(
                            text = if (isChinese) "提及我" else "Chat mention",
                            style = MaterialTheme.typography.bodyLarge,
                            color = palette.labelPrimary,
                        )
                        Text(
                            text = if (isChinese) {
                                "有人在频道内 @你 或 @所有人 时提醒你（已忽略用户除外）。"
                            } else {
                                "Alert when someone mentions you or @all in a channel (excludes ignored users)."
                            },
                            style = MaterialTheme.typography.bodySmall,
                            color = palette.labelSecondary,
                        )
                    }
                    Switch(
                        checked = notifyChatMention,
                        onCheckedChange = onNotifyChatMentionChange,
                        colors = SwitchDefaults.colors(
                            checkedThumbColor = Color.White,
                            checkedTrackColor = palette.accentBlue,
                        ),
                    )
                }
            }
        }
    }
}
