import { OpsAPIError, hasRole } from "../../api/client.ts";
import type {
  AdminRetentionPolicyResponse,
  AdminRetentionSweepStats,
  AdminRole,
  AdminUpdateRetentionPolicyRequest,
  RetentionPolicySource,
} from "../../api/types.ts";
import type { MessageKey } from "../../i18n/messages.ts";

export const SECONDS_PER_DAY = 86_400;
export const DEFAULT_RETENTION_DAYS = 30;

export type RetentionFieldErrorCode =
  | "required"
  | "invalid_integer"
  | "below_min"
  | "exceeds_max";

export interface RetentionDayBounds {
  minDays: number;
  maxDays: number;
}

export interface RetentionDraft {
  messageDays: string;
  attachmentDays: string;
}

export interface RetentionFieldValidation {
  value: number | null;
  error: RetentionFieldErrorCode | null;
}

export interface RetentionDraftValidation {
  valid: boolean;
  minDays: number;
  maxDays: number;
  messageDays: number | null;
  attachmentDays: number | null;
  errors: {
    message: RetentionFieldErrorCode | null;
    attachment: RetentionFieldErrorCode | null;
  };
  dirty: boolean;
  messageDirty: boolean;
  attachmentDirty: boolean;
}

export interface RetentionSourceBadge {
  labelKey: MessageKey;
  badgeClass: string;
}

export interface RetentionCardState {
  loading: boolean;
  loadErrorKey: MessageKey | null;
  loadErrorDetail: string | null;
  policy: AdminRetentionPolicyResponse | null;
  draft: RetentionDraft;
  saving: boolean;
  saveErrorKey: MessageKey | null;
  saveErrorDetail: string | null;
  saveSuccess: boolean;
  sweepDialogOpen: boolean;
  sweeping: boolean;
  sweepErrorKey: MessageKey | null;
  sweepErrorDetail: string | null;
  sweepSuccess: AdminRetentionSweepStats | null;
}

export function computeRetentionDayBounds(
  policy: Pick<AdminRetentionPolicyResponse, "min_retention_seconds" | "max_retention_seconds">,
): RetentionDayBounds {
  const minDays = Math.max(1, Math.ceil(policy.min_retention_seconds / SECONDS_PER_DAY));
  const rawMaxDays = Math.floor(policy.max_retention_seconds / SECONDS_PER_DAY);
  const maxDays = Math.max(minDays, rawMaxDays);
  return { minDays, maxDays };
}

export function secondsToDisplayDays(seconds: number): number {
  if (!Number.isFinite(seconds) || seconds <= 0) {
    return DEFAULT_RETENTION_DAYS;
  }
  return Math.max(1, Math.round(seconds / SECONDS_PER_DAY));
}

export function hasNonWholeDayRetention(
  policy: Pick<AdminRetentionPolicyResponse, "message_retention_seconds" | "attachment_retention_seconds">,
): boolean {
  return (
    policy.message_retention_seconds % SECONDS_PER_DAY !== 0 ||
    policy.attachment_retention_seconds % SECONDS_PER_DAY !== 0
  );
}

export function daysToSeconds(days: number): number {
  return days * SECONDS_PER_DAY;
}

export function canManageRetention(role: AdminRole): boolean {
  return hasRole(role, "admin");
}

export function createRetentionDraft(
  policy: Pick<AdminRetentionPolicyResponse, "message_retention_seconds" | "attachment_retention_seconds">,
): RetentionDraft {
  return {
    messageDays: String(secondsToDisplayDays(policy.message_retention_seconds)),
    attachmentDays: String(secondsToDisplayDays(policy.attachment_retention_seconds)),
  };
}

export function validateRetentionDays(
  raw: string,
  minDays: number,
  maxDays: number,
): RetentionFieldValidation {
  const trimmed = raw.trim();
  if (!trimmed) {
    return { value: null, error: "required" };
  }
  if (!/^\d+$/.test(trimmed)) {
    return { value: null, error: "invalid_integer" };
  }
  const parsed = Number(trimmed);
  if (!Number.isSafeInteger(parsed)) {
    return { value: null, error: "invalid_integer" };
  }
  if (parsed < minDays) {
    return { value: null, error: "below_min" };
  }
  if (parsed > maxDays) {
    return { value: null, error: "exceeds_max" };
  }
  return { value: parsed, error: null };
}

export function validateRetentionDraft(
  draft: RetentionDraft,
  policy: AdminRetentionPolicyResponse,
): RetentionDraftValidation {
  const { minDays, maxDays } = computeRetentionDayBounds(policy);
  const messageResult = validateRetentionDays(draft.messageDays, minDays, maxDays);
  const attachmentResult = validateRetentionDays(draft.attachmentDays, minDays, maxDays);

  const messageDirty =
    messageResult.value !== null
      ? daysToSeconds(messageResult.value) !== policy.message_retention_seconds
      : draft.messageDays.trim() !== String(secondsToDisplayDays(policy.message_retention_seconds));
  const attachmentDirty =
    attachmentResult.value !== null
      ? daysToSeconds(attachmentResult.value) !== policy.attachment_retention_seconds
      : draft.attachmentDays.trim() !== String(secondsToDisplayDays(policy.attachment_retention_seconds));

  return {
    valid: messageResult.error === null && attachmentResult.error === null,
    minDays,
    maxDays,
    messageDays: messageResult.value,
    attachmentDays: attachmentResult.value,
    errors: {
      message: messageResult.error,
      attachment: attachmentResult.error,
    },
    dirty: messageDirty || attachmentDirty,
    messageDirty,
    attachmentDirty,
  };
}

export function buildRetentionPayload(
  validated: RetentionDraftValidation,
): AdminUpdateRetentionPolicyRequest {
  const payload: AdminUpdateRetentionPolicyRequest = {};
  if (validated.messageDays !== null && (validated.messageDirty || !validated.dirty)) {
    payload.message_retention_seconds = daysToSeconds(validated.messageDays);
  }
  if (validated.attachmentDays !== null && (validated.attachmentDirty || !validated.dirty)) {
    payload.attachment_retention_seconds = daysToSeconds(validated.attachmentDays);
  }
  return payload;
}

export function formatRetentionSourceBadge(source: RetentionPolicySource): RetentionSourceBadge {
  switch (source) {
    case "admin":
      return { labelKey: "retention.source.admin", badgeClass: "badge badge-ok mono" };
    case "persisted":
      return { labelKey: "retention.source.persisted", badgeClass: "badge badge-ok mono" };
    case "runtime":
      return { labelKey: "retention.source.runtime", badgeClass: "badge badge-ok mono" };
    case "env":
      return { labelKey: "retention.source.env", badgeClass: "badge badge-info mono" };
    case "default":
    default:
      return { labelKey: "retention.source.default", badgeClass: "badge badge-neutral mono" };
  }
}

export function mapRetentionErrorKey(err: unknown): MessageKey {
  if (err instanceof OpsAPIError) {
    if (err.status === 400) return "retention.error.badRequest";
    if (err.status === 401) return "retention.error.unauthorized";
    if (err.status === 403) return "retention.error.forbidden";
  }
  return "retention.error.generic";
}

function extractErrorDetail(err: unknown): string | null {
  if (err instanceof OpsAPIError) {
    return `${err.status} (${err.code}): ${err.message}`;
  }
  return null;
}

export function createInitialRetentionCardState(): RetentionCardState {
  return {
    loading: true,
    loadErrorKey: null,
    loadErrorDetail: null,
    policy: null,
    draft: {
      messageDays: String(DEFAULT_RETENTION_DAYS),
      attachmentDays: String(DEFAULT_RETENTION_DAYS),
    },
    saving: false,
    saveErrorKey: null,
    saveErrorDetail: null,
    saveSuccess: false,
    sweepDialogOpen: false,
    sweeping: false,
    sweepErrorKey: null,
    sweepErrorDetail: null,
    sweepSuccess: null,
  };
}

export function applyRetentionLoadStart(state: RetentionCardState): RetentionCardState {
  return {
    ...state,
    loading: true,
    loadErrorKey: null,
    loadErrorDetail: null,
  };
}

export function applyRetentionLoadSuccess(
  state: RetentionCardState,
  policy: AdminRetentionPolicyResponse,
): RetentionCardState {
  return {
    ...state,
    loading: false,
    loadErrorKey: null,
    loadErrorDetail: null,
    policy,
    draft: createRetentionDraft(policy),
  };
}

export function applyRetentionLoadError(
  state: RetentionCardState,
  err: unknown,
): RetentionCardState {
  return {
    ...state,
    loading: false,
    loadErrorKey: mapRetentionErrorKey(err),
    loadErrorDetail: extractErrorDetail(err),
  };
}

export function applyRetentionDraftChange(
  state: RetentionCardState,
  field: keyof RetentionDraft,
  value: string,
): RetentionCardState {
  return {
    ...state,
    draft: {
      ...state.draft,
      [field]: value,
    },
    saveErrorKey: null,
    saveErrorDetail: null,
    saveSuccess: false,
  };
}

export function applyRetentionSaveStart(state: RetentionCardState): RetentionCardState {
  return {
    ...state,
    saving: true,
    saveErrorKey: null,
    saveErrorDetail: null,
    saveSuccess: false,
  };
}

export function applyRetentionSaveSuccess(
  state: RetentionCardState,
  updatedPolicy: AdminRetentionPolicyResponse,
): RetentionCardState {
  return {
    ...state,
    saving: false,
    saveErrorKey: null,
    saveErrorDetail: null,
    saveSuccess: true,
    policy: updatedPolicy,
    draft: createRetentionDraft(updatedPolicy),
  };
}

export function applyRetentionSaveError(
  state: RetentionCardState,
  err: unknown,
): RetentionCardState {
  return {
    ...state,
    saving: false,
    saveSuccess: false,
    saveErrorKey: mapRetentionErrorKey(err),
    saveErrorDetail: extractErrorDetail(err),
  };
}

export function applySweepDialogOpen(
  state: RetentionCardState,
  open: boolean,
): RetentionCardState {
  if (!open && state.sweeping) {
    return state;
  }
  return {
    ...state,
    sweepDialogOpen: open,
    sweepErrorKey: open ? null : state.sweepErrorKey,
    sweepErrorDetail: open ? null : state.sweepErrorDetail,
  };
}

export function applySweepStart(state: RetentionCardState): RetentionCardState {
  return {
    ...state,
    sweeping: true,
    sweepErrorKey: null,
    sweepErrorDetail: null,
    sweepSuccess: null,
  };
}

export function applySweepSuccess(
  state: RetentionCardState,
  stats: AdminRetentionSweepStats,
): RetentionCardState {
  return {
    ...state,
    sweeping: false,
    sweepDialogOpen: false,
    sweepErrorKey: null,
    sweepErrorDetail: null,
    sweepSuccess: stats,
    policy: state.policy
      ? {
          ...state.policy,
          last_sweep: stats,
        }
      : null,
  };
}

export function applySweepError(
  state: RetentionCardState,
  err: unknown,
): RetentionCardState {
  return {
    ...state,
    sweeping: false,
    sweepSuccess: null,
    sweepErrorKey: mapRetentionErrorKey(err),
    sweepErrorDetail: extractErrorDetail(err),
  };
}
