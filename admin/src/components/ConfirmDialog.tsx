import type { ComponentChildren } from "preact";
import { useEffect, useId, useRef, useState } from "preact/hooks";
import type { Locale } from "../i18n/messages.ts";
import { t } from "../i18n/messages.ts";
import {
  MAX_REASON_LENGTH,
  validateConfirmDialogInput,
} from "./confirmDialogModel.ts";

export interface ConfirmDialogProps {
  open: boolean;
  locale: Locale;
  title: string;
  description: string;
  confirmLabel: string;
  cancelLabel?: string;
  tone?: "default" | "danger";
  showReason?: boolean;
  requireReason?: boolean;
  reasonLabel?: string;
  reasonPlaceholder?: string;
  confirmText?: string;
  confirmTextLabel?: string;
  busy?: boolean;
  error?: string | null;
  canSubmitExtra?: boolean;
  children?: ComponentChildren;
  onConfirm: (reason: string) => void | Promise<void>;
  onCancel: () => void;
}

export function ConfirmDialog({
  open,
  locale,
  title,
  description,
  confirmLabel,
  cancelLabel,
  tone = "default",
  showReason = true,
  requireReason = false,
  reasonLabel,
  reasonPlaceholder,
  confirmText,
  confirmTextLabel,
  busy = false,
  error = null,
  canSubmitExtra = true,
  children,
  onConfirm,
  onCancel,
}: ConfirmDialogProps) {
  const [reason, setReason] = useState("");
  const [typedValue, setTypedValue] = useState("");
  const [touched, setTouched] = useState(false);

  const titleId = useId();
  const descId = useId();
  const reasonId = useId();
  const confirmInputId = useId();
  const initialFocusRef = useRef<HTMLInputElement | HTMLTextAreaElement | null>(null);

  useEffect(() => {
    if (!open) return;
    setReason("");
    setTypedValue("");
    setTouched(false);
    const focusTimer = setTimeout(() => {
      initialFocusRef.current?.focus();
    }, 0);
    return () => clearTimeout(focusTimer);
  }, [open, title]);

  useEffect(() => {
    if (!open) return;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !busy) {
        event.preventDefault();
        onCancel();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [open, busy, onCancel]);

  if (!open) return null;

  const validation = validateConfirmDialogInput({
    reason,
    requireReason: showReason && requireReason,
    confirmText,
    typedValue,
    maxReasonLength: MAX_REASON_LENGTH,
  });

  const canSubmit = validation.valid && canSubmitExtra && !busy;

  const handleSubmit = (event: Event) => {
    event.preventDefault();
    setTouched(true);
    if (!canSubmit) return;
    void onConfirm(validation.trimmedReason);
  };

  return (
    <div
      class="modal-backdrop"
      role="presentation"
      onClick={(event) => {
        if (event.target === event.currentTarget && !busy) {
          onCancel();
        }
      }}
    >
      <div
        class="modal-dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        aria-describedby={descId}
      >
        <form onSubmit={handleSubmit}>
          <div class="modal-header">
            <h2 id={titleId} class="modal-title">
              {title}
            </h2>
            <p id={descId} class="modal-desc">
              {description}
            </p>
          </div>

          <div class="modal-body">
            {children}

            {showReason ? (
              <div class="field">
                <label class="field-label" htmlFor={reasonId}>
                  {reasonLabel ?? t(locale, "dialog.reasonLabel")}
                  {requireReason ? " *" : ""}
                </label>
                <textarea
                  ref={(el) => {
                    initialFocusRef.current = el;
                  }}
                  id={reasonId}
                  class="input textarea"
                  rows={2}
                  maxLength={MAX_REASON_LENGTH + 1}
                  value={reason}
                  disabled={busy}
                  placeholder={reasonPlaceholder ?? t(locale, "dialog.reasonPlaceholder")}
                  onInput={(event) => {
                    setReason((event.currentTarget as HTMLTextAreaElement).value);
                  }}
                />
                <div class="field-meta-row">
                  <span class="field-hint">
                    {validation.reasonError === "required" && touched
                      ? t(locale, "dialog.reasonRequired")
                      : validation.reasonError === "too_long"
                        ? t(locale, "dialog.reasonTooLong", { max: MAX_REASON_LENGTH })
                        : requireReason
                          ? t(locale, "dialog.reasonRequiredHint")
                          : t(locale, "dialog.reasonOptionalHint")}
                  </span>
                  <span class="mono field-hint">
                    {reason.trim().length}/{MAX_REASON_LENGTH}
                  </span>
                </div>
              </div>
            ) : null}

            {confirmText ? (
              <div class="field">
                <label class="field-label" htmlFor={confirmInputId}>
                  {confirmTextLabel ?? t(locale, "dialog.confirmTextLabel", { text: confirmText })}
                </label>
                <input
                  ref={(el) => {
                    if (!showReason) initialFocusRef.current = el;
                  }}
                  id={confirmInputId}
                  class="input mono"
                  type="text"
                  autoComplete="off"
                  value={typedValue}
                  disabled={busy}
                  placeholder={confirmText}
                  onInput={(event) => {
                    setTypedValue((event.currentTarget as HTMLInputElement).value);
                  }}
                />
                {validation.confirmTextError === "mismatch" && touched ? (
                  <span class="field-error">
                    {t(locale, "dialog.confirmTextMismatch", { text: confirmText })}
                  </span>
                ) : null}
              </div>
            ) : null}

            {error ? (
              <div class="callout callout-danger" role="alert" style={{ marginBottom: 0 }}>
                <span>{error}</span>
              </div>
            ) : null}
          </div>

          <div class="modal-footer">
            <button
              type="button"
              class="btn"
              onClick={onCancel}
              disabled={busy}
            >
              {cancelLabel ?? t(locale, "dialog.cancel")}
            </button>
            <button
              type="submit"
              class={tone === "danger" ? "btn btn-danger" : "btn btn-primary btn-inline"}
              disabled={!canSubmit}
            >
              {busy ? t(locale, "dialog.working") : confirmLabel}
            </button>
          </div>
        </form>
      </div>
    </div>
  );
}
