package com.mumbo.feature.channels

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MessageCopyActionPolicyTest {

    @Test
    fun `null or empty selection resolves to COPY_MESSAGE with exact raw body`() {
        val spacedBody = "  Hello world  \n"
        val nullSelectionEn = MessageCopyActionPolicy.resolve(
            body = spacedBody,
            deletedAt = null,
            selectedText = null,
            isChinese = false,
        )
        assertEquals(
            MessageCopyAction(
                kind = MessageCopyActionKind.COPY_MESSAGE,
                label = "Copy",
                text = spacedBody,
            ),
            nullSelectionEn,
        )

        val emptySelectionZh = MessageCopyActionPolicy.resolve(
            body = spacedBody,
            deletedAt = "   ",
            selectedText = "",
            isChinese = true,
        )
        assertEquals(
            MessageCopyAction(
                kind = MessageCopyActionKind.COPY_MESSAGE,
                label = "复制",
                text = spacedBody,
            ),
            emptySelectionZh,
        )
    }

    @Test
    fun `emoji only message preserves raw spacing and resolves to COPY_MESSAGE without selection`() {
        val rawEmoji = " 😀  🔥 "
        assertEquals(
            MessageCopyAction(
                kind = MessageCopyActionKind.COPY_MESSAGE,
                label = "Copy",
                text = rawEmoji,
            ),
            MessageCopyActionPolicy.resolve(
                body = rawEmoji,
                deletedAt = null,
                selectedText = null,
                isChinese = false,
            ),
        )
        assertEquals(
            MessageCopyAction(
                kind = MessageCopyActionKind.COPY_SELECTED_TEXT,
                label = "复制所选文本",
                text = "🔥",
            ),
            MessageCopyActionPolicy.resolve(
                body = rawEmoji,
                deletedAt = null,
                selectedText = "🔥",
                isChinese = true,
            ),
        )
    }

    @Test
    fun `non empty selection resolves to COPY_SELECTED_TEXT with verbatim substring`() {
        val en = MessageCopyActionPolicy.resolve(
            body = "Hello Mumbo team",
            deletedAt = null,
            selectedText = " Mumbo ",
            isChinese = false,
        )
        assertEquals(
            MessageCopyAction(
                kind = MessageCopyActionKind.COPY_SELECTED_TEXT,
                label = "Copy Selected Text",
                text = " Mumbo ",
            ),
            en,
        )

        val zh = MessageCopyActionPolicy.resolve(
            body = "你好 Mumbo 团队",
            deletedAt = null,
            selectedText = "Mumbo",
            isChinese = true,
        )
        assertEquals(
            MessageCopyAction(
                kind = MessageCopyActionKind.COPY_SELECTED_TEXT,
                label = "复制所选文本",
                text = "Mumbo",
            ),
            zh,
        )

        val whitespaceSelection = MessageCopyActionPolicy.resolve(
            body = "Hello world",
            deletedAt = null,
            selectedText = " ",
            isChinese = false,
        )
        assertEquals(MessageCopyActionKind.COPY_SELECTED_TEXT, whitespaceSelection.kind)
        assertEquals(" ", whitespaceSelection.text)

        val zwjEmoji = "👨‍👩‍👧‍👦"
        assertEquals(
            MessageCopyAction(
                kind = MessageCopyActionKind.COPY_SELECTED_TEXT,
                label = "Copy Selected Text",
                text = zwjEmoji,
            ),
            MessageCopyActionPolicy.resolve(
                body = "Family $zwjEmoji photo",
                deletedAt = null,
                selectedText = zwjEmoji,
                isChinese = false,
            ),
        )

        val multilineCjk = "第一行你好\n第二行世界"
        assertEquals(
            MessageCopyAction(
                kind = MessageCopyActionKind.COPY_SELECTED_TEXT,
                label = "复制所选文本",
                text = multilineCjk,
            ),
            MessageCopyActionPolicy.resolve(
                body = "前缀\n$multilineCjk\n后缀",
                deletedAt = null,
                selectedText = multilineCjk,
                isChinese = true,
            ),
        )
    }

    @Test
    fun `deleted message or empty body resolves to NONE`() {
        val expectedNone = MessageCopyAction(
            kind = MessageCopyActionKind.NONE,
            label = "",
            text = "",
        )
        assertEquals(
            expectedNone,
            MessageCopyActionPolicy.resolve(
                body = "Deleted text",
                deletedAt = "2026-12-27T09:00:00Z",
                selectedText = "Deleted",
                isChinese = false,
            ),
        )
        assertEquals(
            expectedNone,
            MessageCopyActionPolicy.resolve(
                body = "Deleted text",
                deletedAt = "2026-12-27T09:00:00Z",
                selectedText = null,
                isChinese = true,
            ),
        )
        assertEquals(
            expectedNone,
            MessageCopyActionPolicy.resolve(
                body = "",
                deletedAt = null,
                selectedText = null,
                isChinese = false,
            ),
        )
        assertEquals(
            expectedNone,
            MessageCopyActionPolicy.resolve(
                body = "",
                deletedAt = null,
                selectedText = "stale",
                isChinese = true,
            ),
        )
    }

    @Test
    fun `label helpers return localized strings`() {
        assertEquals("Copy", MessageCopyActionPolicy.copyMessageLabel(isChinese = false))
        assertEquals("复制", MessageCopyActionPolicy.copyMessageLabel(isChinese = true))
        assertEquals("Copy Selected Text", MessageCopyActionPolicy.copySelectedTextLabel(isChinese = false))
        assertEquals("复制所选文本", MessageCopyActionPolicy.copySelectedTextLabel(isChinese = true))
    }

    @Test
    fun `shouldOpenUnifiedMenuOnSecondaryPress enforces full gating matrix`() {
        for (isSecondaryPressed in listOf(false, true)) {
            for (isDeleted in listOf(false, true)) {
                for (isSystem in listOf(false, true)) {
                    for (hasAction in listOf(false, true)) {
                        val actual = MessageCopyActionPolicy.shouldOpenUnifiedMenuOnSecondaryPress(
                            isSecondaryPressed = isSecondaryPressed,
                            isDeleted = isDeleted,
                            isSystem = isSystem,
                            hasCopyOrOtherAction = hasAction,
                        )
                        val expected = isSecondaryPressed && !isDeleted && !isSystem && hasAction
                        if (expected) {
                            assertTrue(
                                "Expected true for secondary=$isSecondaryPressed, deleted=$isDeleted, system=$isSystem, action=$hasAction",
                                actual,
                            )
                        } else {
                            assertFalse(
                                "Expected false for secondary=$isSecondaryPressed, deleted=$isDeleted, system=$isSystem, action=$hasAction",
                                actual,
                            )
                        }
                    }
                }
            }
        }
    }
}
