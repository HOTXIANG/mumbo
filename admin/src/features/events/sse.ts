import type { DiagnosticEvent, EventStreamStatus, SSELagPayload } from "../../api/types.ts";

export const DEFAULT_SSE_BUFFER_LIMIT = 500;
export const DEFAULT_SSE_BASE_BACKOFF_MS = 1_000;
export const DEFAULT_SSE_MAX_BACKOFF_MS = 30_000;

export interface ParsedSSEFrame {
  id?: string;
  event?: string;
  data: string;
}

export class SSEParser {
  #remainder = "";
  #id: string | undefined;
  #event: string | undefined;
  #dataLines: string[] = [];

  feed(chunk: string): ParsedSSEFrame[] {
    this.#remainder += chunk.replace(/\r\n/g, "\n").replace(/\r/g, "\n");
    const frames: ParsedSSEFrame[] = [];

    let newlineIndex = this.#remainder.indexOf("\n");
    while (newlineIndex !== -1) {
      const line = this.#remainder.slice(0, newlineIndex);
      this.#remainder = this.#remainder.slice(newlineIndex + 1);

      if (line === "") {
        const flushed = this.#flushFrame();
        if (flushed) frames.push(flushed);
      } else if (line.startsWith(":")) {
        // Comment / heartbeat line — ignore for frame output.
      } else {
        const colonIdx = line.indexOf(":");
        const field = colonIdx === -1 ? line : line.slice(0, colonIdx);
        let value = colonIdx === -1 ? "" : line.slice(colonIdx + 1);
        if (value.startsWith(" ")) value = value.slice(1);

        if (field === "id") {
          if (!value.includes("\0")) this.#id = value;
        } else if (field === "event") {
          this.#event = value;
        } else if (field === "data") {
          this.#dataLines.push(value);
        }
      }

      newlineIndex = this.#remainder.indexOf("\n");
    }

    return frames;
  }

  reset(): void {
    this.#remainder = "";
    this.#id = undefined;
    this.#event = undefined;
    this.#dataLines = [];
  }

  #flushFrame(): ParsedSSEFrame | null {
    const hasData = this.#dataLines.length > 0;
    const id = this.#id;
    const event = this.#event;
    const data = this.#dataLines.join("\n");

    this.#id = undefined;
    this.#event = undefined;
    this.#dataLines = [];

    if (!hasData) return null;
    return { id, event, data };
  }
}

export interface BoundedBufferResult<T> {
  items: T[];
  droppedTotal: number;
}

export function appendBoundedEvents<T>(
  current: ReadonlyArray<T>,
  incoming: ReadonlyArray<T>,
  limit = DEFAULT_SSE_BUFFER_LIMIT,
  previousDropped = 0,
): BoundedBufferResult<T> {
  const safeLimit = Math.max(1, Math.floor(limit));
  const combined = incoming.length === 0 ? [...current] : [...current, ...incoming];
  if (combined.length <= safeLimit) {
    return { items: combined, droppedTotal: previousDropped };
  }
  const excess = combined.length - safeLimit;
  return {
    items: combined.slice(excess),
    droppedTotal: previousDropped + excess,
  };
}

export function computeReconnectDelayMs(
  attempt: number,
  options: {
    baseMs?: number;
    maxMs?: number;
    jitterRatio?: number;
    random?: () => number;
  } = {},
): number {
  const baseMs = options.baseMs ?? DEFAULT_SSE_BASE_BACKOFF_MS;
  const maxMs = options.maxMs ?? DEFAULT_SSE_MAX_BACKOFF_MS;
  const safeAttempt = Math.max(0, Math.floor(attempt));
  const exp = Math.min(maxMs, baseMs * 2 ** safeAttempt);
  const jitterRatio = options.jitterRatio ?? 0;
  if (jitterRatio <= 0) return Math.round(exp);
  const rand = options.random ? options.random() : Math.random();
  const clamped = Math.min(1, Math.max(0, rand));
  const factor = 1 - jitterRatio + clamped * jitterRatio * 2;
  return Math.min(maxMs, Math.max(baseMs, Math.round(exp * factor)));
}

const FORBIDDEN_URL_PARAMS = ["token", "auth", "authorization", "jwt", "secret", "csrf"];

export function buildEventsStreamPath(types?: ReadonlyArray<string>): string {
  const normalized = (types ?? [])
    .map((item) => item.trim())
    .filter((item) => item.length > 0);
  if (normalized.length === 0) {
    return "/api/v1/admin/events/stream";
  }
  const params = new URLSearchParams();
  params.set("types", normalized.join(","));
  for (const key of params.keys()) {
    if (FORBIDDEN_URL_PARAMS.includes(key.toLowerCase())) {
      throw new Error(`forbidden SSE query parameter: ${key}`);
    }
  }
  return `/api/v1/admin/events/stream?${params.toString()}`;
}

export type EventSeverity = "info" | "warning" | "error";

export function classifyEventSeverity(ev: DiagnosticEvent): EventSeverity {
  const haystack = `${ev.type} ${ev.summary}`.toLowerCase();
  if (
    haystack.includes("error") ||
    haystack.includes("failed") ||
    haystack.includes("reject") ||
    haystack.includes("not_ready") ||
    haystack.includes("critical") ||
    haystack.includes("unauthorized")
  ) {
    return "error";
  }
  if (
    haystack.includes("warn") ||
    haystack.includes("ban") ||
    haystack.includes("kick") ||
    haystack.includes("deafen") ||
    haystack.includes("mute") ||
    haystack.includes("stale") ||
    haystack.includes("lag") ||
    haystack.includes("denied")
  ) {
    return "warning";
  }
  return "info";
}

export function matchesEventTypeFilter(eventType: string, filterText: string): boolean {
  const tokens = filterText
    .split(",")
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
  if (tokens.length === 0) return true;
  const lower = eventType.toLowerCase();
  return tokens.some((token) => lower === token || lower.includes(token));
}

export interface EventStreamCallbacks {
  types?: ReadonlyArray<string>;
  lastEventId?: string;
  onEvent: (event: DiagnosticEvent) => void;
  onLag?: (lag: SSELagPayload) => void;
  onStatus?: (status: EventStreamStatus, detail?: { attempt?: number; delayMs?: number; message?: string }) => void;
}

export interface EventStreamSubscription {
  close(): void;
}

export interface RunFetchEventStreamOptions extends EventStreamCallbacks {
  url: string;
  fetchImpl: typeof fetch;
  bearerToken?: string | null;
  baseBackoffMs?: number;
  maxBackoffMs?: number;
  maxReconnectAttempts?: number;
  jitterRatio?: number;
  random?: () => number;
  onUnauthorized?: () => void;
}

export function parseLagPayload(raw: string): SSELagPayload | null {
  try {
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object") return null;
    const obj = parsed as Record<string, unknown>;
    if (obj.reason !== "replay_gap" && obj.reason !== "slow_consumer") return null;
    return {
      reason: obj.reason,
      after_id: typeof obj.after_id === "number" ? obj.after_id : undefined,
      dropped: typeof obj.dropped === "number" ? obj.dropped : undefined,
    };
  } catch {
    return null;
  }
}

export function parseDiagnosticEvent(raw: string, fallbackId?: string): DiagnosticEvent | null {
  try {
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object") return null;
    const obj = parsed as Record<string, unknown>;
    const numericId =
      typeof obj.id === "number"
        ? obj.id
        : fallbackId && /^\d+$/.test(fallbackId)
          ? Number.parseInt(fallbackId, 10)
          : NaN;
    if (!Number.isFinite(numericId) || numericId <= 0) return null;
    if (typeof obj.timestamp !== "string" || typeof obj.type !== "string" || typeof obj.summary !== "string") {
      return null;
    }
    return {
      id: numericId,
      timestamp: obj.timestamp,
      type: obj.type,
      summary: obj.summary,
      data: obj.data && typeof obj.data === "object" && !Array.isArray(obj.data)
        ? (obj.data as Record<string, unknown>)
        : undefined,
    };
  } catch {
    return null;
  }
}

function waitWithAbort(ms: number, signal: AbortSignal): Promise<boolean> {
  if (signal.aborted) return Promise.resolve(false);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      signal.removeEventListener("abort", onAbort);
      resolve(true);
    }, ms);
    const onAbort = () => {
      clearTimeout(timer);
      resolve(false);
    };
    signal.addEventListener("abort", onAbort, { once: true });
  });
}

export function runFetchEventStream(options: RunFetchEventStreamOptions): EventStreamSubscription {
  const controller = new AbortController();
  let lastEventId = options.lastEventId?.trim() || "";
  let attempt = 0;

  const urlObj = options.url;
  if (/[?&](token|auth|authorization|jwt|secret|csrf)=/i.test(urlObj)) {
    throw new Error("SSE stream URL must never contain auth tokens");
  }

  const loop = async () => {
    while (!controller.signal.aborted) {
      options.onStatus?.(attempt === 0 ? "connecting" : "reconnecting", { attempt });

      const headers = new Headers();
      headers.set("Accept", "text/event-stream");
      if (lastEventId) {
        headers.set("Last-Event-ID", lastEventId);
      }
      if (options.bearerToken) {
        headers.set("Authorization", `Bearer ${options.bearerToken}`);
      }

      try {
        const response = await options.fetchImpl(options.url, {
          method: "GET",
          headers,
          credentials: "same-origin",
          cache: "no-store",
          signal: controller.signal,
        });

        if (response.status === 401) {
          options.onUnauthorized?.();
          options.onStatus?.("error", { message: "Unauthorized (401)" });
          return;
        }
        if (response.status === 403 || response.status === 404 || response.status === 400) {
          options.onStatus?.("error", { message: `Stream rejected (${response.status})` });
          return;
        }
        if (!response.ok || !response.body) {
          throw new Error(`Unexpected stream response (${response.status})`);
        }

        attempt = 0;
        options.onStatus?.("connected");

        const reader = response.body.getReader();
        const decoder = new TextDecoder();
        const parser = new SSEParser();

        try {
          while (!controller.signal.aborted) {
            const { value, done } = await reader.read();
            if (done) break;
            if (!value) continue;
            const text = decoder.decode(value, { stream: true });
            const frames = parser.feed(text);
            for (const frame of frames) {
              if (frame.event === "lag") {
                const lag = parseLagPayload(frame.data);
                if (lag) options.onLag?.(lag);
                continue;
              }
              const ev = parseDiagnosticEvent(frame.data, frame.id);
              if (ev) {
                lastEventId = frame.id?.trim() || String(ev.id);
                options.onEvent(ev);
              }
            }
          }
          const flushed = decoder.decode();
          if (flushed) {
            const frames = parser.feed(flushed);
            for (const frame of frames) {
              if (frame.event === "lag") {
                const lag = parseLagPayload(frame.data);
                if (lag) options.onLag?.(lag);
                continue;
              }
              const ev = parseDiagnosticEvent(frame.data, frame.id);
              if (ev) {
                lastEventId = frame.id?.trim() || String(ev.id);
                options.onEvent(ev);
              }
            }
          }
        } finally {
          reader.releaseLock();
        }
      } catch (err) {
        if (controller.signal.aborted) break;
        const maxAttempts = options.maxReconnectAttempts;
        if (maxAttempts !== undefined && attempt >= maxAttempts) {
          options.onStatus?.("error", {
            attempt,
            message: err instanceof Error ? err.message : "Stream disconnected",
          });
          return;
        }
      }

      if (controller.signal.aborted) break;
      const delayMs = computeReconnectDelayMs(attempt, {
        baseMs: options.baseBackoffMs,
        maxMs: options.maxBackoffMs,
        jitterRatio: options.jitterRatio ?? 0.2,
        random: options.random,
      });
      attempt += 1;
      options.onStatus?.("reconnecting", { attempt, delayMs });
      const continued = await waitWithAbort(delayMs, controller.signal);
      if (!continued) break;
    }
    options.onStatus?.("stopped");
  };

  void loop();

  return {
    close() {
      controller.abort();
    },
  };
}
