import { hasRole } from "../../api/client.ts";
import type {
  AdminModerationResponse,
  AdminParticipantSummary,
  AdminRole,
  AdminRoomSummary,
  Channel,
  PresenceFreshnessSource,
} from "../../api/types.ts";

export interface ParticipantStatusView {
  isMuted: boolean;
  isDeafened: boolean;
  wasMutedBeforeDeafen: boolean;
  /** True when the server sent is_deafened=true with is_muted=false; UI enforces muted=true. */
  deafenImpliedMute: boolean;
}

/**
 * Enforces the server Deafen invariant in the UI: a deafened participant is
 * ALWAYS rendered as muted too, and exposes was_muted_before_deafen intent.
 */
export function getParticipantStatus(participant: AdminParticipantSummary): ParticipantStatusView {
  const isDeafened = participant.is_deafened;
  const isMuted = isDeafened ? true : participant.is_muted;
  return {
    isMuted,
    isDeafened,
    wasMutedBeforeDeafen: participant.was_muted_before_deafen,
    deafenImpliedMute: isDeafened && !participant.is_muted,
  };
}

/**
 * Applies a server AdminModerationResponse to the currently displayed
 * participant list while honoring the Deafen invariant and preserving
 * server-returned was_muted_before_deafen state.
 */
export function applyModerationResponse(
  participants: ReadonlyArray<AdminParticipantSummary>,
  response: AdminModerationResponse,
): AdminParticipantSummary[] {
  if (!response.ok) return [...participants];

  if (response.action === "kick" || response.action === "move") {
    return participants.filter((p) => p.identity !== response.identity);
  }

  return participants.map((p) => {
    if (p.identity !== response.identity) return p;

    if (response.action === "deafen") {
      const nextDeafened = response.deafened ?? p.is_deafened;
      const nextWasMuted = response.was_muted_before_deafen ?? p.was_muted_before_deafen;
      const nextMuted = nextDeafened
        ? true
        : (response.muted ?? nextWasMuted);
      return {
        ...p,
        is_deafened: nextDeafened,
        is_muted: nextMuted,
        was_muted_before_deafen: nextWasMuted,
        can_subscribe: response.can_subscribe ?? !nextDeafened,
      };
    }

    // mute action
    const nextDeafened = response.deafened ?? p.is_deafened;
    const nextMuted = nextDeafened ? true : (response.muted ?? p.is_muted);
    return {
      ...p,
      is_deafened: nextDeafened,
      is_muted: nextMuted,
      was_muted_before_deafen: response.was_muted_before_deafen ?? p.was_muted_before_deafen,
    };
  });
}

export interface ModerationActionState {
  canModerate: boolean;
  canKick: boolean;
  canMute: boolean;
  canUnmute: boolean;
  canDeafen: boolean;
  canUndeafen: boolean;
  canMove: boolean;
  unmuteDisabledReason: "role_denied" | "deafened" | null;
}

export function getModerationActionState(
  role: AdminRole,
  participant: AdminParticipantSummary,
): ModerationActionState {
  const canModerate = hasRole(role, "moderator");
  if (!canModerate) {
    return {
      canModerate: false,
      canKick: false,
      canMute: false,
      canUnmute: false,
      canDeafen: false,
      canUndeafen: false,
      canMove: false,
      unmuteDisabledReason: "role_denied",
    };
  }

  return {
    canModerate: true,
    canKick: true,
    canMute: true,
    canUnmute: !participant.is_deafened,
    canDeafen: !participant.is_deafened,
    canUndeafen: participant.is_deafened,
    canMove: true,
    unmuteDisabledReason: participant.is_deafened ? "deafened" : null,
  };
}

export interface MoveTargetOption {
  channelId: string;
  name: string;
  roomName: string;
  currentUsers: number;
  maxUsers: number;
  isFull: boolean;
}

export function getMoveTargetOptions(
  channels: ReadonlyArray<Channel>,
  currentRoomName: string,
  rooms: ReadonlyArray<AdminRoomSummary>,
): MoveTargetOption[] {
  const roomByName = new Map<string, AdminRoomSummary>();
  for (const room of rooms) {
    roomByName.set(room.room_name, room);
  }

  return channels
    .filter((ch) => ch.room_name !== currentRoomName)
    .map((ch) => {
      const room = roomByName.get(ch.room_name);
      const currentUsers = room?.num_participants ?? 0;
      const maxUsers = ch.max_users > 0 ? ch.max_users : (room?.max_participants ?? 0);
      return {
        channelId: ch.id,
        name: ch.name,
        roomName: ch.room_name,
        currentUsers,
        maxUsers,
        isFull: maxUsers > 0 && currentUsers >= maxUsers,
      };
    })
    .sort((a, b) => a.name.toLowerCase().localeCompare(b.name.toLowerCase()));
}

export interface FreshnessDisplay {
  source: PresenceFreshnessSource;
  severity: "ok" | "warn";
  ageMinutes: number | null;
  stale: boolean;
  warning: string | null;
}

export function describePresenceFreshness(
  source: PresenceFreshnessSource,
  stale: boolean,
  warning?: string,
  lastUpdatedAt?: string,
  nowMs?: number,
): FreshnessDisplay {
  let ageMinutes: number | null = null;
  if (lastUpdatedAt) {
    const parsed = Date.parse(lastUpdatedAt);
    if (Number.isFinite(parsed)) {
      const ref = nowMs ?? Date.now();
      ageMinutes = Math.max(0, Math.floor((ref - parsed) / 60_000));
    }
  }

  const isWarn = stale || source === "none" || Boolean(warning);
  return {
    source,
    severity: isWarn ? "warn" : "ok",
    ageMinutes,
    stale,
    warning: warning && warning.trim() ? warning.trim() : null,
  };
}

export function summarizeTrackPermissions(participant: AdminParticipantSummary): string[] {
  const tags: string[] = [];
  if (participant.can_publish === true) tags.push("pub:on");
  if (participant.can_publish === false) tags.push("pub:off");
  if (participant.can_subscribe === true) tags.push("sub:on");
  if (participant.can_subscribe === false) tags.push("sub:off");
  return tags;
}

export function formatCapacityLabel(current: number, max: number): string {
  return max > 0 ? `${current}/${max}` : `${current}/∞`;
}
