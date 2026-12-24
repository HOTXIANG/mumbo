package com.mumbo.core.network

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ChannelTreeTest {

    private fun channel(
        id: String,
        parentId: String? = null,
        name: String = id,
        description: String = "",
        position: Int = 0,
    ) = Channel(
        id = id,
        parentId = parentId,
        name = name,
        description = description,
        position = position,
        roomName = "mumbo-$id",
        createdAt = "2026-12-24T12:00:00Z",
    )

    @Test
    fun `buildChannelTree sorts siblings by position then name then id`() {
        val channels = listOf(
            channel("root", parentId = null, name = "Root", position = 0),
            channel("z", parentId = "root", name = "Zulu", position = 1),
            channel("b", parentId = "root", name = "alpha", position = 1),
            channel("a", parentId = "root", name = "Alpha", position = 1),
            channel("first", parentId = "root", name = "Lobby", position = 0),
            channel("sub", parentId = "first", name = "Quiet Corner", position = 0),
        )

        val tree = buildChannelTree(channels)
        assertEquals(1, tree.size)
        val rootChildren = tree[0].children
        assertEquals(listOf("first", "a", "b", "z"), rootChildren.map { it.channel.id })
        assertEquals(listOf("sub"), rootChildren[0].children.map { it.channel.id })
    }

    @Test
    fun `buildChannelTree promotes orphaned channels to roots`() {
        val channels = listOf(
            channel("root", parentId = null, name = "Root", position = 0),
            channel("orphan", parentId = "missing-parent", name = "Orphan", position = 1),
        )

        val tree = buildChannelTree(channels)
        assertEquals(listOf("root", "orphan"), tree.map { it.channel.id })
    }

    @Test
    fun `flattenChannelTree computes expected indentation depths`() {
        val tree = buildChannelTree(
            listOf(
                channel("root", null, "Root", position = 0),
                channel("child", "root", "Child", position = 0),
                channel("grandchild", "child", "Grandchild", position = 0),
            ),
        )
        val rows = flattenChannelTree(tree)
        assertEquals(
            listOf("root" to 0, "child" to 1, "grandchild" to 2),
            rows.map { it.channel.id to it.depth },
        )
    }

    @Test
    fun `filterChannelTree preserves ancestors for matching channel or participant`() {
        val tree = buildChannelTree(
            listOf(
                channel("root", null, "Root", position = 0),
                channel("games", "root", "Games", description = "Casual play", position = 0),
                channel("raid", "games", "Raid Night", position = 0),
                channel("work", "root", "Work", position = 1),
            ),
        )

        val byChannel = filterChannelTree(tree, "raid")
        assertEquals(listOf("root", "games", "raid"), flattenChannelTree(byChannel).map { it.channel.id })

        val byParticipant = filterChannelTree(
            nodes = tree,
            query = "alice",
            participantTermsByChannel = mapOf("work" to listOf("Alice Smith", "alice")),
        )
        assertEquals(listOf("root", "work"), flattenChannelTree(byParticipant).map { it.channel.id })

        val noMatch = filterChannelTree(tree, "nonexistent")
        assertTrue(noMatch.isEmpty())
    }
}
