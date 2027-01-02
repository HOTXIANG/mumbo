package com.mumbo.feature.channels.ui

import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.animation.core.snap
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.border
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.kyant.capsule.ContinuousRoundedRectangle
import ui.feice.mochi.anim.MochiMotionTokens
import ui.feice.mochi.shape.MochiCapsule
import ui.feice.mochi.shape.MochiContinuity
import ui.feice.mochi.shape.MochiRoundedRectangle
import ui.feice.mochi.theme.MochiGraphics

/**
 * Design tokens faithfully replicated from `docs/ui-reference/neomumble/design-tokens.md`
 * (Apple NeoMumble SwiftUI benchmark, iOS 17+ / macOS 14+, Light & Dark).
 */
@Immutable
data class NeoMumblePalette(
    val isDark: Boolean,
    val background: Color,
    val secondaryBackground: Color,
    val glassSurface: Color,
    val glassElevated: Color,
    val glassBorder: Color,
    val glassShadow: Color,
    val glassShadowElevation: Dp,
    val glassSpecularHighlight: Color = Color.White.copy(alpha = 0.85f),
    val sheetScrim: Color = Color.Black.copy(alpha = 0.20f),
    val outgoingBubbleShadow: Color = Color(0xFF0A84FF).copy(alpha = 0.26f),
    val toastShadow: Color = Color.Black.copy(alpha = 0.14f),
    val overPhotoChromeBg: Color = Color.Black.copy(alpha = 0.56f),
    val clearGlassSurface: Color,
    val clearGlassBorder: Color,
    val labelPrimary: Color,
    val labelSecondary: Color,
    val labelTertiary: Color,
    val accentBlue: Color,
    val selfAccent: Color,
    val accentPurple: Color,
    val activeGreen: Color,
    val activeGreenGlow: Color,
    val warningOrange: Color,
    val warningYellow: Color,
    val dangerRed: Color,
    val redGlassCapsule: Color,
    val activeChannelTint: Color,
    val activeChannelBorder: Color,
    val activeChannelTitle: Color = Color(0xFF1B5E20),
    val userRowTint: Color,
    val userRowBorder: Color,
    val normalRowTint: Color,
    val countBadgeBackground: Color,
    val countBadgeContent: Color,
    val unreadBadgeBackground: Color,
    val unreadBadgeContent: Color,
    val orangeBadgeBackground: Color,
    val chatBubbleOutgoing: Color,
    val chatBubbleIncoming: Color,
    val chatBubbleOutgoingStart: Color,
    val chatBubbleOutgoingEnd: Color,
    val chatBubbleOutgoingBorder: Color,
    val chatBubbleIncomingGlass: Color,
    val chatBubbleIncomingBorder: Color,
    val chatBubbleFriendTint: Color,
    val chatBubbleFriendBorder: Color,
    val chatBubblePmTint: Color,
    val chatBubblePmBorder: Color,
    val chatBubbleFailedTint: Color,
    val chatBubbleFailedBorder: Color,
    val chatGlassPillBackground: Color,
    val chatGlassPillBorder: Color,
    // Elevated sticky sender pill tokens (`docs/ui-reference/sticky-sender-headers/README.md` §5):
    // borderless translucent elevated backing with zero outer stroke and zero scroll-row shaders.
    val stickySenderPillBackground: Color = Color(0xFF36363A).copy(alpha = 0.94f),
    val stickySenderPillBorder: Color = Color.Transparent,
    val stickySenderPillBorderBottom: Color = Color.Transparent,
    val imessagePhotoBadgeBg: Color = Color.Black.copy(alpha = 0.48f),
    val imessagePhotoBadgeBorder: Color = Color.White.copy(alpha = 0.24f),
    // Eager `.original` download badges (`docs/ui-reference/imessage-chat/README.md` §6):
    // Downloading pill uses exact #000000 @ 0.46f + 0.75dp #FFFFFF @ 0.24f border.
    // Retry pill uses deep red #B71C1C @ 0.88f (WCAG AA >= 5.4:1 with white text even over pure white photos).
    val imessageDownloadingBadgeBg: Color = Color.Black.copy(alpha = 0.46f),
    val imessageDownloadingBadgeBorder: Color = Color.White.copy(alpha = 0.24f),
    val imessageRetryBadgeBg: Color = Color(0xFFB71C1C).copy(alpha = 0.88f),
    val imessageRetryBadgeBorder: Color = Color.White.copy(alpha = 0.30f),
    // HDR, Live Photo & expired-media tokens (`docs/ui-reference/hdr-and-live-photos/README.md`):
    // White text over 0.56f black scrim => >= 4.94:1 contrast even on #FFFFFF photos.
    val hdrLiveBadgeBg: Color = Color.Black.copy(alpha = 0.56f),
    val hdrLiveBadgeBorder: Color = Color.White.copy(alpha = 0.28f),
    // Audio toggle over 0.58f black scrim => >= 5.32:1 contrast even on #FFFFFF photos.
    val liveAudioToggleBg: Color = Color.Black.copy(alpha = 0.58f),
    val liveAudioToggleBorder: Color = Color.White.copy(alpha = 0.28f),
    // Expired-media card WCAG AA palette (Light: 9.70:1 / 5.54:1 / 5.99:1, Dark: 10.70:1 / 6.86:1 / 8.07:1).
    val expiredMediaBg: Color = Color(0xFFF0F2F5),
    val expiredMediaBorder: Color = Color.Black.copy(alpha = 0.10f),
    val expiredMediaIcon: Color = Color(0xFF575C69),
    val expiredMediaTitle: Color = Color(0xFF383D47),
    val expiredMediaCaption: Color = Color(0xFF5C616E),
    val imessagePhotoStackShadow: Color = Color.Black.copy(alpha = 0.14f),
    val imessageSingleImageBorder: Color = Color.Black.copy(alpha = 0.08f),
    val systemGray2: Color,
    val systemGray3: Color,
    val systemGray4: Color,
    val systemGray5: Color,
    val vadRed: Color,
    val vadYellow: Color,
    val vadGreen: Color,
    val pttStandby: Color,
    val pttActive: Color,
)

/**
 * Responsive layout metrics aligned with `docs/ui-reference/neomumble/design-tokens.md` §§4–5.
 */
@Immutable
data class NeoMumbleMetrics(
    val isWideLayout: Boolean,
    val paneHorizontalPadding: Dp,
    val rowSpacing: Dp,
    val rowPaddingVertical: Dp,
    val rowPaddingHorizontal: Dp,
    val rowCornerRadius: Dp,
    val rowMinHeight: Dp,
    val indentUnit: Dp,
    val favouriteRowCornerRadius: Dp,
    val favouriteRowPaddingH: Dp,
    val favouriteRowPaddingV: Dp,
    val favouriteRowSpacing: Dp,
    val toastMaxWidth: Dp,
)

object NeoMumbleTokens {
    // Responsive breakpoints (`design-tokens.md` §5)
    const val WELCOME_SIDE_BY_SIDE_WIDTH_DP = 600
    const val SPLIT_DEACTIVATE_WIDTH_DP = 602
    const val SPLIT_ACTIVATE_WIDTH_DP = 626

    // Fixed radii & sizes (`design-tokens.md` §§1, 3, 4)
    val ToastCornerRadius: Dp = 24.dp
    val VadSplashCornerRadius: Dp = 32.dp
    val VadMeterHeight: Dp = 24.dp
    val VadMeterCornerRadius: Dp = 4.dp
    val PttButtonSize: Dp = 80.dp
    val PttPressedScale: Float = 1.1f
    val CountBadgeMinHeight: Dp = 20.dp
    val MinTouchTarget: Dp = 44.dp

    // Split-view sidebar bounds (`docs/ui-reference/titlebar-menubar-window-close/README.md`)
    val SidebarMinWidth: Dp = 240.dp
    val SidebarMaxWidth: Dp = 400.dp

    // Concentric 3-button voice toolbar pill (`docs/ui-reference/apple-native-parity/README.md` §1.2)
    val ToolbarPillHeight: Dp = 36.dp
    val ToolbarPillRadius: Dp = 18.dp
    val ToolbarButtonSlotWidth: Dp = 36.dp

    // Soft scroll-edge blur/fade (`docs/ui-reference/apple-native-parity/README.md` §1.1)
    val ScrollEdgeHeight: Dp = 28.dp
    val ScrollEdgeMaxBlurDp: Dp = 12.dp

    // Recalibrated Tier 1/2 Liquid Glass tokens (`docs/ui-reference/liquid-glass-materials/README.md` §§1.1-1.3)
    val GlassSpecularStrokeWidth: Dp = 0.75.dp
    const val GlassMinLightOpacity: Float = 0.76f
    const val GlassMinDarkOpacity: Float = 0.72f

    // Unread circular badge minimum diameter (`docs/ui-reference/apple-native-parity/README.md` §1.9)
    val UnreadBadgeMinSize: Dp = 18.dp
    val UnreadBadgeWideHorizontalPadding: Dp = 5.dp

    // Chat Liquid Glass & aspect-ratio media metrics (`docs/ui-reference/chat-liquid-glass-quicklook/README.md`)
    val ChatBubbleCornerRadius: Dp = 18.dp
    val ChatImageCornerRadius: Dp = 16.dp
    val ChatImageMaxWidth: Dp = 280.dp
    val ChatImageMaxHeight: Dp = 240.dp
    val ChatPendingTileMaxWidth: Dp = 84.dp
    val ChatPendingTileMaxHeight: Dp = 58.dp
    val ChatPendingTileCornerRadius: Dp = 12.dp
    val ChatComposerControlSize: Dp = 36.dp
    val ChatComposerEmbeddedSendButtonSize: Dp = 28.dp
    val ChatComposerFieldCornerRadius: Dp = 18.dp
    val ChatOppositeBubbleMinSpacer: Dp = 48.dp

    // Borderless, timestamp-free sender ID pill contract (`docs/ui-reference/sticky-sender-headers/README.md` §5).
    const val SHOWS_SENDER_PILL_BORDER_STROKE: Boolean = false
    const val SHOWS_SENDER_PILL_TIMESTAMP: Boolean = false

    // iMessage grouped bubbles, motion & Photo Stack metrics (`docs/ui-reference/imessage-chat/README.md`)
    val IMessageOuterCornerRadius: Dp = 18.dp
    val IMessageGroupedCornerRadius: Dp = 5.dp
    val IMessageTailWidth: Dp = 7.dp
    val IMessageTailHeight: Dp = 11.dp
    const val IMessageTimestampGapMs: Long = 900_000L
    val IMessageSwipeTimestampMax: Dp = 56.dp
    val IMessageTypingDotDiameter: Dp = 6.5.dp
    val IMessageTypingDotSpacing: Dp = 4.dp
    val IMessageTypingDotWaveOffset: Dp = (-3.5).dp
    val IMessageTypingMiniAvatarSize: Dp = 18.dp
    val IMessageTypingMiniAvatarOverlap: Dp = (-4).dp
    val IMessageTypingMiniAvatarRingWidth: Dp = 1.5.dp
    const val IMessageTypingMaxVisibleAvatars: Int = 3
    val IMessageScrollToBottomSize: Dp = 36.dp
    val IMessageScrollToBottomGap: Dp = 12.dp

    const val IMessageStackMaxLayers: Int = 4
    val IMessageStackCornerRadius: Dp = 18.dp
    val IMessageStackCardMaxWidth: Dp = 248.dp
    val IMessageStackCardMaxHeight: Dp = 212.dp
    val IMessageStackSwipeThreshold: Dp = 48.dp
    val IMessageGridSpacing: Dp = 6.dp
    val IMessageGridCornerRadius: Dp = 12.dp
    val IMessageGridTileWidth: Dp = 136.dp
    val IMessageGridTileHeight: Dp = 120.dp
    val IMessageSingleImageStrokeWidth: Dp = 0.75.dp
    const val IMessageMaxPasteBytes: Int = 20 * 1024 * 1024

    // Who-read avatar stacks & Reader Inspector tokens (`docs/ui-reference/read-receipts-who-read/README.md`)
    val ReadReceiptMiniAvatarSize: Dp = 16.dp
    val ReadReceiptMiniAvatarOverlap: Dp = (-4).dp
    val ReadReceiptMiniAvatarRingWidth: Dp = 1.5.dp
    const val ReadReceiptMaxVisibleMiniAvatars: Int = 5
    val ReadReceiptOverflowCapsuleHeight: Dp = 16.dp
    val ReadReceiptOverflowCapsuleMinWidth: Dp = 20.dp
    val ReadReceiptOverflowCapsuleHorizontalPadding: Dp = 4.dp
    val ReadReceiptInspectorAvatarSize: Dp = 28.dp
    val ReadReceiptInspectorHorizontalPadding: Dp = 14.dp
    val ReadReceiptInspectorVerticalPadding: Dp = 12.dp
    val ReadReceiptInspectorRowSpacing: Dp = 8.dp
    val ReadReceiptInspectorSectionSpacing: Dp = 12.dp

    // 6-color WCAG AA (>= 4.5:1 Light & Dark) initial-letter avatar fallback palette at 100% opacity.
    // Exact parity with Apple `MumboAvatarView.initialFallbackColor`.
    val AvatarInitialFallbackPalette: List<Color> = listOf(
        Color(0xFF1E62D0), // #1E62D0
        Color(0xFF2E7D32), // #2E7D32
        Color(0xFF6A1B9A), // #6A1B9A
        Color(0xFFB7472A), // #B7472A
        Color(0xFF00695C), // #00695C
        Color(0xFF455A64), // #455A64
    )

    // LiveStage & WHIP tokens (`docs/ui-reference/live-stage-whip/README.md` §3)
    val LiveStageCornerRadius: Dp = 14.dp
    val LiveCardCornerRadius: Dp = 12.dp
    val LiveThumbnailCornerRadius: Dp = 10.dp
    val LiveStatsHudCornerRadius: Dp = 10.dp
    val LiveOuterPadding: Dp = 12.dp
    val LiveControlSpacing: Dp = 8.dp
    val LiveInlinePlayerHeight: Dp = 240.dp
    val LiveTheatrePlayerHeight: Dp = 400.dp
    val LiveThumbnailWidth: Dp = 144.dp
    val LiveThumbnailHeight: Dp = 81.dp
    val LiveRed: Color = Color(0xFFEB3845)
    val LiveCyanAccent: Color = Color(0xFF32ADE6)

    // Latency thresholds (`design-tokens.md` §3.2)
    const val PING_GOOD_MAX_MS = 125.0
    const val PING_FAIR_MAX_MS = 250.0

    // VAD meter & audio sliders (`design-tokens.md` §§3.3, 5)
    const val VAD_MIN_THRESHOLD_GAP = 0.05f
    const val VAD_MAX_SILENCE_HOLD_MS = 300
    const val USER_VOLUME_MIN = 0f
    const val USER_VOLUME_MAX = 3f
    const val USER_VOLUME_DEFAULT = 1f
    const val USER_VOLUME_SNAP_TOLERANCE = 0.025f

    val DarkPalette = NeoMumblePalette(
        isDark = true,
        background = Color(0xFF000000),
        secondaryBackground = Color(0xFF1C1C1E),
        glassSurface = Color(0xFF1C1C1E).copy(alpha = 0.88f),
        glassElevated = Color(0xFF2C2C2E).copy(alpha = 0.92f),
        glassBorder = Color.White.copy(alpha = 0.14f),
        glassShadow = Color.Transparent,
        glassShadowElevation = 0.dp,
        // Focused macOS #942 Dark top inner rim (~+47..+51 RGB lift over #2C2C2E/#3A3A3A).
        glassSpecularHighlight = Color.White.copy(alpha = 0.24f),
        // Measured #942 sheet scrim (parent dim ratio 0.833 => black @ 0.17).
        sheetScrim = Color.Black.copy(alpha = 0.17f),
        // Semantic Dark lift confirmed in #942 (outgoing blue bubble 0.22, Toast 0.30).
        outgoingBubbleShadow = Color(0xFF0A84FF).copy(alpha = 0.22f),
        toastShadow = Color.Black.copy(alpha = 0.30f),
        // Zero-shader dark scrim guaranteeing >= 4.94:1 white text contrast even on #FFFFFF photos.
        overPhotoChromeBg = Color.Black.copy(alpha = 0.56f),
        clearGlassSurface = Color(0xFF161618).copy(alpha = 0.92f),
        clearGlassBorder = Color.White.copy(alpha = 0.10f),
        labelPrimary = Color(0xFFFFFFFF),
        labelSecondary = Color(0xFFAEAEB2),
        labelTertiary = Color(0xFF6E6E73),
        accentBlue = Color(0xFF0A84FF),
        // High-contrast cyan self-ID accent matching Apple `Color.mumboSelfAccent(for: .dark)`:
        // #64D2FF on #000000 = 12.20:1, #1C1C1E = 9.89:1, #2C2C2E = 8.10:1 (>= 4.5:1 WCAG AA)
        selfAccent = Color(0xFF64D2FF),
        accentPurple = Color(0xFF7D7AFF),
        activeGreen = Color(0xFF30D158),
        activeGreenGlow = Color(0xFF30D158).copy(alpha = 0.35f),
        warningOrange = Color(0xFFFF9F0A),
        warningYellow = Color(0xFFFFD60A),
        dangerRed = Color(0xFFFF453A),
        redGlassCapsule = Color(0xFFFF453A).copy(alpha = 0.24f),
        activeChannelTint = Color(0xFF0A84FF).copy(alpha = 0.38f),
        activeChannelBorder = Color(0xFF64D2FF).copy(alpha = 0.42f),
        // Matches focused macOS #942 joined channel text (#7FFFB8): 8.06:1 on active Dark row.
        activeChannelTitle = Color(0xFF7FFFB8),
        userRowTint = Color(0xFF5E5CE6).copy(alpha = 0.42f),
        userRowBorder = Color(0xFFBF5AF2).copy(alpha = 0.32f),
        normalRowTint = Color(0xFF1C1C1E).copy(alpha = 0.92f),
        countBadgeBackground = Color.White.copy(alpha = 0.14f),
        countBadgeContent = Color(0xFFE5E5EA),
        // WCAG AA contrast: #FFFFFF on #C62828 = 5.62:1 (>= 4.5:1)
        unreadBadgeBackground = Color(0xFFC62828),
        unreadBadgeContent = Color(0xFFFFFFFF),
        orangeBadgeBackground = Color(0xFFFF9F0A).copy(alpha = 0.22f),
        chatBubbleOutgoing = Color(0xFF148AFF),
        chatBubbleIncoming = Color(0xFF2C2C2E),
        chatBubbleOutgoingStart = Color(0xFF148AFF),
        chatBubbleOutgoingEnd = Color(0xFF0570F5),
        chatBubbleOutgoingBorder = Color.White.copy(alpha = 0.22f),
        chatBubbleIncomingGlass = Color(0xFF2C2C2E).copy(alpha = 0.88f),
        chatBubbleIncomingBorder = Color.White.copy(alpha = 0.12f),
        chatBubbleFriendTint = Color(0xFFFF375F).copy(alpha = 0.20f),
        chatBubbleFriendBorder = Color(0xFFFF375F).copy(alpha = 0.36f),
        chatBubblePmTint = Color(0xFFBF5AF2).copy(alpha = 0.22f),
        chatBubblePmBorder = Color(0xFFBF5AF2).copy(alpha = 0.42f),
        chatBubbleFailedTint = Color(0xFFFF453A).copy(alpha = 0.20f),
        chatBubbleFailedBorder = Color(0xFFFF453A).copy(alpha = 0.48f),
        chatGlassPillBackground = Color(0xFF2C2C2E).copy(alpha = 0.82f),
        chatGlassPillBorder = Color.White.copy(alpha = 0.12f),
        stickySenderPillBackground = Color(0xFF36363A).copy(alpha = 0.94f),
        stickySenderPillBorder = Color.Transparent,
        stickySenderPillBorderBottom = Color.Transparent,
        // White text on #000000 @ 0.56 over pure white photos = 4.94:1 (>= 4.5:1 WCAG AA).
        imessagePhotoBadgeBg = Color.Black.copy(alpha = 0.56f),
        imessagePhotoBadgeBorder = Color.White.copy(alpha = 0.24f),
        expiredMediaBg = Color(0xFF292B30),
        expiredMediaBorder = Color.White.copy(alpha = 0.12f),
        expiredMediaIcon = Color(0xFFBDC4D1),
        expiredMediaTitle = Color(0xFFDBE0EB),
        expiredMediaCaption = Color(0xFFADB5C4),
        imessagePhotoStackShadow = Color.Black.copy(alpha = 0.35f),
        imessageSingleImageBorder = Color.White.copy(alpha = 0.14f),
        systemGray2 = Color(0xFF8E8E93).copy(alpha = 0.65f),
        systemGray3 = Color(0xFF8E8E93).copy(alpha = 0.50f),
        systemGray4 = Color(0xFF8E8E93).copy(alpha = 0.35f),
        systemGray5 = Color(0xFF8E8E93).copy(alpha = 0.20f),
        vadRed = Color(0xFFFF453A),
        vadYellow = Color(0xFFFFD60A),
        vadGreen = Color(0xFF30D158),
        pttStandby = Color(0xFF0A84FF),
        pttActive = Color(0xFFFF453A),
    )

    val LightPalette = NeoMumblePalette(
        isDark = false,
        background = Color(0xFFF2F2F7),
        secondaryBackground = Color(0xFFFFFFFF),
        glassSurface = Color.White.copy(alpha = 0.90f),
        glassElevated = Color.White.copy(alpha = 0.96f),
        glassBorder = Color.Black.copy(alpha = 0.08f),
        glassShadow = Color.Black.copy(alpha = 0.10f),
        glassShadowElevation = 4.dp,
        // Focused macOS #942 Light top inner rim (crisp white specular edge).
        glassSpecularHighlight = Color.White.copy(alpha = 0.85f),
        // Measured #942 sheet scrim (parent dim ratio 0.800 => black @ 0.20).
        sheetScrim = Color.Black.copy(alpha = 0.20f),
        outgoingBubbleShadow = Color(0xFF0A84FF).copy(alpha = 0.26f),
        toastShadow = Color.Black.copy(alpha = 0.14f),
        overPhotoChromeBg = Color.Black.copy(alpha = 0.56f),
        clearGlassSurface = Color.White.copy(alpha = 0.88f),
        clearGlassBorder = Color.Black.copy(alpha = 0.06f),
        labelPrimary = Color(0xFF000000),
        labelSecondary = Color(0xFF6C6C70),
        labelTertiary = Color(0xFF8E8E93),
        accentBlue = Color(0xFF007AFF),
        // High-contrast blue-teal self-ID accent matching Apple `Color.mumboSelfAccent(for: .light)`:
        // #0070B8 on #FFFFFF = 5.24:1, #F2F2F7 = 4.69:1 (>= 4.5:1 WCAG AA)
        selfAccent = Color(0xFF0070B8),
        accentPurple = Color(0xFF5856D6),
        activeGreen = Color(0xFF28CD41),
        activeGreenGlow = Color(0xFF34C759).copy(alpha = 0.35f),
        warningOrange = Color(0xFFFF9500),
        warningYellow = Color(0xFFFFCC00),
        dangerRed = Color(0xFFFF3B30),
        redGlassCapsule = Color(0xFFFF3B30).copy(alpha = 0.16f),
        activeChannelTint = Color(0xFF007AFF).copy(alpha = 0.22f),
        activeChannelBorder = Color(0xFF007AFF).copy(alpha = 0.28f),
        // WCAG AA green on Light active row (#BDD8F9): 5.36:1 (>= 4.5:1).
        activeChannelTitle = Color(0xFF1B5E20),
        userRowTint = Color(0xFF5856D6).copy(alpha = 0.24f),
        userRowBorder = Color(0xFF5856D6).copy(alpha = 0.24f),
        normalRowTint = Color.White.copy(alpha = 0.95f),
        countBadgeBackground = Color.Black.copy(alpha = 0.09f),
        countBadgeContent = Color(0xFF3C3C43),
        // WCAG AA contrast: #FFFFFF on #D70015 = 5.38:1 (>= 4.5:1)
        unreadBadgeBackground = Color(0xFFD70015),
        unreadBadgeContent = Color(0xFFFFFFFF),
        orangeBadgeBackground = Color(0xFFFF9500).copy(alpha = 0.18f),
        chatBubbleOutgoing = Color(0xFF148AFF),
        chatBubbleIncoming = Color(0xFFE9E9EB),
        chatBubbleOutgoingStart = Color(0xFF148AFF),
        chatBubbleOutgoingEnd = Color(0xFF0570F5),
        chatBubbleOutgoingBorder = Color.White.copy(alpha = 0.30f),
        chatBubbleIncomingGlass = Color(0xFFE9E9EC).copy(alpha = 0.88f),
        chatBubbleIncomingBorder = Color.Black.copy(alpha = 0.08f),
        chatBubbleFriendTint = Color(0xFFFF2D55).copy(alpha = 0.13f),
        chatBubbleFriendBorder = Color(0xFFFF2D55).copy(alpha = 0.36f),
        chatBubblePmTint = Color(0xFFAF52DE).copy(alpha = 0.14f),
        chatBubblePmBorder = Color(0xFFAF52DE).copy(alpha = 0.42f),
        chatBubbleFailedTint = Color(0xFFFF3B30).copy(alpha = 0.12f),
        chatBubbleFailedBorder = Color(0xFFFF3B30).copy(alpha = 0.48f),
        chatGlassPillBackground = Color.White.copy(alpha = 0.86f),
        chatGlassPillBorder = Color.Black.copy(alpha = 0.08f),
        stickySenderPillBackground = Color.White.copy(alpha = 0.94f),
        stickySenderPillBorder = Color.Transparent,
        stickySenderPillBorderBottom = Color.Transparent,
        imessagePhotoBadgeBg = Color.Black.copy(alpha = 0.58f),
        imessagePhotoBadgeBorder = Color.White.copy(alpha = 0.24f),
        expiredMediaBg = Color(0xFFF0F2F5),
        expiredMediaBorder = Color.Black.copy(alpha = 0.10f),
        expiredMediaIcon = Color(0xFF575C69),
        expiredMediaTitle = Color(0xFF383D47),
        expiredMediaCaption = Color(0xFF5C616E),
        imessagePhotoStackShadow = Color.Black.copy(alpha = 0.14f),
        imessageSingleImageBorder = Color.Black.copy(alpha = 0.08f),
        systemGray2 = Color(0xFF8E8E93).copy(alpha = 0.65f),
        systemGray3 = Color(0xFF8E8E93).copy(alpha = 0.50f),
        systemGray4 = Color(0xFF8E8E93).copy(alpha = 0.35f),
        systemGray5 = Color(0xFF8E8E93).copy(alpha = 0.20f),
        vadRed = Color(0xFFFF3B30),
        vadYellow = Color(0xFFFFCC00),
        vadGreen = Color(0xFF34C759),
        pttStandby = Color(0xFF007AFF),
        pttActive = Color(0xFFFF3B30),
    )

    val CompactMetrics = NeoMumbleMetrics(
        isWideLayout = false,
        paneHorizontalPadding = 16.dp,
        rowSpacing = 7.dp,
        rowPaddingVertical = 6.dp,
        rowPaddingHorizontal = 12.dp,
        rowCornerRadius = 13.dp,
        rowMinHeight = 36.dp,
        indentUnit = 16.dp,
        favouriteRowCornerRadius = 27.dp,
        favouriteRowPaddingH = 20.dp,
        favouriteRowPaddingV = 16.dp,
        favouriteRowSpacing = 12.dp,
        toastMaxWidth = Dp.Unspecified,
    )

    val WideMetrics = NeoMumbleMetrics(
        isWideLayout = true,
        paneHorizontalPadding = 16.dp,
        rowSpacing = 6.dp,
        rowPaddingVertical = 4.dp,
        rowPaddingHorizontal = 10.dp,
        rowCornerRadius = 12.dp,
        rowMinHeight = 30.dp,
        indentUnit = 12.dp,
        favouriteRowCornerRadius = 18.dp,
        favouriteRowPaddingH = 16.dp,
        favouriteRowPaddingV = 12.dp,
        favouriteRowSpacing = 10.dp,
        toastMaxWidth = 620.dp,
    )

    fun paletteFor(darkTheme: Boolean): NeoMumblePalette =
        if (darkTheme) DarkPalette else LightPalette

    fun metricsFor(isWideLayout: Boolean): NeoMumbleMetrics =
        if (isWideLayout) WideMetrics else CompactMetrics

    /**
     * Hysteresis split-view calculation matching `ChannelView.swift` (`design-tokens.md` §5):
     * - Deactivates when width `< 602dp`
     * - Activates when width `> 626dp`
     * - Preserves previous state in `[602, 626]` to prevent jitter.
     */
    fun resolveSplitLayout(widthDp: Float, currentlySplit: Boolean): Boolean = when {
        widthDp < SPLIT_DEACTIVATE_WIDTH_DP -> false
        widthDp > SPLIT_ACTIVATE_WIDTH_DP -> true
        else -> currentlySplit
    }

    /**
     * Color grade for WebRTC / server ping RTT matching `ServerPingModel.swift` (`design-tokens.md` §3.2):
     * - `<= 125ms`: green
     * - `126..250ms`: yellow
     * - `> 250ms`: red
     */
    fun latencyColor(rttMs: Double, palette: NeoMumblePalette): Color = when {
        rttMs <= PING_GOOD_MAX_MS -> palette.activeGreen
        rttMs <= PING_FAIR_MAX_MS -> palette.warningYellow
        else -> palette.dangerRed
    }
}

val LocalNeoMumblePalette = staticCompositionLocalOf<NeoMumblePalette> {
    NeoMumbleTokens.DarkPalette
}

@Composable
fun rememberNeoMumblePalette(): NeoMumblePalette = LocalNeoMumblePalette.current

fun NeoMumblePalette.glassBorderStroke(highlight: Color? = null): BorderStroke =
    BorderStroke(width = 1.dp, color = highlight ?: glassBorder)

fun Modifier.neoGlassShadow(
    palette: NeoMumblePalette,
    shape: Shape,
    elevation: Dp = palette.glassShadowElevation,
): Modifier = if (!palette.isDark && elevation > 0.dp) {
    this.shadow(
        elevation = elevation,
        shape = shape,
        ambientColor = palette.glassShadow,
        spotColor = palette.glassShadow,
    )
} else {
    this
}

/**
 * Zero-shader top specular rim replicating the focused macOS `#942` `0.75 pt` inner highlight
 * (`#FFFFFF` Light / `white @ 0.24` Dark). Safe on API 24–36 and inside scrolling `LazyColumn` cards.
 */
fun Modifier.glassSpecularRim(
    palette: NeoMumblePalette,
    shape: Shape,
    strokeWidth: Dp = NeoMumbleTokens.GlassSpecularStrokeWidth,
    enabled: Boolean = true,
): Modifier = if (enabled) {
    this.border(
        width = strokeWidth,
        brush = Brush.verticalGradient(
            0.0f to palette.glassSpecularHighlight,
            0.45f to Color.Transparent,
        ),
        shape = shape,
    )
} else {
    this
}

fun glassCapsuleShape(): Shape = MochiCapsule
fun glassRoundedShape(radius: Dp): Shape = MochiRoundedRectangle(radius)
fun g2CapsuleShape(): Shape = MochiCapsule
fun g2RoundedShape(radius: Dp): Shape = MochiRoundedRectangle(radius)
fun g2SheetTopShape(radius: Dp = 28.dp): Shape =
    ContinuousRoundedRectangle(radius, radius, 0.dp, 0.dp, MochiContinuity)

/**
 * Cross-platform Liquid Glass material tier policy (`docs/ui-reference/liquid-glass-materials/README.md`).
 *
 * Strictly enforces the scroll-performance red line (`#669`): scrolling rows inside
 * virtualized `LazyColumn`s MUST always resolve to [SOLID_FALLBACK] regardless of API level.
 */
enum class LiquidGlassTier {
    /** API 33+ static floating chrome with real-time AGSL `RuntimeShader` refraction. */
    REFRACTIVE_AGSL,

    /** API 29–32 static floating chrome with frosted blur (`legacyFullLiquidGlass == false`). */
    FROSTED_BLUR,

    /** API 24–28, reduced transparency, or any scrolling row (zero shader / backdrop capture). */
    SOLID_FALLBACK,
}

/**
 * Pure-Kotlin material tier resolver (safe for offline JVM unit tests).
 */
fun resolveLiquidGlassTier(
    sdkInt: Int,
    reducedMotion: Boolean = false,
    reducedTransparency: Boolean = false,
    isScrollingRow: Boolean = false,
): LiquidGlassTier = when {
    isScrollingRow -> LiquidGlassTier.SOLID_FALLBACK
    reducedTransparency -> LiquidGlassTier.SOLID_FALLBACK
    sdkInt >= 33 -> LiquidGlassTier.REFRACTIVE_AGSL
    sdkInt in 29..32 -> LiquidGlassTier.FROSTED_BLUR
    else -> LiquidGlassTier.SOLID_FALLBACK
}

/**
 * Returns whether soft scroll-edge blur (`RenderEffect` on API 31+) is permitted.
 */
fun resolveScrollEdgeUsesBlur(
    sdkInt: Int,
    reducedTransparency: Boolean = false,
): Boolean = !reducedTransparency && sdkInt >= 31

/**
 * Default policy guard: per-frame GLSL refraction on API 29–32 MUST remain disabled
 * by default so older devices avoid frame drops.
 */
const val DEFAULT_LEGACY_FULL_LIQUID_GLASS: Boolean = false

fun isLegacyFullLiquidGlassDefaultDisabled(): Boolean =
    MochiGraphics.legacyFullLiquidGlass == DEFAULT_LEGACY_FULL_LIQUID_GLASS

/**
 * iOS-matched spring motion presets mapped to [MochiMotionTokens].
 */
enum class LiquidGlassMotionToken {
    CONTROL,
    POP,
    PRESENT,
    SETTLE,
    QUICK_SETTLE,
    PRESS_DOWN,
    PRESS_RELEASE,
}

/**
 * Returns a [MochiMotionTokens] spring spec, or [snap] immediately when [reducedMotion] is true.
 */
fun resolveLiquidGlassSpringSpec(
    token: LiquidGlassMotionToken,
    reducedMotion: Boolean,
): FiniteAnimationSpec<Float> {
    if (reducedMotion) return snap()
    return when (token) {
        LiquidGlassMotionToken.CONTROL -> MochiMotionTokens.Control
        LiquidGlassMotionToken.POP -> MochiMotionTokens.Pop
        LiquidGlassMotionToken.PRESENT -> MochiMotionTokens.Present
        LiquidGlassMotionToken.SETTLE -> MochiMotionTokens.Settle
        LiquidGlassMotionToken.QUICK_SETTLE -> MochiMotionTokens.QuickSettle
        LiquidGlassMotionToken.PRESS_DOWN -> MochiMotionTokens.PressDown
        LiquidGlassMotionToken.PRESS_RELEASE -> MochiMotionTokens.PressRelease
    }
}

/**
 * Generic typed helper for Dp/Offset/Color animated state using [MochiMotionTokens]
 * with immediate [snap] fallback when [reducedMotion] is enabled.
 */
fun <T> resolveLiquidGlassMotionSpec(
    token: LiquidGlassMotionToken,
    reducedMotion: Boolean,
): FiniteAnimationSpec<T> {
    if (reducedMotion) return snap()
    val floatSpec = resolveLiquidGlassSpringSpec(token, reducedMotion = false)
    return if (floatSpec is androidx.compose.animation.core.SpringSpec<Float>) {
        androidx.compose.animation.core.spring(
            dampingRatio = floatSpec.dampingRatio,
            stiffness = floatSpec.stiffness,
        )
    } else {
        snap()
    }
}

/**
 * Exact layout metrics and WCAG AA semantic colors replicated from
 * `docs/ui-reference/mentions-and-direct-messages/README.md` Part 1 (`#570`).
 */
object MentionTokens {
    val PopoverCornerRadius: Dp = 14.dp
    val PopoverRowHeight: Dp = 40.dp
    const val PopoverMaxVisibleRows: Int = 6
    val PopoverMaxHeight: Dp = 252.dp
    val PopoverHorizontalPadding: Dp = 8.dp
    val PopoverVerticalPadding: Dp = 6.dp
    val PopoverRowHorizontalPadding: Dp = 10.dp
    val PopoverRowCornerRadius: Dp = 9.dp
    val PopoverAvatarSize: Dp = 24.dp
    val PopoverBottomSpacing: Dp = 6.dp
    val PillCornerRadius: Dp = 6.dp
    val HighlightAccentBarWidth: Dp = 3.dp
    val SidebarBadgeMinWidth: Dp = 18.dp
    val SidebarBadgeHeight: Dp = 18.dp
    val PresenceDotSize: Dp = 6.dp

    /** `#FFFFFF` on `#B45309` = 5.02:1 WCAG AA contrast in both Light and Dark. */
    val BadgeFill: Color = Color(0xFFB45309)
    val BadgeContent: Color = Color.White

    fun accentBarColor(isDark: Boolean): Color =
        if (isDark) Color(0xFFFBBF24) else Color(0xFFD97706)

    fun bubbleWashColor(isDark: Boolean): Color =
        if (isDark) Color(0xFFF59E0B).copy(alpha = 0.16f) else Color(0xFFF59E0B).copy(alpha = 0.11f)

    fun bubbleBorderColor(isDark: Boolean): Color =
        if (isDark) Color(0xFFFBBF24).copy(alpha = 0.46f) else Color(0xFFD97706).copy(alpha = 0.42f)

    fun selfPillTextColor(isDark: Boolean): Color =
        if (isDark) Color(0xFFFCD34D) else Color(0xFF92400E)

    fun selfPillBgColor(isDark: Boolean): Color =
        if (isDark) Color(0xFFF59E0B).copy(alpha = 0.24f) else Color(0xFFF59E0B).copy(alpha = 0.20f)

    fun userPillTextColor(isDark: Boolean): Color =
        if (isDark) Color(0xFF93C5FD) else Color(0xFF1D4ED8)

    fun userPillBgColor(isDark: Boolean): Color =
        if (isDark) Color(0xFF3B82F6).copy(alpha = 0.24f) else Color(0xFF2563EB).copy(alpha = 0.12f)

    /** Dark translucent pill fill on outgoing blue bubbles (`5.28:1–7.22:1` WCAG AA). */
    val OutgoingPillBg: Color = Color.Black.copy(alpha = 0.24f)
    val OutgoingPillText: Color = Color.White

    fun selectionRowColor(accentBlue: Color, isDark: Boolean): Color =
        accentBlue.copy(alpha = if (isDark) 0.28f else 0.14f)
}

/**
 * Exact layout metrics and WCAG AA semantic colors replicated from
 * `docs/ui-reference/mentions-and-direct-messages/README.md` Part 2 (`#572`).
 */
object DirectMessageTokens {
    val SectionHeaderHeight: Dp = 28.dp
    val RowCornerRadius: Dp = 10.dp
    val RowHorizontalPadding: Dp = 8.dp
    val RowVerticalPadding: Dp = 6.dp
    val RowAvatarSize: Dp = 32.dp
    val HeaderAvatarSize: Dp = 30.dp
    val HeaderMinHeight: Dp = 52.dp
    val OnlineDotSize: Dp = 8.dp
    val OnlineDotBorderWidth: Dp = 1.5.dp
    val BadgeMinWidth: Dp = 18.dp
    val BadgeHeight: Dp = 18.dp
    val PickerAvatarSize: Dp = 28.dp
    val PickerRowHeight: Dp = 44.dp
    val BackButtonHeight: Dp = 28.dp
    val BackButtonHorizontalPadding: Dp = 11.dp
    val EmptyStateAvatarSize: Dp = 56.dp

    /** `#FFFFFF` on `#D70015` = 5.38:1 WCAG AA contrast (Light). */
    val UnreadBadgeFill: Color = Color(0xFFD70015)
    val UnreadBadgeContent: Color = Color.White

    /**
     * Accessible Apple red DM unread badge fill matching `NeoMumblePalette.unreadBadgeBackground`:
     * `#C62828` (Dark, 5.62:1 vs `#FFFFFF`) / `#D70015` (Light, 5.38:1 vs `#FFFFFF`).
     */
    fun unreadBadgeFill(isDark: Boolean): Color =
        if (isDark) Color(0xFFC62828) else Color(0xFFD70015)

    /** Back-to-channel capsule: 5.48:1 (Light) / 6.95:1 (Dark). */
    fun backButtonTextColor(isDark: Boolean): Color =
        if (isDark) Color(0xFF93C5FD) else Color(0xFF1D4ED8)

    fun backButtonFillColor(isDark: Boolean): Color =
        if (isDark) Color(0xFF1F354D) else Color(0xFFDDEAF7)

    fun selectedRowFill(accentBlue: Color, isDark: Boolean): Color =
        accentBlue.copy(alpha = if (isDark) 0.28f else 0.14f)
}
