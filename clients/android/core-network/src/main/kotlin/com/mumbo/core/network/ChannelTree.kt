package com.mumbo.core.network

/**
 * Node in the hierarchical channel tree mirroring `server/`, `core/mumbo-core`, and `clients/apple`.
 */
data class ChannelNode(
    val channel: Channel,
    val children: List<ChannelNode> = emptyList(),
)

/**
 * Flattened representation of a [ChannelNode] with zero-based indentation depth.
 */
data class FlatChannelRow(
    val channel: Channel,
    val depth: Int,
)

/**
 * Builds a deterministic hierarchical channel tree sorted by `(position, name, id)`.
 * Channels whose `parentId` is null or references an unknown channel become top-level roots.
 */
fun buildChannelTree(channels: List<Channel>): List<ChannelNode> {
    val knownIds = channels.mapTo(HashSet(channels.size)) { it.id }
    val grouped = HashMap<String?, MutableList<Channel>>()

    for (channel in channels) {
        val key = channel.parentId?.takeIf { it in knownIds }
        grouped.getOrPut(key) { mutableListOf() }.add(channel)
    }

    val comparator = Comparator<Channel> { lhs, rhs ->
        if (lhs.position != rhs.position) {
            lhs.position.compareTo(rhs.position)
        } else {
            val nameCmp = lhs.name.compareTo(rhs.name, ignoreCase = true)
            if (nameCmp != 0) nameCmp else lhs.id.compareTo(rhs.id)
        }
    }

    val visiting = HashSet<String>()
    fun buildChildren(parentId: String?): List<ChannelNode> {
        val items = grouped[parentId]?.sortedWith(comparator) ?: return emptyList()
        return items.mapNotNull { channel ->
            if (!visiting.add(channel.id)) return@mapNotNull null
            val node = ChannelNode(
                channel = channel,
                children = buildChildren(channel.id),
            )
            visiting.remove(channel.id)
            node
        }
    }

    return buildChildren(null)
}

/**
 * Filters a channel tree by channel name, description, or participant display name/identity.
 * Ancestor channels are preserved when any descendant channel or participant matches.
 */
fun filterChannelTree(
    nodes: List<ChannelNode>,
    query: String,
    participantTermsByChannel: Map<String, List<String>> = emptyMap(),
): List<ChannelNode> {
    val trimmed = query.trim()
    if (trimmed.isEmpty()) return nodes

    fun filterNode(node: ChannelNode): ChannelNode? {
        val filteredChildren = node.children.mapNotNull(::filterNode)
        val channelMatches = node.channel.name.contains(trimmed, ignoreCase = true) ||
            node.channel.description.contains(trimmed, ignoreCase = true)
        val participantMatches = participantTermsByChannel[node.channel.id].orEmpty().any { term ->
            term.contains(trimmed, ignoreCase = true)
        }
        return if (channelMatches || participantMatches || filteredChildren.isNotEmpty()) {
            node.copy(children = filteredChildren)
        } else {
            null
        }
    }

    return nodes.mapNotNull(::filterNode)
}

/**
 * Flattens a hierarchical channel tree in pre-order for `LazyColumn` rendering.
 */
fun flattenChannelTree(nodes: List<ChannelNode>, startDepth: Int = 0): List<FlatChannelRow> {
    val rows = mutableListOf<FlatChannelRow>()
    fun visit(list: List<ChannelNode>, depth: Int) {
        for (node in list) {
            rows.add(FlatChannelRow(node.channel, depth))
            if (node.children.isNotEmpty()) {
                visit(node.children, depth + 1)
            }
        }
    }
    visit(nodes, startDepth)
    return rows
}
