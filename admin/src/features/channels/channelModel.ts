import { OpsAPIError, hasRole } from "../../api/client.ts";
import type {
  AdminRole,
  AdminRoomSummary,
  AudioProfile,
  Channel,
  MediaNode,
  UpdateChannelRequest,
} from "../../api/types.ts";

export interface ChannelTreeNode {
  channel: Channel;
  depth: number;
  isRoot: boolean;
  childCount: number;
  path: string;
}

export interface ChannelEditDraft {
  name: string;
  description: string;
  position: string;
  maxUsers: string;
  parentId: string;
  temporary: boolean;
  audioProfile: AudioProfile;
  e2eeEnabled: boolean;
  allowScreenShare: boolean;
  allowVideo: boolean;
  voiceNodeId: string;
  streamNodeId: string;
  newPassword: string;
  clearPassword: boolean;
}

export interface ChannelPatchOptions {
  allowNodeBindings?: boolean;
}

export interface ResolvedChannelNodes {
  voiceNodeId: string;
  streamNodeId: string;
  isSplit: boolean;
  liveRoomName: string;
}

export type ChannelPatchResult =
  | { ok: true; patch: UpdateChannelRequest; changedFields: string[] }
  | {
      ok: false;
      error:
        | "no_changes"
        | "invalid_name"
        | "invalid_description"
        | "invalid_position"
        | "invalid_max_users"
        | "empty_parent"
        | "password_conflict";
    };

export function canEditChannels(role: AdminRole, fallbackFromRooms = false): boolean {
  if (fallbackFromRooms) return false;
  return hasRole(role, "moderator");
}

function compareChannels(a: Channel, b: Channel): number {
  if (a.position !== b.position) {
    return a.position - b.position;
  }
  const nameA = a.name.toLowerCase();
  const nameB = b.name.toLowerCase();
  if (nameA !== nameB) {
    return nameA.localeCompare(nameB);
  }
  return a.id.localeCompare(b.id);
}

/**
 * Produces a deterministic flattened tree ordering grouped by parent_id and
 * sorted by (position, lowercase name, id) at each level. Orphans (if any)
 * are appended deterministically at depth 0 so no channel is ever dropped.
 */
export function sortChannelsDeterministically(
  channels: ReadonlyArray<Channel>,
): ChannelTreeNode[] {
  const byId = new Map<string, Channel>();
  const childrenByParent = new Map<string, Channel[]>();

  for (const ch of channels) {
    byId.set(ch.id, ch);
  }

  const roots: Channel[] = [];
  for (const ch of channels) {
    const parentId = ch.parent_id;
    if (!parentId || !byId.has(parentId) || parentId === ch.id) {
      roots.push(ch);
      continue;
    }
    const bucket = childrenByParent.get(parentId) ?? [];
    bucket.push(ch);
    childrenByParent.set(parentId, bucket);
  }

  roots.sort(compareChannels);
  for (const bucket of childrenByParent.values()) {
    bucket.sort(compareChannels);
  }

  const result: ChannelTreeNode[] = [];
  const visited = new Set<string>();

  const visit = (ch: Channel, depth: number, ancestorPath: string) => {
    if (visited.has(ch.id)) return;
    visited.add(ch.id);

    const children = childrenByParent.get(ch.id) ?? [];
    const currentPath = ancestorPath ? `${ancestorPath} / ${ch.name}` : ch.name;
    result.push({
      channel: ch,
      depth,
      isRoot: ch.id === "root" || ch.parent_id === null,
      childCount: children.length,
      path: currentPath,
    });

    for (const child of children) {
      visit(child, depth + 1, currentPath);
    }
  };

  for (const root of roots) {
    visit(root, 0, "");
  }

  // Fallback for any disconnected cycle so every node remains visible.
  const remaining = channels.filter((ch) => !visited.has(ch.id)).sort(compareChannels);
  for (const ch of remaining) {
    visit(ch, 0, "");
  }

  return result;
}

/**
 * Filters a flattened channel tree while keeping ancestors of matching
 * descendants visible so hierarchy context is preserved during search.
 */
export function filterChannelTree(
  nodes: ReadonlyArray<ChannelTreeNode>,
  rawQuery: string,
): ChannelTreeNode[] {
  const query = rawQuery.trim().toLowerCase();
  if (!query) return [...nodes];

  const byId = new Map<string, ChannelTreeNode>();
  for (const node of nodes) {
    byId.set(node.channel.id, node);
  }

  const included = new Set<string>();
  for (const node of nodes) {
    const ch = node.channel;
    const matches =
      ch.name.toLowerCase().includes(query) ||
      ch.id.toLowerCase().includes(query) ||
      ch.room_name.toLowerCase().includes(query) ||
      ch.description.toLowerCase().includes(query);

    if (!matches) continue;

    included.add(ch.id);
    let parentId = ch.parent_id;
    const guard = new Set<string>();
    while (parentId && byId.has(parentId) && !guard.has(parentId)) {
      guard.add(parentId);
      included.add(parentId);
      parentId = byId.get(parentId)!.channel.parent_id;
    }
  }

  return nodes.filter((node) => included.has(node.channel.id));
}

export function collectDescendantIds(
  channels: ReadonlyArray<Channel>,
  channelId: string,
): Set<string> {
  const childrenByParent = new Map<string, string[]>();
  for (const ch of channels) {
    if (!ch.parent_id) continue;
    const list = childrenByParent.get(ch.parent_id) ?? [];
    list.push(ch.id);
    childrenByParent.set(ch.parent_id, list);
  }

  const descendants = new Set<string>();
  const stack = [...(childrenByParent.get(channelId) ?? [])];
  while (stack.length > 0) {
    const id = stack.pop()!;
    if (descendants.has(id) || id === channelId) continue;
    descendants.add(id);
    const next = childrenByParent.get(id);
    if (next) stack.push(...next);
  }
  return descendants;
}

export function createChannelEditDraft(channel: Channel): ChannelEditDraft {
  return {
    name: channel.name,
    description: channel.description,
    position: String(channel.position),
    maxUsers: String(channel.max_users),
    parentId: channel.parent_id ?? "",
    temporary: Boolean(channel.temporary),
    audioProfile: channel.audio_profile ?? "voice",
    e2eeEnabled: Boolean(channel.e2ee_enabled),
    allowScreenShare: channel.allow_screen_share ?? true,
    allowVideo: channel.allow_video ?? true,
    voiceNodeId: (channel.voice_node_id ?? "").trim(),
    streamNodeId: (channel.stream_node_id ?? "").trim(),
    newPassword: "",
    clearPassword: false,
  };
}

/**
 * Mirrors server `ResolveVoiceNode` + `ResolveStreamNode` rules so split-node
 * badges match actual LiveKit room routing.
 */
export function resolveEffectiveNodeIds(
  channel: Channel,
  nodes: ReadonlyArray<MediaNode>,
): ResolvedChannelNodes {
  const defaultNode = nodes.find((n) => n.is_default);
  const defaultId = defaultNode?.id || "default";

  const explicitVoice = (channel.voice_node_id ?? "").trim();
  const effectiveVoice = explicitVoice || defaultId;

  const explicitStream = (channel.stream_node_id ?? "").trim();
  let effectiveStream: string;
  if (explicitStream) {
    effectiveStream = explicitStream;
  } else {
    const voiceNode = explicitVoice ? nodes.find((n) => n.id === explicitVoice) : undefined;
    if (voiceNode && voiceNode.enabled && voiceNode.capabilities.includes("stream")) {
      effectiveStream = voiceNode.id;
    } else {
      effectiveStream = defaultId;
    }
  }

  return {
    voiceNodeId: effectiveVoice,
    streamNodeId: effectiveStream,
    isSplit: effectiveVoice !== effectiveStream,
    liveRoomName: `mumbo-live-${channel.id}`,
  };
}

export function isSplitNodeChannel(
  channel: Channel,
  nodes: ReadonlyArray<MediaNode>,
): boolean {
  return resolveEffectiveNodeIds(channel, nodes).isSplit;
}

export function buildChannelUpdatePatch(
  channel: Channel,
  draft: ChannelEditDraft,
  options: ChannelPatchOptions = {},
): ChannelPatchResult {
  const patch: UpdateChannelRequest = {};
  const changedFields: string[] = [];

  const isRoot = channel.id === "root" || channel.parent_id === null;

  const trimmedName = draft.name.trim();
  if (trimmedName.length === 0 || trimmedName.length > 64) {
    return { ok: false, error: "invalid_name" };
  }
  if (!isRoot && trimmedName !== channel.name) {
    patch.name = trimmedName;
    changedFields.push("name");
  }

  if (draft.description.length > 512) {
    return { ok: false, error: "invalid_description" };
  }
  if (draft.description !== channel.description) {
    patch.description = draft.description;
    changedFields.push("description");
  }

  if (!/^\d+$/.test(draft.position.trim())) {
    return { ok: false, error: "invalid_position" };
  }
  const position = Number.parseInt(draft.position.trim(), 10);
  if (!Number.isSafeInteger(position) || position < 0) {
    return { ok: false, error: "invalid_position" };
  }
  if (position !== channel.position) {
    patch.position = position;
    changedFields.push("position");
  }

  if (!/^\d+$/.test(draft.maxUsers.trim())) {
    return { ok: false, error: "invalid_max_users" };
  }
  const maxUsers = Number.parseInt(draft.maxUsers.trim(), 10);
  if (!Number.isSafeInteger(maxUsers) || maxUsers < 0) {
    return { ok: false, error: "invalid_max_users" };
  }
  if (maxUsers !== channel.max_users) {
    patch.max_users = maxUsers;
    changedFields.push("max_users");
  }

  if (!isRoot) {
    const trimmedParent = draft.parentId.trim();
    if (!trimmedParent) {
      return { ok: false, error: "empty_parent" };
    }
    if (trimmedParent !== (channel.parent_id ?? "")) {
      patch.parent_id = trimmedParent;
      changedFields.push("parent_id");
    }
    if (draft.temporary !== Boolean(channel.temporary)) {
      patch.temporary = draft.temporary;
      changedFields.push("temporary");
    }
  }

  const currentProfile: AudioProfile = channel.audio_profile ?? "voice";
  if (draft.audioProfile !== currentProfile) {
    patch.audio_profile = draft.audioProfile;
    changedFields.push("audio_profile");
  }

  if (draft.e2eeEnabled !== Boolean(channel.e2ee_enabled)) {
    patch.e2ee_enabled = draft.e2eeEnabled;
    changedFields.push("e2ee_enabled");
  }

  const currentScreenShare = channel.allow_screen_share ?? true;
  if (draft.allowScreenShare !== currentScreenShare) {
    patch.allow_screen_share = draft.allowScreenShare;
    changedFields.push("allow_screen_share");
  }

  const currentVideo = channel.allow_video ?? true;
  if (draft.allowVideo !== currentVideo) {
    patch.allow_video = draft.allowVideo;
    changedFields.push("allow_video");
  }

  const allowNodeBindings = options.allowNodeBindings ?? true;
  if (allowNodeBindings) {
    const currentVoiceNode = (channel.voice_node_id ?? "").trim();
    const nextVoiceNode = draft.voiceNodeId.trim();
    if (nextVoiceNode !== currentVoiceNode) {
      patch.voice_node_id = nextVoiceNode;
      changedFields.push("voice_node_id");
    }

    const currentStreamNode = (channel.stream_node_id ?? "").trim();
    const nextStreamNode = draft.streamNodeId.trim();
    if (nextStreamNode !== currentStreamNode) {
      patch.stream_node_id = nextStreamNode;
      changedFields.push("stream_node_id");
    }
  }

  if (draft.clearPassword && draft.newPassword.trim().length > 0) {
    return { ok: false, error: "password_conflict" };
  }
  if (draft.clearPassword) {
    patch.clear_password = true;
    changedFields.push("clear_password");
  } else if (draft.newPassword.trim().length > 0) {
    patch.password = draft.newPassword;
    changedFields.push("password");
  }

  if (changedFields.length === 0) {
    return { ok: false, error: "no_changes" };
  }

  return { ok: true, patch, changedFields };
}

/**
 * Fallback mapping when GET /api/v1/channels is not mounted on a dedicated
 * admin listener: derive basic channel entries from GET /api/v1/admin/rooms.
 */
export function deriveChannelsFromRooms(rooms: ReadonlyArray<AdminRoomSummary>): Channel[] {
  return rooms
    .filter((r) => Boolean(r.channel_id))
    .map((r, idx) => ({
      id: r.channel_id!,
      parent_id: r.channel_id === "root" ? null : "root",
      name: r.channel_name || r.channel_id!,
      description: "",
      position: r.channel_id === "root" ? 0 : idx + 1,
      max_users: r.max_participants,
      room_name: r.room_name,
      created_at: r.started_at ?? "",
    }));
}

export function formatAPIErrorMessage(err: unknown, fallback: string): string {
  if (err instanceof OpsAPIError) {
    return `${err.status} (${err.code}): ${err.message}`;
  }
  if (err instanceof Error && err.message.trim()) {
    return err.message;
  }
  return fallback;
}
