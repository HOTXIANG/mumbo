/**
 * Pure crash-state normalization and global error filtering helpers for
 * `ErrorBoundary.tsx` and `mount.tsx`. Kept JSX-free so Node 22+ tests can
 * import this module directly without a DOM or bundler.
 */

import { normalizeCrashBreadcrumb } from "../diagnostics.ts";
import type { CrashBreadcrumb, CrashSource } from "../diagnostics.ts";

export interface FatalErrorState {
  hasError: true;
  breadcrumb: CrashBreadcrumb;
}

export interface GlobalErrorEventLike {
  message?: unknown;
  filename?: unknown;
  error?: unknown;
  target?: unknown;
}

const IGNORED_RESOURCE_TAGS = new Set(["IMG", "AUDIO", "VIDEO", "LINK", "TRACK", "SOURCE"]);

const IGNORED_RUNTIME_MESSAGES = [
  "ResizeObserver loop limit exceeded",
  "ResizeObserver loop completed with undelivered notifications.",
];

function safeStringProp(obj: unknown, key: string): string {
  try {
    if (typeof obj === "object" && obj !== null && key in obj) {
      const val = (obj as Record<string, unknown>)[key];
      return typeof val === "string" ? val : val == null ? "" : String(val);
    }
  } catch {
    // Guard against throwing getters / hostile proxy objects.
  }
  return "";
}

function safeUnknownProp(obj: unknown, key: string): unknown {
  try {
    if (typeof obj === "object" && obj !== null && key in obj) {
      return (obj as Record<string, unknown>)[key];
    }
  } catch {
    return undefined;
  }
  return undefined;
}

function readTagName(target: unknown): string {
  try {
    if (typeof target === "object" && target !== null && "tagName" in target) {
      const tag = (target as { tagName?: unknown }).tagName;
      return typeof tag === "string" ? tag.toUpperCase() : "";
    }
  } catch {
    return "";
  }
  return "";
}

export function isAbortLikeError(error: unknown): boolean {
  if (typeof error !== "object" || error === null) return false;
  return safeStringProp(error, "name") === "AbortError";
}

/**
 * Classifies a `window` `"error"` event so benign resource failures and
 * cross-origin / ResizeObserver noise do not lock out the UI, while real
 * runtime exceptions trigger the fatal recovery screen.
 */
export function classifyGlobalErrorEvent(event: GlobalErrorEventLike): "fatal" | "ignore" {
  const target = safeUnknownProp(event, "target");
  const tagName = readTagName(target);
  const errorValue = safeUnknownProp(event, "error");
  if (tagName && IGNORED_RESOURCE_TAGS.has(tagName) && errorValue == null) {
    return "ignore";
  }

  const message = safeStringProp(event, "message").trim();
  const filename = safeStringProp(event, "filename").trim();

  if (IGNORED_RUNTIME_MESSAGES.some((ignored) => message === ignored)) {
    return "ignore";
  }

  // Opaque cross-origin script error with no exception payload or filename.
  if (message === "Script error." && errorValue == null && filename.length === 0) {
    return "ignore";
  }

  return "fatal";
}

export function classifyUnhandledRejection(reason: unknown): "fatal" | "ignore" {
  if (isAbortLikeError(reason)) {
    return "ignore";
  }
  return "fatal";
}

/**
 * Converts any thrown error / rejection reason into a bounded, double-redacted
 * fatal recovery state. Never throws, even for hostile/circular/throwing objects.
 */
export function createFatalErrorState(
  source: CrashSource,
  rawError: unknown,
  options: { timestamp?: string; appVersion?: string } = {},
): FatalErrorState {
  let name = "Error";
  let message = "Unexpected error";
  let stack = "";

  try {
    if (rawError instanceof Error) {
      name = rawError.name || "Error";
      message = rawError.message || "Unexpected error";
      stack = typeof rawError.stack === "string" ? rawError.stack : "";
    } else if (typeof rawError === "string") {
      message = rawError || "Unexpected error";
    } else if (typeof rawError === "object" && rawError !== null) {
      const candidateName = safeStringProp(rawError, "name").trim();
      const candidateMsg = safeStringProp(rawError, "message").trim();
      const candidateStack = safeStringProp(rawError, "stack");
      if (candidateName) name = candidateName;
      if (candidateMsg) {
        message = candidateMsg;
      } else {
        message = "Non-Error runtime failure";
      }
      if (candidateStack) stack = candidateStack;
    } else if (rawError !== undefined && rawError !== null) {
      message = String(rawError);
    }
  } catch {
    name = "Error";
    message = "Unreadable runtime error";
    stack = "";
  }

  return {
    hasError: true,
    breadcrumb: normalizeCrashBreadcrumb({
      source,
      name,
      message,
      stack,
      timestamp: options.timestamp,
      appVersion: options.appVersion,
    }),
  };
}
