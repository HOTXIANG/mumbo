import type { AdminInvite, AdminCreateInviteRequest, AdminUpdateInviteRequest } from "../../api/types.ts";

export type InviteStatus = "active" | "revoked" | "expired" | "exhausted";

export interface InviteFormDraft {
  label: string;
  note: string;
  maxUses: string;
  expiresAt: string;
}

export function deriveInviteStatus(invite: AdminInvite, nowMs = Date.now()): InviteStatus {
  if (invite.revoked_at) return "revoked";
  if (invite.expires_at) {
    const exp = Date.parse(invite.expires_at);
    if (Number.isFinite(exp) && exp <= nowMs) return "expired";
  }
  if (invite.max_uses > 0 && invite.uses >= invite.max_uses) return "exhausted";
  return invite.active ? "active" : "revoked";
}

export function formatInviteUsage(invite: AdminInvite): string {
  return invite.max_uses > 0 ? `${invite.uses} / ${invite.max_uses}` : `${invite.uses} / ∞`;
}

export function parseInviteDraft(
  draft: InviteFormDraft,
):
  | { ok: true; create: AdminCreateInviteRequest; update: AdminUpdateInviteRequest }
  | { ok: false; error: "invalid_max_uses" | "invalid_expires_at" } {
  const maxRaw = draft.maxUses.trim();
  let maxUses = 0;
  if (maxRaw !== "") {
    if (!/^\d+$/.test(maxRaw)) {
      return { ok: false, error: "invalid_max_uses" };
    }
    maxUses = Number.parseInt(maxRaw, 10);
    if (!Number.isSafeInteger(maxUses) || maxUses < 0) {
      return { ok: false, error: "invalid_max_uses" };
    }
  }

  const expRaw = draft.expiresAt.trim();
  let expiresAt: string | null = null;
  if (expRaw !== "") {
    const parsed = Date.parse(expRaw);
    if (!Number.isFinite(parsed)) {
      return { ok: false, error: "invalid_expires_at" };
    }
    expiresAt = new Date(parsed).toISOString();
  }

  const label = draft.label.trim();
  const note = draft.note.trim();

  return {
    ok: true,
    create: {
      label: label || undefined,
      note: note || undefined,
      max_uses: maxUses,
      expires_at: expiresAt,
    },
    update: {
      label,
      note,
      max_uses: maxUses,
      expires_at: expiresAt,
    },
  };
}

export function createInviteDraft(invite?: AdminInvite): InviteFormDraft {
  return {
    label: invite?.label ?? "",
    note: invite?.note ?? "",
    maxUses: invite ? String(invite.max_uses) : "0",
    expiresAt: invite?.expires_at ?? "",
  };
}
