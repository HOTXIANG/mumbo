import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { LiveKitWebVoiceTransport } from "../src/index.ts";
import type { LiveKitEventHandler, LiveKitRoomFactory, LiveKitRoomLike } from "../src/index.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import {
  DEFAULT_AUTO_CHECK_INTERVAL_MS,
  DEFAULT_PREVIEW_MANIFEST_URL,
  DEFAULT_STABLE_MANIFEST_URL,
  DEFAULT_UPDATE_PREFERENCES,
  MAX_MANIFEST_RESPONSE_BYTES,
  UPDATE_PREFS_STORAGE_KEY,
  checkForWebUpdate,
  compareSemVer,
  formatRelativeUpdateCheckTime,
  getRuntimeWebVersion,
  getUpdateUiLabels,
  loadUpdatePreferences,
  parseSemVer,
  redactUpdateErrorMessage,
  saveUpdatePreferences,
  selectWebUpdateArtifact,
  shouldRenderFloatingUpdatePrompt,
  shouldRunAutoUpdateCheck,
  shouldShowUpdatePrompt,
  validateCustomManifestUrl,
  validateUpdateManifest,
} from "../src/update-checker.ts";
import type { UpdateManifest, UpdateStorageLike } from "../src/update-checker.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = join(TEST_DIR, "..");
const REPO_ROOT = join(WEB_ROOT, "../..");
const FIXTURES_DIR = join(REPO_ROOT, "protocol/fixtures/update-manifest");

class MemoryStorage implements UpdateStorageLike {
  readonly data = new Map<string, string>();
  getItem(key: string): string | null {
    return this.data.get(key) ?? null;
  }
  setItem(key: string, value: string): void {
    this.data.set(key, value);
  }
}

class FakeRoom implements LiveKitRoomLike {
  isRecording = false;
  localParticipant = {
    identity: "alice",
    setMicrophoneEnabled: async () => undefined,
  };
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();
  async connect(): Promise<void> {}
  async disconnect(): Promise<void> {}
  on(event: string, handler: LiveKitEventHandler): unknown {
    const set = this.handlers.get(event) ?? new Set<LiveKitEventHandler>();
    set.add(handler);
    this.handlers.set(event, set);
    return this;
  }
  off(event: string, handler: LiveKitEventHandler): unknown {
    this.handlers.get(event)?.delete(handler);
    return this;
  }
}

function makeRoomFactory(): LiveKitRoomFactory {
  return { createRoom: () => new FakeRoom() };
}

function loadSampleManifest(): UpdateManifest {
  return JSON.parse(readFileSync(join(FIXTURES_DIR, "manifest.sample.json"), "utf8")) as UpdateManifest;
}

function makeJsonResponse(
  body: unknown,
  init: { status?: number; url?: string; headers?: Record<string, string> } = {},
): Response {
  const response = new Response(JSON.stringify(body), {
    status: init.status ?? 200,
    headers: {
      "content-type": "application/json",
      ...(init.headers ?? {}),
    },
  });
  if (init.url) {
    Object.defineProperty(response, "url", { value: init.url, configurable: true });
  }
  return response;
}

test("validates canonical manifest.sample.json and selects web_bundle/web_reload artifact", () => {
  const sample = loadSampleManifest();
  const result = validateUpdateManifest(sample);
  assert.equal(result.ok, true);
  if (!result.ok) return;

  assert.equal(result.manifest.schema_version, 1);
  assert.equal(result.manifest.channel, "stable");
  assert.equal(result.manifest.version, "0.2.0");

  const webArtifact = selectWebUpdateArtifact(result.manifest);
  assert.ok(webArtifact);
  assert.equal(webArtifact.platform, "web");
  assert.equal(webArtifact.arch, "noarch");
  assert.equal(webArtifact.format, "web_bundle");
  assert.equal(webArtifact.install_mode, "web_reload");
  assert.equal(webArtifact.sha256, "4444444444444444444444444444444444444444444444444444444444444444");
});

test("rejects every negative vector in protocol/fixtures/update-manifest/invalid-cases.json", () => {
  const raw = JSON.parse(
    readFileSync(join(FIXTURES_DIR, "invalid-cases.json"), "utf8"),
  ) as {
    cases: Array<{ name: string; expected_error_path: string; reason: string; manifest: unknown }>;
  };

  assert.ok(raw.cases.length >= 33, `Expected at least 33 invalid cases, got ${raw.cases.length}`);
  for (const vector of raw.cases) {
    const res = validateUpdateManifest(vector.manifest);
    assert.equal(res.ok, false, `Expected invalid case "${vector.name}" to be rejected (${vector.reason})`);
    if (!res.ok) {
      assert.equal(
        res.path,
        vector.expected_error_path,
        `Unexpected error path for "${vector.name}": got ${res.path}, expected ${vector.expected_error_path}`,
      );
    }
  }
});

test("SemVer 2.0.0 parsing and precedence comparator handles edge cases strictly", () => {
  // Ordered precedence chain from SemVer 2.0.0 §11.
  const ordered = [
    "1.0.0-alpha",
    "1.0.0-alpha.1",
    "1.0.0-alpha.beta",
    "1.0.0-beta",
    "1.0.0-beta.2",
    "1.0.0-beta.11",
    "1.0.0-rc.1",
    "1.0.0",
    "1.0.1",
    "1.1.0",
    "2.0.0",
  ];

  for (let i = 0; i < ordered.length; i += 1) {
    assert.equal(compareSemVer(ordered[i], ordered[i]), 0);
    for (let j = i + 1; j < ordered.length; j += 1) {
      assert.equal(compareSemVer(ordered[i], ordered[j]), -1, `${ordered[i]} < ${ordered[j]}`);
      assert.equal(compareSemVer(ordered[j], ordered[i]), 1, `${ordered[j]} > ${ordered[i]}`);
    }
  }

  // Build metadata is ignored for precedence.
  assert.equal(compareSemVer("1.0.0+build.1", "1.0.0+build.2"), 0);
  assert.equal(compareSemVer("1.0.0+20130313144700", "1.0.0"), 0);
  assert.equal(compareSemVer("1.0.0-alpha+001", "1.0.0-alpha+exp.sha.5114f85"), 0);

  // Invalid strings rejected.
  for (const invalid of ["v0.2.0", "01.0.0", "0.01.0", "0.0.01", "1.0.0-01", "1.0", "latest", ""]) {
    assert.equal(parseSemVer(invalid), null, `Expected invalid SemVer: ${invalid}`);
  }
});

test("validateCustomManifestUrl accepts safe HTTPS and same-origin relative paths and rejects unsafe URLs", () => {
  assert.deepEqual(validateCustomManifestUrl(""), { ok: true, url: "", isRelative: false });
  assert.deepEqual(validateCustomManifestUrl("   "), { ok: true, url: "", isRelative: false });
  assert.deepEqual(validateCustomManifestUrl("./update-manifest.json"), {
    ok: true,
    url: "./update-manifest.json",
    isRelative: true,
  });
  assert.deepEqual(validateCustomManifestUrl("/releases/update-manifest.json"), {
    ok: true,
    url: "/releases/update-manifest.json",
    isRelative: true,
  });
  assert.deepEqual(validateCustomManifestUrl("https://example.invalid/update-manifest.json"), {
    ok: true,
    url: "https://example.invalid/update-manifest.json",
    isRelative: false,
  });
  assert.deepEqual(validateCustomManifestUrl("https://mirror.example.invalid:8443/feed.json"), {
    ok: true,
    url: "https://mirror.example.invalid:8443/feed.json",
    isRelative: false,
  });

  const rejected = [
    "http://example.invalid/update-manifest.json",
    "HTTPS://example.invalid/update-manifest.json",
    "https://user:pass@example.invalid/update-manifest.json",
    "https://token@example.invalid/update-manifest.json",
    "javascript:alert(1)",
    "data:application/json,{}",
    "//example.invalid/update-manifest.json",
    "../update-manifest.json",
    "./releases/../update-manifest.json",
    "https://example.invalid/manifest with spaces.json",
    "https://example.invalid/bad\nline.json",
    "/bad\\path.json",
  ];
  for (const url of rejected) {
    const res = validateCustomManifestUrl(url);
    assert.equal(res.ok, false, `Expected URL to be rejected: ${url}`);
  }
});

test("checkForWebUpdate detects stable/preview updates, enforces privacy flags, and flags mandatory updates", async () => {
  const sample = loadSampleManifest();
  const captured: Array<{ url: string; init?: RequestInit }> = [];

  const fetchImpl: typeof fetch = async (input, init) => {
    captured.push({ url: String(input), init });
    return makeJsonResponse(sample, { url: String(input) });
  };

  const stableResult = await checkForWebUpdate({
    currentVersion: "0.1.0",
    channel: "stable",
    fetchImpl,
    now: () => new Date("2026-12-27T12:00:00Z"),
  });
  assert.equal(stableResult.status, "available");
  assert.equal(captured[0].url, DEFAULT_STABLE_MANIFEST_URL);
  assert.equal(captured[0].init?.cache, "no-store");
  assert.equal(captured[0].init?.credentials, "omit");
  if (stableResult.status === "available") {
    assert.equal(stableResult.manifest.version, "0.2.0");
    assert.equal(stableResult.updateRequired, false);
    assert.equal(stableResult.checkedAt, "2026-12-27T12:00:00.000Z");
  }

  // Mandatory update when currentVersion < min_supported_version.
  const mandatoryManifest: UpdateManifest = {
    ...sample,
    channel: "preview",
    version: "0.3.0-beta.1",
    tag: "preview",
    min_supported_version: "0.2.0",
  };
  const previewResult = await checkForWebUpdate({
    currentVersion: "0.1.0",
    channel: "preview",
    fetchImpl: async (input, init) => {
      captured.push({ url: String(input), init });
      return makeJsonResponse(mandatoryManifest, { url: String(input) });
    },
  });
  assert.equal(captured[1].url, DEFAULT_PREVIEW_MANIFEST_URL);
  assert.equal(previewResult.status, "available");
  if (previewResult.status === "available") {
    assert.equal(previewResult.updateRequired, true);
    assert.equal(previewResult.manifest.channel, "preview");
  }

  // Same version -> up_to_date.
  const upToDate = await checkForWebUpdate({
    currentVersion: "0.2.0",
    channel: "stable",
    fetchImpl: async (input) => makeJsonResponse(sample, { url: String(input) }),
  });
  assert.equal(upToDate.status, "up_to_date");

  // Same-origin relative manifest path works.
  const relative = await checkForWebUpdate({
    currentVersion: "0.1.0",
    channel: "stable",
    customManifestUrl: "./update-manifest.json",
    fetchImpl: async (input) => {
      assert.equal(String(input), "./update-manifest.json");
      return makeJsonResponse(sample);
    },
  });
  assert.equal(relative.status, "available");
});

test("checkForWebUpdate enforces HTTPS redirect guard, size cap, missing web artifact, and error redaction", async () => {
  const sample = loadSampleManifest();

  // Redirect downgrade from HTTPS to HTTP must fail.
  const downgraded = await checkForWebUpdate({
    currentVersion: "0.1.0",
    channel: "stable",
    customManifestUrl: "https://example.invalid/update-manifest.json",
    fetchImpl: async () =>
      makeJsonResponse(sample, { url: "http://example.invalid/update-manifest.json" }),
  });
  assert.equal(downgraded.status, "error");
  if (downgraded.status === "error") {
    assert.match(downgraded.errorMessage, /HTTPS-only/);
  }

  // Error redaction strips query strings, fragments, userinfo, and Bearer tokens.
  const networkFail = await checkForWebUpdate({
    currentVersion: "0.1.0",
    channel: "stable",
    fetchImpl: async () => {
      throw new Error(
        "Failed fetching https://user:secretpass@example.invalid/feed.json?token=SUPERSECRET#frag with Bearer abc.def.ghi",
      );
    },
  });
  assert.equal(networkFail.status, "error");
  if (networkFail.status === "error") {
    assert.equal(networkFail.errorMessage.includes("SUPERSECRET"), false);
    assert.equal(networkFail.errorMessage.includes("secretpass"), false);
    assert.equal(networkFail.errorMessage.includes("abc.def.ghi"), false);
    assert.equal(networkFail.errorMessage.includes("#frag"), false);
    assert.ok(networkFail.errorMessage.includes("[redacted]"));
  }
  assert.equal(
    redactUpdateErrorMessage("Error at /mirror/update-manifest.json?sig=TOPSECRET#x"),
    "Error at /mirror/update-manifest.json",
  );

  // Oversized manifest rejected via content-length.
  const oversized = await checkForWebUpdate({
    currentVersion: "0.1.0",
    channel: "stable",
    fetchImpl: async () =>
      makeJsonResponse(sample, {
        headers: { "content-length": String(MAX_MANIFEST_RESPONSE_BYTES + 10) },
      }),
  });
  assert.equal(oversized.status, "error");

  // Missing web_bundle artifact rejected.
  const noWebArtifact: UpdateManifest = {
    ...sample,
    artifacts: sample.artifacts.filter((a) => a.platform !== "web"),
  };
  const missingWeb = await checkForWebUpdate({
    currentVersion: "0.1.0",
    channel: "stable",
    fetchImpl: async () => makeJsonResponse(noWebArtifact),
  });
  assert.equal(missingWeb.status, "error");
  if (missingWeb.status === "error") {
    assert.match(missingWeb.errorMessage, /web_bundle/);
  }
});

test("update preference persistence handles valid, corrupted, invalid, and throwing storage", () => {
  const storage = new MemoryStorage();
  saveUpdatePreferences(
    {
      channel: "preview",
      autoCheckEnabled: false,
      customManifestUrl: "https://example.invalid/update-manifest.json",
      dismissedVersion: "0.2.0",
      lastCheckedAt: "2026-12-27T01:02:03Z",
    },
    storage,
  );
  assert.deepEqual(loadUpdatePreferences(storage), {
    channel: "preview",
    autoCheckEnabled: false,
    customManifestUrl: "https://example.invalid/update-manifest.json",
    dismissedVersion: "0.2.0",
    lastCheckedAt: "2026-12-27T01:02:03Z",
  });

  // Invalid values sanitized safely.
  storage.setItem(
    UPDATE_PREFS_STORAGE_KEY,
    JSON.stringify({
      channel: "nightly",
      autoCheckEnabled: "nope",
      customManifestUrl: "http://insecure.invalid/update-manifest.json",
      dismissedVersion: "v0.2.0",
      lastCheckedAt: "not-a-date",
    }),
  );
  assert.deepEqual(loadUpdatePreferences(storage), DEFAULT_UPDATE_PREFERENCES);

  // Corrupted JSON falls back cleanly.
  storage.setItem(UPDATE_PREFS_STORAGE_KEY, "{broken");
  assert.deepEqual(loadUpdatePreferences(storage), DEFAULT_UPDATE_PREFERENCES);

  // Throwing storage never throws.
  const brokenStorage: UpdateStorageLike = {
    getItem() {
      throw new Error("denied");
    },
    setItem() {
      throw new Error("quota");
    },
  };
  assert.deepEqual(loadUpdatePreferences(brokenStorage), DEFAULT_UPDATE_PREFERENCES);
  assert.doesNotThrow(() => saveUpdatePreferences(DEFAULT_UPDATE_PREFERENCES, brokenStorage));
});

test("controller manages update checks, dismissal, custom URL validation, and active-call reload safety", async () => {
  const sample = loadSampleManifest();
  const storage = new MemoryStorage();
  let reloadCalls = 0;

  const transport = new LiveKitWebVoiceTransport({
    roomFactory: makeRoomFactory(),
    qosPollIntervalMs: 0,
  });
  const controller = new MumboWebClientController({
    transport,
    storage,
    currentWebVersion: "0.1.0",
    updateFetchImpl: async () => makeJsonResponse(sample),
    reloadPage: () => {
      reloadCalls += 1;
    },
    updateNow: () => new Date("2026-12-27T05:00:00Z"),
  });

  try {
    // Rejects insecure custom URL without persisting.
    const badUrl = controller.setCustomUpdateManifestUrl("http://example.invalid/manifest.json");
    assert.equal(badUrl.ok, false);
    assert.equal(controller.getState().update.customManifestUrl, "");

    // Valid check detects update without reloading automatically.
    const checkRes = await controller.checkForUpdates();
    assert.equal(checkRes.status, "available");
    assert.equal(reloadCalls, 0);
    assert.equal(shouldShowUpdatePrompt(controller.getState().update), true);

    // Dismiss suppresses prompt for that version and persists.
    controller.dismissUpdatePrompt("0.2.0");
    assert.equal(shouldShowUpdatePrompt(controller.getState().update), false);
    assert.equal(loadUpdatePreferences(storage).dismissedVersion, "0.2.0");
    controller.clearDismissedUpdateVersion();
    assert.equal(shouldShowUpdatePrompt(controller.getState().update), true);

    // Active-call guard: reloadForUpdate() refuses without confirmation.
    const fakeState = controller.getState();
    (controller as unknown as { state: typeof fakeState }).state = {
      ...fakeState,
      connectionState: { status: "connected", room_name: "r-1" },
    };
    assert.equal(controller.reloadForUpdate(), false);
    assert.equal(reloadCalls, 0);
    assert.equal(controller.reloadForUpdate({ confirmedActiveCall: true }), true);
    assert.equal(reloadCalls, 1);

    // Disconnected reload succeeds directly.
    const stateAfter = controller.getState();
    (controller as unknown as { state: typeof stateAfter }).state = {
      ...stateAfter,
      connectionState: { status: "disconnected" },
    };
    assert.equal(controller.reloadForUpdate(), true);
    assert.equal(reloadCalls, 2);

    // Channel switch resets stale update result and persists.
    controller.setUpdateChannel("preview");
    assert.equal(controller.getState().update.channel, "preview");
    assert.equal(controller.getState().update.status, "idle");
    assert.equal(loadUpdatePreferences(storage).channel, "preview");
  } finally {
    controller.dispose();
  }
});

test("bilingual EN/ZH labels and relative check formatting work cleanly", () => {
  const en = getUpdateUiLabels("en");
  const zh = getUpdateUiLabels("zh-Hans");

  assert.equal(en.aboutTab, "About");
  assert.equal(en.channelStable, "Stable");
  assert.equal(en.channelPreview, "Preview");
  assert.equal(en.promptReload, "Reload");
  assert.match(en.activeCallDeferralBanner, /disconnect your active voice call/i);

  assert.equal(zh.aboutTab, "关于");
  assert.equal(zh.channelStable, "稳定版");
  assert.equal(zh.channelPreview, "预览版");
  assert.equal(zh.promptReload, "重新加载");

  const base = Date.parse("2026-12-27T12:00:00Z");
  assert.equal(formatRelativeUpdateCheckTime("2026-12-27T11:59:30Z", "en", base), "just now");
  assert.equal(formatRelativeUpdateCheckTime("2026-12-27T11:55:00Z", "en", base), "5m ago");
  assert.equal(formatRelativeUpdateCheckTime("2026-12-27T11:55:00Z", "zh-Hans", base), "5 分钟前");
  assert.equal(formatRelativeUpdateCheckTime(null, "en", base), null);
});

test("zero-CDN, zero new runtime dependencies, and zero dangerouslySetInnerHTML invariants hold", () => {
  const pkg = JSON.parse(readFileSync(join(WEB_ROOT, "package.json"), "utf8")) as {
    dependencies: Record<string, string>;
  };
  assert.deepEqual(Object.keys(pkg.dependencies).sort(), ["livekit-client", "preact"]);

  const indexHtml = readFileSync(join(WEB_ROOT, "index.html"), "utf8");
  assert.equal(/https?:\/\//i.test(indexHtml), false, "index.html must contain zero external URLs");

  const pillSrc = readFileSync(join(WEB_ROOT, "src/app/UpdatePromptPill.tsx"), "utf8");
  assert.equal(/https?:\/\//i.test(pillSrc), false, "UpdatePromptPill.tsx must be zero-CDN");
  assert.equal(pillSrc.includes("dangerouslySetInnerHTML"), false);
  assert.ok(pillSrc.includes('data-glass-surface="static-chrome"'));
  assert.ok(pillSrc.includes('data-glass-role="popover"'));

  const prefsSrc = readFileSync(join(WEB_ROOT, "src/app/PreferencesModal.tsx"), "utf8");
  assert.equal(/https?:\/\//i.test(prefsSrc), false, "PreferencesModal.tsx must be zero-CDN");
  assert.equal(prefsSrc.includes("dangerouslySetInnerHTML"), false);

  const appSrc = readFileSync(join(WEB_ROOT, "src/app/App.tsx"), "utf8");
  assert.equal(/https?:\/\//i.test(appSrc), false, "App.tsx must be zero-CDN");
  assert.equal(appSrc.includes("dangerouslySetInnerHTML"), false);

  const cssSrc = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  assert.ok(cssSrc.includes(".update-prompt-pill"));
  assert.ok(cssSrc.includes(".update-channel-badge.stable"));
  assert.ok(cssSrc.includes(".update-channel-badge.preview"));
  assert.ok(cssSrc.includes(".update-deferral-banner"));
});

test("DEFAULT_AUTO_CHECK_INTERVAL_MS is 4h and getRuntimeWebVersion falls back safely without Vite defines", () => {
  assert.equal(DEFAULT_AUTO_CHECK_INTERVAL_MS, 14_400_000);

  const g = globalThis as Record<string, unknown>;
  const hadApp = "__MUMBO_APP_VERSION__" in g;
  const prevApp = g.__MUMBO_APP_VERSION__;
  const hadWeb = "__MUMBO_WEB_VERSION__" in g;
  const prevWeb = g.__MUMBO_WEB_VERSION__;

  try {
    delete g.__MUMBO_APP_VERSION__;
    delete g.__MUMBO_WEB_VERSION__;
    assert.equal(getRuntimeWebVersion(), "0.1.0");

    g.__MUMBO_APP_VERSION__ = "not-semver";
    g.__MUMBO_WEB_VERSION__ = "v0.9.0";
    assert.equal(getRuntimeWebVersion(), "0.1.0");

    g.__MUMBO_WEB_VERSION__ = "0.2.5";
    assert.equal(getRuntimeWebVersion(), "0.2.5");

    g.__MUMBO_APP_VERSION__ = "0.3.1";
    assert.equal(getRuntimeWebVersion(), "0.3.1");
  } finally {
    if (hadApp) g.__MUMBO_APP_VERSION__ = prevApp;
    else delete g.__MUMBO_APP_VERSION__;
    if (hadWeb) g.__MUMBO_WEB_VERSION__ = prevWeb;
    else delete g.__MUMBO_WEB_VERSION__;
  }
});

test("shouldShowUpdatePrompt, shouldRenderFloatingUpdatePrompt, and shouldRunAutoUpdateCheck enforce #994 policies", () => {
  // Mandatory updates cannot be suppressed by dismissedVersion.
  assert.equal(
    shouldShowUpdatePrompt({
      status: "available",
      latestVersion: "0.3.0",
      dismissedVersion: "0.3.0",
      updateRequired: true,
    }),
    true,
  );
  // Non-mandatory updates respect dismissedVersion.
  assert.equal(
    shouldShowUpdatePrompt({
      status: "available",
      latestVersion: "0.2.0",
      dismissedVersion: "0.2.0",
      updateRequired: false,
    }),
    false,
  );

  // Floating pill is silent during active voice calls for non-mandatory updates.
  assert.equal(
    shouldRenderFloatingUpdatePrompt(
      {
        status: "available",
        latestVersion: "0.2.0",
        dismissedVersion: null,
        updateRequired: false,
      },
      true,
    ),
    false,
  );
  assert.equal(
    shouldRenderFloatingUpdatePrompt(
      {
        status: "available",
        latestVersion: "0.2.0",
        dismissedVersion: null,
        updateRequired: false,
      },
      false,
    ),
    true,
  );
  // Mandatory update surfaces immediately even during active voice calls and even if dismissed.
  assert.equal(
    shouldRenderFloatingUpdatePrompt(
      {
        status: "available",
        latestVersion: "0.3.0",
        dismissedVersion: "0.3.0",
        updateRequired: true,
      },
      true,
    ),
    true,
  );

  const now = Date.parse("2026-12-30T12:00:00.000Z");
  // Opt-out never auto-checks.
  assert.equal(
    shouldRunAutoUpdateCheck(
      { autoCheckEnabled: false, lastCheckedAt: null, status: "idle" },
      now,
    ),
    false,
  );
  // In-flight checking never overlaps.
  assert.equal(
    shouldRunAutoUpdateCheck(
      { autoCheckEnabled: true, lastCheckedAt: null, status: "checking" },
      now,
    ),
    false,
  );
  // Missing/invalid lastCheckedAt is stale.
  assert.equal(
    shouldRunAutoUpdateCheck(
      { autoCheckEnabled: true, lastCheckedAt: null, status: "idle" },
      now,
    ),
    true,
  );
  assert.equal(
    shouldRunAutoUpdateCheck(
      { autoCheckEnabled: true, lastCheckedAt: "invalid-date", status: "up_to_date" },
      now,
    ),
    true,
  );
  // Fresh (< 4 h) skips; stale (>= 4 h) runs.
  assert.equal(
    shouldRunAutoUpdateCheck(
      {
        autoCheckEnabled: true,
        lastCheckedAt: "2026-12-30T08:00:01.000Z",
        status: "up_to_date",
      },
      now,
    ),
    false,
  );
  assert.equal(
    shouldRunAutoUpdateCheck(
      {
        autoCheckEnabled: true,
        lastCheckedAt: "2026-12-30T08:00:00.000Z",
        status: "up_to_date",
      },
      now,
    ),
    true,
  );
});
