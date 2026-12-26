import { useCallback, useEffect, useState } from "preact/hooks";
import type { OpsAPIClient } from "../../api/client.ts";
import type { AdminRole } from "../../api/types.ts";
import { ConfirmDialog } from "../../components/ConfirmDialog.tsx";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";
import { formatByteSize } from "./attachmentModel.ts";
import {
  applyRetentionDraftChange,
  applyRetentionLoadError,
  applyRetentionLoadStart,
  applyRetentionLoadSuccess,
  applyRetentionSaveError,
  applyRetentionSaveStart,
  applyRetentionSaveSuccess,
  applySweepDialogOpen,
  applySweepError,
  applySweepStart,
  applySweepSuccess,
  buildRetentionPayload,
  canManageRetention,
  computeRetentionDayBounds,
  createInitialRetentionCardState,
  daysToSeconds,
  formatRetentionSourceBadge,
  hasNonWholeDayRetention,
  validateRetentionDraft,
} from "./retentionModel.ts";
import type { RetentionFieldErrorCode } from "./retentionModel.ts";

interface RetentionPolicyCardProps {
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
}

function renderFieldError(
  locale: Locale,
  error: RetentionFieldErrorCode | null,
  minDays: number,
  maxDays: number,
): string | null {
  switch (error) {
    case "required":
      return t(locale, "retention.error.required");
    case "invalid_integer":
      return t(locale, "retention.error.invalid_integer");
    case "below_min":
      return t(locale, "retention.error.below_min", { min: minDays });
    case "exceeds_max":
      return t(locale, "retention.error.exceeds_max", { max: maxDays });
    default:
      return null;
  }
}

export function RetentionPolicyCard({ client, role, locale }: RetentionPolicyCardProps) {
  const [state, setState] = useState(createInitialRetentionCardState);
  const canManage = canManageRetention(role);

  const loadPolicy = useCallback(async () => {
    setState((prev) => applyRetentionLoadStart(prev));
    try {
      const policy = await client.getRetentionPolicy();
      setState((prev) => applyRetentionLoadSuccess(prev, policy));
    } catch (err) {
      setState((prev) => applyRetentionLoadError(prev, err));
    }
  }, [client]);

  useEffect(() => {
    void loadPolicy();
  }, [loadPolicy]);

  const policy = state.policy;
  const bounds = policy ? computeRetentionDayBounds(policy) : null;
  const validation = policy ? validateRetentionDraft(state.draft, policy) : null;
  const sourceBadge = policy ? formatRetentionSourceBadge(policy.source) : null;

  const canSave =
    Boolean(policy) &&
    Boolean(validation?.valid) &&
    Boolean(validation?.dirty) &&
    canManage &&
    !state.saving &&
    !state.loading;

  const handleSave = async (ev: Event) => {
    ev.preventDefault();
    if (!policy || !validation || !validation.valid || !validation.dirty || !canManage) {
      return;
    }
    setState((prev) => applyRetentionSaveStart(prev));
    try {
      const payload = buildRetentionPayload(validation);
      const updated = await client.updateRetentionPolicy(payload);
      setState((prev) => applyRetentionSaveSuccess(prev, updated));
    } catch (err) {
      setState((prev) => applyRetentionSaveError(prev, err));
    }
  };

  const handleConfirmSweep = async () => {
    if (!canManage || state.sweeping) {
      return;
    }
    setState((prev) => applySweepStart(prev));
    try {
      const stats = await client.triggerRetentionSweep();
      setState((prev) => applySweepSuccess(prev, stats));
    } catch (err) {
      setState((prev) => applySweepError(prev, err));
    }
  };

  const msgErrorText =
    validation && bounds
      ? renderFieldError(locale, validation.errors.message, bounds.minDays, bounds.maxDays)
      : null;
  const attErrorText =
    validation && bounds
      ? renderFieldError(locale, validation.errors.attachment, bounds.minDays, bounds.maxDays)
      : null;

  const lastSweep = policy?.last_sweep ?? null;

  return (
    <section class="card">
      <div class="section-header">
        <div>
          <h2 class="section-title">{t(locale, "retention.title")}</h2>
          <p class="muted-note">{t(locale, "retention.subtitle")}</p>
        </div>
        <button
          type="button"
          class="btn btn-compact"
          disabled={state.loading || state.saving || state.sweeping}
          onClick={() => void loadPolicy()}
        >
          {t(locale, "retention.refresh")}
        </button>
      </div>

      {state.loadErrorKey ? (
        <div class="callout callout-danger" role="alert">
          <span>
            {t(locale, state.loadErrorKey)}
            {state.loadErrorDetail ? ` (${state.loadErrorDetail})` : ""}
          </span>
        </div>
      ) : null}

      {state.loading && !policy ? (
        <p class="muted-note">{t(locale, "retention.loading")}</p>
      ) : policy && bounds && validation && sourceBadge ? (
        <div class="ops-stack">
          <div class="kpi-grid">
            <div class="kpi-card">
              <span class="kpi-label">{t(locale, "retention.ceilingLabel")}</span>
              <span class="kpi-value">{t(locale, "retention.ceilingValue", { days: bounds.maxDays })}</span>
              <span class="field-hint">
                {t(locale, "retention.ceilingHint", { seconds: policy.max_retention_seconds })}
              </span>
            </div>
            <div class="kpi-card">
              <span class="kpi-label">{t(locale, "retention.sourceLabel")}</span>
              <div class="kpi-value-row">
                <span class={sourceBadge.badgeClass}>{t(locale, sourceBadge.labelKey)}</span>
              </div>
              {policy.updated_at && policy.updated_by ? (
                <span class="field-hint">
                  {t(locale, "retention.updatedMeta", {
                    updatedAt: policy.updated_at,
                    updatedBy: policy.updated_by,
                  })}
                </span>
              ) : null}
            </div>
            <div class="kpi-card">
              <span class="kpi-label">{t(locale, "retention.cleanupIntervalLabel")}</span>
              <span class="muted-note mono">
                {t(locale, "retention.cleanupIntervalValue", {
                  msgSeconds: policy.message_cleanup_interval_seconds,
                  attSeconds: policy.attachment_cleanup_interval_seconds,
                })}
              </span>
            </div>
          </div>

          {hasNonWholeDayRetention(policy) ? (
            <div class="callout callout-info" role="note">
              <span>
                {t(locale, "retention.exactSecondsNote", {
                  msgSeconds: policy.message_retention_seconds,
                  attSeconds: policy.attachment_retention_seconds,
                })}
              </span>
            </div>
          ) : null}

          {!canManage ? (
            <div class="callout callout-info" role="note">
              <span>{t(locale, "retention.readOnly")}</span>
            </div>
          ) : null}

          <form class="ops-stack" onSubmit={(ev) => void handleSave(ev)}>
            {state.saveErrorKey ? (
              <div class="callout callout-danger" role="alert">
                <span>
                  {t(locale, state.saveErrorKey)}
                  {state.saveErrorDetail ? ` (${state.saveErrorDetail})` : ""}
                </span>
              </div>
            ) : null}
            {state.saveSuccess ? (
              <div class="callout callout-ok" role="status">
                <span>{t(locale, "retention.saveSuccess")}</span>
              </div>
            ) : null}

            <label class="form-field">
              <span>{t(locale, "retention.messageDaysLabel")}</span>
              <input
                type="number"
                class="input mono"
                inputMode="numeric"
                min={bounds.minDays}
                max={bounds.maxDays}
                step={1}
                value={state.draft.messageDays}
                disabled={!canManage || state.saving}
                aria-invalid={msgErrorText !== null}
                onInput={(ev) =>
                  setState((prev) =>
                    applyRetentionDraftChange(
                      prev,
                      "messageDays",
                      (ev.currentTarget as HTMLInputElement).value,
                    ),
                  )
                }
              />
              {msgErrorText ? (
                <span class="field-error" role="alert">
                  {msgErrorText}
                </span>
              ) : (
                <span class="field-hint">
                  {t(locale, "retention.daysHint", {
                    min: bounds.minDays,
                    max: bounds.maxDays,
                    seconds:
                      validation.messageDays !== null
                        ? daysToSeconds(validation.messageDays)
                        : policy.message_retention_seconds,
                  })}
                </span>
              )}
            </label>

            <label class="form-field">
              <span>{t(locale, "retention.attachmentDaysLabel")}</span>
              <input
                type="number"
                class="input mono"
                inputMode="numeric"
                min={bounds.minDays}
                max={bounds.maxDays}
                step={1}
                value={state.draft.attachmentDays}
                disabled={!canManage || state.saving}
                aria-invalid={attErrorText !== null}
                onInput={(ev) =>
                  setState((prev) =>
                    applyRetentionDraftChange(
                      prev,
                      "attachmentDays",
                      (ev.currentTarget as HTMLInputElement).value,
                    ),
                  )
                }
              />
              {attErrorText ? (
                <span class="field-error" role="alert">
                  {attErrorText}
                </span>
              ) : (
                <span class="field-hint">
                  {t(locale, "retention.daysHint", {
                    min: bounds.minDays,
                    max: bounds.maxDays,
                    seconds:
                      validation.attachmentDays !== null
                        ? daysToSeconds(validation.attachmentDays)
                        : policy.attachment_retention_seconds,
                  })}
                </span>
              )}
            </label>

            <div>
              <button type="submit" class="btn btn-primary btn-inline" disabled={!canSave}>
                {state.saving ? t(locale, "retention.saving") : t(locale, "retention.save")}
              </button>
            </div>
          </form>

          <hr style={{ border: "none", borderTop: "1px solid var(--border)", margin: "1rem 0" }} />

          <div class="ops-stack">
            <div class="section-header">
              <h3 class="section-title">{t(locale, "retention.sweep.title")}</h3>
              {canManage ? (
                <button
                  type="button"
                  class="btn btn-danger"
                  disabled={state.sweeping || state.loading}
                  onClick={() => setState((prev) => applySweepDialogOpen(prev, true))}
                >
                  {t(locale, "retention.sweep.button")}
                </button>
              ) : null}
            </div>

            {state.sweepErrorKey && !state.sweepDialogOpen ? (
              <div class="callout callout-danger" role="alert">
                <span>
                  {t(locale, state.sweepErrorKey)}
                  {state.sweepErrorDetail ? ` (${state.sweepErrorDetail})` : ""}
                </span>
              </div>
            ) : null}

            {state.sweepSuccess ? (
              <div class="callout callout-ok" role="status">
                <span>
                  {t(locale, "retention.sweep.success", {
                    messages: state.sweepSuccess.purged_messages,
                    attachments: state.sweepSuccess.purged_attachments,
                    bytes: formatByteSize(state.sweepSuccess.freed_bytes),
                  })}
                </span>
              </div>
            ) : null}

            {!lastSweep ? (
              <p class="muted-note">{t(locale, "retention.sweep.empty")}</p>
            ) : (
              <div class="kpi-grid">
                <div class="kpi-card">
                  <span class="kpi-label">{t(locale, "retention.sweep.purgedMessages")}</span>
                  <span class="kpi-value">{lastSweep.purged_messages}</span>
                </div>
                <div class="kpi-card">
                  <span class="kpi-label">{t(locale, "retention.sweep.purgedAttachments")}</span>
                  <span class="kpi-value">{lastSweep.purged_attachments}</span>
                </div>
                <div class="kpi-card">
                  <span class="kpi-label">{t(locale, "retention.sweep.freedBytes")}</span>
                  <span class="kpi-value">{formatByteSize(lastSweep.freed_bytes)}</span>
                </div>
                <div class="kpi-card">
                  <span class="kpi-label">{t(locale, "retention.sweep.sweptAt")}</span>
                  <span class="muted-note mono">{lastSweep.swept_at}</span>
                </div>
              </div>
            )}
          </div>
        </div>
      ) : null}

      <ConfirmDialog
        open={state.sweepDialogOpen}
        locale={locale}
        tone="danger"
        showReason={false}
        busy={state.sweeping}
        title={t(locale, "retention.sweep.confirmTitle")}
        description={t(locale, "retention.sweep.confirmDescription")}
        confirmLabel={t(locale, "retention.sweep.confirmButton")}
        error={
          state.sweepErrorKey
            ? `${t(locale, state.sweepErrorKey)}${state.sweepErrorDetail ? ` (${state.sweepErrorDetail})` : ""}`
            : null
        }
        onConfirm={() => void handleConfirmSweep()}
        onCancel={() => setState((prev) => applySweepDialogOpen(prev, false))}
      />
    </section>
  );
}
