import { render } from "preact";
import "../styles/theme.css";
import { LiveKitWebVoiceTransport } from "../livekit-transport.ts";
import {
  buildRedactedDiagnosticBundle,
  downloadRedactedDiagnosticBundle,
  getDiagnosticUiLabels,
  resetLocalPreferences,
  serializeRedactedDiagnosticBundle,
} from "../diagnostics.ts";
import type { CrashBreadcrumb, DiagnosticBundleInput } from "../diagnostics.ts";
import { MumboWebClientController } from "./client-controller.ts";
import { ErrorBoundary, FatalRecoveryView } from "./ErrorBoundary.tsx";
import {
  classifyGlobalErrorEvent,
  classifyUnhandledRejection,
  createFatalErrorState,
} from "./error-boundary-state.ts";
import { createBrowserLiveKitRoomFactory } from "./livekit-browser.ts";
import { App } from "./App.tsx";
import { detectPreferredLocale } from "./state.ts";

function renderDomEmergencyFallback(
  container: HTMLElement,
  breadcrumb: CrashBreadcrumb,
  getDiagnosticBundleInput: () => DiagnosticBundleInput,
): void {
  const locale = (() => {
    try {
      return detectPreferredLocale();
    } catch {
      return "en";
    }
  })();
  const labels = getDiagnosticUiLabels(locale);
  const root = document.createElement("div");
  root.className = "recovery-screen";
  root.setAttribute("role", "alertdialog");

  const card = document.createElement("div");
  card.className = "recovery-card";
  card.setAttribute("data-glass-surface", "static-chrome");
  card.setAttribute("data-glass-role", "modal");

  const heading = document.createElement("h1");
  heading.className = "recovery-title";
  heading.textContent = labels.recoveryTitle;

  const body = document.createElement("p");
  body.className = "recovery-reason-text";
  body.textContent = labels.recoveryBody;

  const summary = document.createElement("pre");
  summary.className = "recovery-crash-summary";
  summary.textContent = `${breadcrumb.name}: ${breadcrumb.message}`;

  const actions = document.createElement("div");
  actions.className = "recovery-actions";

  const reloadBtn = document.createElement("button");
  reloadBtn.type = "button";
  reloadBtn.className = "btn-primary-pill recovery-action-btn";
  reloadBtn.textContent = labels.reloadAppButton;
  reloadBtn.addEventListener("click", () => window.location.reload());

  const resetBtn = document.createElement("button");
  resetBtn.type = "button";
  resetBtn.className = "btn-glass-pill recovery-action-btn";
  resetBtn.textContent = labels.resetPrefsButton;
  resetBtn.addEventListener("click", () => {
    resetLocalPreferences();
    resetBtn.disabled = true;
  });

  const diagBtn = document.createElement("button");
  diagBtn.type = "button";
  diagBtn.className = "btn-glass-pill recovery-action-btn";
  diagBtn.textContent = labels.downloadDiagnosticsButton;
  diagBtn.addEventListener("click", () => {
    const base = getDiagnosticBundleInput();
    const bundle = buildRedactedDiagnosticBundle({
      ...base,
      safeModeActive: true,
      crashBreadcrumb: breadcrumb,
    });
    downloadRedactedDiagnosticBundle(serializeRedactedDiagnosticBundle(bundle));
  });

  actions.append(reloadBtn, resetBtn, diagBtn);
  card.append(heading, body, summary, actions);
  root.appendChild(card);
  container.replaceChildren(root);
}

export function mountMumboWebApp(container: HTMLElement): () => void {
  let controllerRef: MumboWebClientController | null = null;
  let transportRef: LiveKitWebVoiceTransport | null = null;
  let unmounted = false;
  let fatalTriggered = false;
  let capturedBreadcrumb: CrashBreadcrumb | null = null;

  const getDiagnosticBundleInput = (): DiagnosticBundleInput => {
    try {
      const state = controllerRef?.getState();
      if (!state) {
        return { safeModeActive: fatalTriggered, crashBreadcrumb: capturedBreadcrumb };
      }
      return {
        appVersion: state.update.currentVersion,
        safeModeActive: fatalTriggered,
        update: state.update,
        preferences: {
          theme: state.theme,
          transmitMode: state.transmitMode,
          notifyChatMention: state.notifyChatMention,
          autoCheckEnabled: state.update.autoCheckEnabled,
          updateChannel: state.update.channel,
          customManifestUrl: state.update.customManifestUrl,
        },
        crashBreadcrumb: capturedBreadcrumb,
      };
    } catch {
      return { safeModeActive: fatalTriggered, crashBreadcrumb: capturedBreadcrumb };
    }
  };

  const showFatalRecovery = (breadcrumb: CrashBreadcrumb): void => {
    if (unmounted || fatalTriggered) return;
    fatalTriggered = true;
    capturedBreadcrumb = breadcrumb;
    try {
      render(
        <FatalRecoveryView
          breadcrumb={breadcrumb}
          getDiagnosticBundleInput={getDiagnosticBundleInput}
        />,
        container,
      );
    } catch {
      try {
        renderDomEmergencyFallback(container, breadcrumb, getDiagnosticBundleInput);
      } catch {
        // Last-resort swallow so global error handler never loops.
      }
    }
  };

  const handleWindowError = (event: ErrorEvent): void => {
    if (unmounted || fatalTriggered) return;
    if (classifyGlobalErrorEvent(event) !== "fatal") return;
    const fatal = createFatalErrorState("window_error", event.error ?? event.message);
    showFatalRecovery(fatal.breadcrumb);
  };

  const handleUnhandledRejection = (event: PromiseRejectionEvent): void => {
    if (unmounted || fatalTriggered) return;
    if (classifyUnhandledRejection(event.reason) !== "fatal") return;
    const fatal = createFatalErrorState("unhandled_rejection", event.reason);
    showFatalRecovery(fatal.breadcrumb);
  };

  const hasWindow = typeof window !== "undefined" && typeof window.addEventListener === "function";
  if (hasWindow) {
    window.addEventListener("error", handleWindowError);
    window.addEventListener("unhandledrejection", handleUnhandledRejection);
  }

  try {
    const roomFactory = createBrowserLiveKitRoomFactory();
    const transport = new LiveKitWebVoiceTransport({
      roomFactory,
      qosPollIntervalMs: 3000,
      onQoSUpdate: (snapshot) => {
        controllerRef?.handleQoSUpdate(snapshot);
      },
    });
    transportRef = transport;
    const controller = new MumboWebClientController({
      transport,
      roomFactory,
      attachMcpBridge: true,
    });
    controllerRef = controller;

    const refreshQoS = () => {
      void transport.collectMediaQoS().catch(() => {
        // Ignore stats polling errors when disconnected or unsupported.
      });
    };

    render(
      <ErrorBoundary
        getDiagnosticBundleInput={getDiagnosticBundleInput}
        onCapture={(breadcrumb) => {
          if (!fatalTriggered) {
            fatalTriggered = true;
            capturedBreadcrumb = breadcrumb;
          }
        }}
      >
        <App controller={controller} onRefreshQoS={refreshQoS} />
      </ErrorBoundary>,
      container,
    );
    controller.scheduleDeferredUpdateCheck();
  } catch (err) {
    const fatal = createFatalErrorState("error_boundary", err);
    showFatalRecovery(fatal.breadcrumb);
  }

  return () => {
    unmounted = true;
    if (hasWindow && typeof window.removeEventListener === "function") {
      window.removeEventListener("error", handleWindowError);
      window.removeEventListener("unhandledrejection", handleUnhandledRejection);
    }
    try {
      render(null, container);
    } catch {
      // Ignore unmount errors during teardown.
    }
    controllerRef?.dispose();
    if (transportRef) {
      void transportRef.disconnect();
    }
  };
}
