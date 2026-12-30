import { Component } from "preact";
import type { ComponentChildren } from "preact";
import { useState } from "preact/hooks";
import {
  buildRedactedDiagnosticBundle,
  downloadRedactedDiagnosticBundle,
  getDiagnosticUiLabels,
  resetLocalPreferences,
  serializeRedactedDiagnosticBundle,
} from "../diagnostics.ts";
import type { CrashBreadcrumb, DiagnosticBundleInput } from "../diagnostics.ts";
import { detectPreferredLocale } from "./state.ts";
import { createFatalErrorState } from "./error-boundary-state.ts";
import { IconAlert, IconDownload, IconRefresh, IconShieldCheck } from "./Icons.tsx";

export interface FatalRecoveryViewProps {
  breadcrumb: CrashBreadcrumb | null;
  getDiagnosticBundleInput?: () => DiagnosticBundleInput;
  onReload?: () => void;
}

function safeLocale(): string {
  try {
    return detectPreferredLocale();
  } catch {
    return "en";
  }
}

/**
 * Static Liquid Glass fatal recovery screen replicating
 * `docs/ui-reference/reliability-and-ota-diagnostics/README.md`.
 * Offers exactly 3 recovery actions:
 *   1. Reload App (`window.location.reload()`)
 *   2. Reset Local Preferences (allowlist only; preserves auth session storage)
 *   3. Download Redacted Diagnostics (`mumbo-diagnostics-redacted.json`)
 */
export function FatalRecoveryView({
  breadcrumb,
  getDiagnosticBundleInput,
  onReload,
}: FatalRecoveryViewProps) {
  const [statusMessage, setStatusMessage] = useState<string | null>(null);
  const [statusTone, setStatusTone] = useState<"ok" | "error">("ok");
  const [prefsReset, setPrefsReset] = useState(false);
  const labels = getDiagnosticUiLabels(safeLocale());

  const handleReload = () => {
    if (onReload) {
      onReload();
      return;
    }
    try {
      window.location.reload();
    } catch {
      // Ignore reload failures in restricted sandboxes.
    }
  };

  const handleResetPrefs = () => {
    resetLocalPreferences();
    setPrefsReset(true);
    setStatusTone("ok");
    setStatusMessage(labels.resetPrefsDoneStatus);
  };

  const handleDownloadDiagnostics = () => {
    let baseInput: DiagnosticBundleInput = {};
    try {
      baseInput = getDiagnosticBundleInput ? getDiagnosticBundleInput() : {};
    } catch {
      baseInput = {};
    }
    const bundle = buildRedactedDiagnosticBundle({
      ...baseInput,
      safeModeActive: true,
      crashBreadcrumb: breadcrumb ?? baseInput.crashBreadcrumb ?? null,
    });
    const json = serializeRedactedDiagnosticBundle(bundle);
    const ok = downloadRedactedDiagnosticBundle(json);
    setStatusTone(ok ? "ok" : "error");
    setStatusMessage(ok ? labels.downloadStartedStatus : labels.downloadFailedStatus);
  };

  const previewFrames = breadcrumb?.call_stack_symbols.slice(0, 4) ?? [];

  return (
    <div class="recovery-screen" role="alertdialog" aria-modal="true" aria-labelledby="mumbo-recovery-title">
      <div
        class="recovery-card"
        data-glass-surface="static-chrome"
        data-glass-role="modal"
      >
        <div class="recovery-header">
          <span class="recovery-icon" aria-hidden="true">
            <IconAlert size={28} />
          </span>
          <div class="recovery-title-block">
            <div class="recovery-title-row">
              <h1 id="mumbo-recovery-title" class="recovery-title">
                {labels.recoveryTitle}
              </h1>
              <span class="recovery-badge">{labels.recoveryBadge}</span>
            </div>
            <p class="recovery-subtitle">{labels.recoveryHeading}</p>
          </div>
        </div>

        <div class="recovery-reason-card">
          <p class="recovery-reason-text">{labels.recoveryBody}</p>
        </div>

        <div class="recovery-safety-banner" role="note">
          <span class="recovery-safety-icon" aria-hidden="true">
            <IconShieldCheck size={16} />
          </span>
          <span>{labels.credentialsPreservedNote}</span>
        </div>

        {breadcrumb && (
          <section class="recovery-crash-card" aria-label={labels.crashSummaryTitle}>
            <h2 class="recovery-crash-title">{labels.crashSummaryTitle}</h2>
            <pre class="recovery-crash-summary">
              {`${breadcrumb.name}: ${breadcrumb.message}`}
              {previewFrames.length > 0 ? `\n${previewFrames.join("\n")}` : ""}
            </pre>
          </section>
        )}

        {statusMessage && (
          <p
            class={`recovery-status-text${statusTone === "error" ? " tone-error" : " tone-good"}`}
            role={statusTone === "error" ? "alert" : "status"}
          >
            {statusMessage}
          </p>
        )}

        <div class="recovery-actions">
          <button
            type="button"
            class="btn-primary-pill recovery-action-btn"
            onClick={handleReload}
          >
            <IconRefresh size={13} />
            <span>{labels.reloadAppButton}</span>
          </button>
          <button
            type="button"
            class="btn-glass-pill recovery-action-btn"
            disabled={prefsReset}
            onClick={handleResetPrefs}
          >
            <span>{labels.resetPrefsButton}</span>
          </button>
          <button
            type="button"
            class="btn-glass-pill recovery-action-btn"
            onClick={handleDownloadDiagnostics}
          >
            <IconDownload size={13} />
            <span>{labels.downloadDiagnosticsButton}</span>
          </button>
        </div>
      </div>
    </div>
  );
}

export interface ErrorBoundaryProps {
  children?: ComponentChildren;
  getDiagnosticBundleInput?: () => DiagnosticBundleInput;
  onCapture?: (breadcrumb: CrashBreadcrumb) => void;
  onReload?: () => void;
}

interface ErrorBoundaryState {
  hasError: boolean;
  breadcrumb: CrashBreadcrumb | null;
}

export class ErrorBoundary extends Component<ErrorBoundaryProps, ErrorBoundaryState> {
  private capturing = false;

  override state: ErrorBoundaryState = {
    hasError: false,
    breadcrumb: null,
  };

  static getDerivedStateFromError(error: unknown): ErrorBoundaryState {
    const fatal = createFatalErrorState("error_boundary", error);
    return {
      hasError: true,
      breadcrumb: fatal.breadcrumb,
    };
  }

  override componentDidCatch(error: unknown): void {
    if (this.capturing) return;
    this.capturing = true;
    try {
      const fatal = createFatalErrorState("error_boundary", error);
      this.setState({ hasError: true, breadcrumb: fatal.breadcrumb });
      this.props.onCapture?.(fatal.breadcrumb);
    } finally {
      this.capturing = false;
    }
  }

  override render() {
    if (this.state.hasError) {
      return (
        <FatalRecoveryView
          breadcrumb={this.state.breadcrumb}
          getDiagnosticBundleInput={this.props.getDiagnosticBundleInput}
          onReload={this.props.onReload}
        />
      );
    }
    return this.props.children;
  }
}
