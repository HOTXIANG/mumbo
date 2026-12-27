package com.mumbo.feature.channels

import androidx.compose.ui.text.font.FontWeight
import com.mumbo.core.network.Channel
import com.mumbo.core.network.EffectivePermissions
import com.mumbo.core.network.FlatChannelRow
import com.mumbo.feature.channels.ui.ChannelLeadingIconKind
import com.mumbo.feature.channels.ui.ChannelLockState
import com.mumbo.feature.channels.ui.ChannelPresentationKind
import com.mumbo.feature.channels.ui.ChannelRowPresentation
import com.mumbo.feature.channels.ui.ChannelRowTapAction
import com.mumbo.feature.channels.ui.filterCollapsedChannelRows
import com.mumbo.feature.channels.ui.resolveChannelLockState
import com.mumbo.feature.channels.ui.resolveChannelPresentationKind
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChannelTreeCategoryPresentationTest {

    private fun makeChannel(
        id: String,
        name: String = id,
        parentId: String? = null,
        hasPassword: Boolean = false,
        enterPermission: Boolean? = true,
    ): Channel = Channel(
        id = id,
        parentId = parentId,
        name = name,
        roomName = "room-$id",
        createdAt = "2026-12-27T00:00:00Z",
        hasPassword = hasPassword,
        myPermissions = enterPermission?.let { EffectivePermissions(enter = it) },
    )

    @Test
    fun `missing permissions default to enterable and restricted overrides password`() {
        val missingOpen = makeChannel(id = "open-nil", hasPassword = false, enterPermission = null)
        assertEquals(ChannelLockState.OPEN, resolveChannelLockState(missingOpen))
        assertEquals(
            ChannelPresentationKind.CHANNEL,
            resolveChannelPresentationKind(missingOpen, hasChildren = false),
        )
        assertEquals(
            ChannelPresentationKind.CHANNEL,
            resolveChannelPresentationKind(missingOpen, hasChildren = true),
        )

        val missingPassword = makeChannel(id = "pw-nil", hasPassword = true, enterPermission = null)
        assertEquals(ChannelLockState.PASSWORD_PROTECTED, resolveChannelLockState(missingPassword))
        assertEquals(
            ChannelPresentationKind.PASSWORD_CHANNEL,
            resolveChannelPresentationKind(missingPassword, hasChildren = false),
        )

        val restrictedAndPasswordParent = makeChannel(
            id = "cat-pw",
            hasPassword = true,
            enterPermission = false,
        )
        assertEquals(ChannelLockState.RESTRICTED, resolveChannelLockState(restrictedAndPasswordParent))
        assertEquals(
            ChannelPresentationKind.CATEGORY_FOLDER,
            resolveChannelPresentationKind(restrictedAndPasswordParent, hasChildren = true),
        )

        val restrictedAndPasswordLeaf = makeChannel(
            id = "leaf-pw",
            hasPassword = true,
            enterPermission = false,
        )
        assertEquals(
            ChannelPresentationKind.RESTRICTED_CHANNEL,
            resolveChannelPresentationKind(restrictedAndPasswordLeaf, hasChildren = false),
        )

        val resolvedCategory = ChannelRowPresentation.resolve(
            channel = restrictedAndPasswordParent,
            hasChildren = true,
            isCollapsed = true,
        )
        assertEquals(ChannelPresentationKind.CATEGORY_FOLDER, resolvedCategory.kind)
        assertEquals(ChannelLeadingIconKind.FOLDER_CLOSED, resolvedCategory.leadingIconKind)
        assertFalse(resolvedCategory.showsJoinMenuAction)
        assertFalse(resolvedCategory.showsTrailingPasswordBadge)
    }

    @Test
    fun `four presentation kinds map accurately to Apple benchmark tokens`() {
        val openChannel = ChannelRowPresentation.resolve(ChannelPresentationKind.CHANNEL)
        assertTrue(openChannel.kind.isEnterable)
        assertFalse(openChannel.kind.isCategoryFolder)
        assertEquals(ChannelLeadingIconKind.HASH, openChannel.leadingIconKind)
        assertEquals(FontWeight.Medium, openChannel.titleFontWeight)
        assertEquals(0f, openChannel.titleFontSizeDeltaSp, 0.001f)
        assertFalse(openChannel.usesSecondaryTitle)
        assertTrue(openChannel.usesCardSurfaceWhenUnselected)
        assertFalse(openChannel.showsTrailingPasswordBadge)
        assertFalse(openChannel.showsTrailingRestrictedBadge)
        assertTrue(openChannel.showsJoinMenuAction)
        assertEquals(1.0f, openChannel.restingRowAlpha, 0.001f)
        assertEquals(0f, openChannel.topPaddingDp, 0.001f)

        val passwordChannel = ChannelRowPresentation.resolve(ChannelPresentationKind.PASSWORD_CHANNEL)
        assertTrue(passwordChannel.kind.isEnterable)
        assertEquals(ChannelLeadingIconKind.HASH, passwordChannel.leadingIconKind)
        assertTrue(passwordChannel.usesCardSurfaceWhenUnselected)
        assertTrue(passwordChannel.showsTrailingPasswordBadge)
        assertFalse(passwordChannel.showsTrailingRestrictedBadge)
        assertTrue(passwordChannel.showsJoinMenuAction)
        assertEquals(1.0f, passwordChannel.restingRowAlpha, 0.001f)

        val expandedCategory = ChannelRowPresentation.resolve(
            ChannelPresentationKind.CATEGORY_FOLDER,
            isCollapsed = false,
        )
        assertFalse(expandedCategory.kind.isEnterable)
        assertTrue(expandedCategory.kind.isCategoryFolder)
        assertEquals(ChannelLeadingIconKind.FOLDER_OPEN, expandedCategory.leadingIconKind)
        assertEquals(FontWeight.SemiBold, expandedCategory.titleFontWeight)
        assertEquals(-0.5f, expandedCategory.titleFontSizeDeltaSp, 0.001f)
        assertEquals(-0.5f, expandedCategory.leadingIconSizeDeltaDp, 0.001f)
        assertTrue(expandedCategory.usesSecondaryTitle)
        assertFalse(expandedCategory.usesCardSurfaceWhenUnselected)
        assertFalse(expandedCategory.showsTrailingPasswordBadge)
        assertFalse(expandedCategory.showsTrailingRestrictedBadge)
        assertFalse(expandedCategory.showsJoinMenuAction)
        assertEquals(1.0f, expandedCategory.restingRowAlpha, 0.001f)
        assertEquals(2f, expandedCategory.topPaddingDp, 0.001f)

        val collapsedCategory = ChannelRowPresentation.resolve(
            ChannelPresentationKind.CATEGORY_FOLDER,
            isCollapsed = true,
        )
        assertEquals(ChannelLeadingIconKind.FOLDER_CLOSED, collapsedCategory.leadingIconKind)
        assertFalse(collapsedCategory.showsJoinMenuAction)

        val restrictedLeaf = ChannelRowPresentation.resolve(ChannelPresentationKind.RESTRICTED_CHANNEL)
        assertFalse(restrictedLeaf.kind.isEnterable)
        assertFalse(restrictedLeaf.kind.isCategoryFolder)
        assertEquals(ChannelLeadingIconKind.LOCK_SLASH, restrictedLeaf.leadingIconKind)
        assertEquals(FontWeight.Normal, restrictedLeaf.titleFontWeight)
        assertEquals(0f, restrictedLeaf.titleFontSizeDeltaSp, 0.001f)
        assertTrue(restrictedLeaf.usesSecondaryTitle)
        assertFalse(restrictedLeaf.usesCardSurfaceWhenUnselected)
        assertFalse(restrictedLeaf.showsTrailingPasswordBadge)
        assertFalse(restrictedLeaf.showsTrailingRestrictedBadge)
        assertFalse(restrictedLeaf.showsJoinMenuAction)
        assertEquals(0.78f, restrictedLeaf.restingRowAlpha, 0.001f)
        assertEquals(0f, restrictedLeaf.topPaddingDp, 0.001f)
    }

    @Test
    fun `tap and double click gating never join non enterable nodes`() {
        val folderFirst = ChannelRowPresentation.resolveTap(
            kind = ChannelPresentationKind.CATEGORY_FOLDER,
            lastTapUptimeMs = 0L,
            nowUptimeMs = 1_000L,
        )
        assertEquals(ChannelRowTapAction.TOGGLE_COLLAPSE, folderFirst.action)
        assertEquals(0L, folderFirst.nextLastTapUptimeMs)

        val folderDouble = ChannelRowPresentation.resolveTap(
            kind = ChannelPresentationKind.CATEGORY_FOLDER,
            lastTapUptimeMs = 1_000L,
            nowUptimeMs = 1_100L,
        )
        assertEquals(ChannelRowTapAction.TOGGLE_COLLAPSE, folderDouble.action)
        assertEquals(0L, folderDouble.nextLastTapUptimeMs)

        val restrictedFirst = ChannelRowPresentation.resolveTap(
            kind = ChannelPresentationKind.RESTRICTED_CHANNEL,
            lastTapUptimeMs = 0L,
            nowUptimeMs = 2_000L,
        )
        assertEquals(ChannelRowTapAction.SELECT, restrictedFirst.action)
        assertEquals(0L, restrictedFirst.nextLastTapUptimeMs)

        val restrictedDouble = ChannelRowPresentation.resolveTap(
            kind = ChannelPresentationKind.RESTRICTED_CHANNEL,
            lastTapUptimeMs = 2_000L,
            nowUptimeMs = 2_120L,
        )
        assertEquals(ChannelRowTapAction.SELECT, restrictedDouble.action)
        assertEquals(0L, restrictedDouble.nextLastTapUptimeMs)

        val enterableFirst = ChannelRowPresentation.resolveTap(
            kind = ChannelPresentationKind.CHANNEL,
            lastTapUptimeMs = 0L,
            nowUptimeMs = 3_000L,
        )
        assertEquals(ChannelRowTapAction.SELECT, enterableFirst.action)
        assertEquals(3_000L, enterableFirst.nextLastTapUptimeMs)

        val enterableDouble = ChannelRowPresentation.resolveTap(
            kind = ChannelPresentationKind.PASSWORD_CHANNEL,
            lastTapUptimeMs = 3_000L,
            nowUptimeMs = 3_250L,
        )
        assertEquals(ChannelRowTapAction.SELECT_AND_JOIN, enterableDouble.action)
        assertEquals(0L, enterableDouble.nextLastTapUptimeMs)

        val enterableSlowSecond = ChannelRowPresentation.resolveTap(
            kind = ChannelPresentationKind.CHANNEL,
            lastTapUptimeMs = 3_000L,
            nowUptimeMs = 3_500L,
        )
        assertEquals(ChannelRowTapAction.SELECT, enterableSlowSecond.action)
        assertEquals(3_500L, enterableSlowSecond.nextLastTapUptimeMs)
    }

    @Test
    fun `filterCollapsedChannelRows hides nested descendants except when searching`() {
        val rows = listOf(
            FlatChannelRow(makeChannel("root"), depth = 0),
            FlatChannelRow(makeChannel("cat-1", parentId = "root", enterPermission = false), depth = 1),
            FlatChannelRow(makeChannel("child-1", parentId = "cat-1"), depth = 2),
            FlatChannelRow(makeChannel("sub-cat", parentId = "cat-1", enterPermission = false), depth = 2),
            FlatChannelRow(makeChannel("grandchild", parentId = "sub-cat"), depth = 3),
            FlatChannelRow(makeChannel("cat-2", parentId = "root", enterPermission = false), depth = 1),
            FlatChannelRow(makeChannel("child-2", parentId = "cat-2"), depth = 2),
            FlatChannelRow(makeChannel("leaf", parentId = "root"), depth = 1),
        )

        val collapsedCat1 = filterCollapsedChannelRows(
            rows = rows,
            collapsedChannelIds = setOf("cat-1"),
            isSearching = false,
        )
        assertEquals(
            listOf("root", "cat-1", "cat-2", "child-2", "leaf"),
            collapsedCat1.map { it.channel.id },
        )

        val collapsedBoth = filterCollapsedChannelRows(
            rows = rows,
            collapsedChannelIds = setOf("cat-1", "cat-2"),
            isSearching = false,
        )
        assertEquals(
            listOf("root", "cat-1", "cat-2", "leaf"),
            collapsedBoth.map { it.channel.id },
        )

        val searchingOverridesCollapse = filterCollapsedChannelRows(
            rows = rows,
            collapsedChannelIds = setOf("cat-1", "cat-2"),
            isSearching = true,
        )
        assertEquals(rows.map { it.channel.id }, searchingOverridesCollapse.map { it.channel.id })
    }

    @Test
    fun `accessibility labels match Apple reference strings`() {
        assertEquals("Channel", ChannelPresentationKind.CHANNEL.accessibilityLabel)
        assertEquals("Password-protected channel", ChannelPresentationKind.PASSWORD_CHANNEL.accessibilityLabel)
        assertEquals("Category folder", ChannelPresentationKind.CATEGORY_FOLDER.accessibilityLabel)
        assertEquals("Restricted channel", ChannelPresentationKind.RESTRICTED_CHANNEL.accessibilityLabel)
        assertTrue(ChannelPresentationKind.CHANNEL.showsJoinAction)
        assertTrue(ChannelPresentationKind.PASSWORD_CHANNEL.showsJoinAction)
        assertFalse(ChannelPresentationKind.CATEGORY_FOLDER.showsJoinAction)
        assertFalse(ChannelPresentationKind.RESTRICTED_CHANNEL.showsJoinAction)
    }
}
