/**
 * Zero-dependency update-manifest.json v1 checker, strict SemVer 2.0.0 comparator,
 * URL validator, error redactor, and preference persistence for Mumbo Web.
 *
 * Contract: protocol/update-manifest.schema.json & docs/adr/0007-in-app-client-updates.md
 * UI spec:  docs/ui-reference/in-app-updates/README.md
 *
 * Compatible with TypeScript `strict: true`, `verbatimModuleSyntax: true`,
 * and Node 22+ native type stripping.
 */

export const UPDATE_MANIFEST_SCHEMA_VERSION = 1;
export const MAX_UPDATE_ARTIFACT_BYTES = 1_073_741_824; // 1 GiB cap
export const MAX_UPDATE_ARTIFACTS = 32;
export const MAX_MIRROR_URLS = 16;
export const MAX_RELEASE_NOTES_LENGTH = 16_384;
export const MAX_MANIFEST_URL_LENGTH = 2_048;
export const MAX_MANIFEST_RESPONSE_BYTES = 1_048_576; // 1 MiB cap for JSON manifest
export const DEFAULT_UPDATE_FETCH_TIMEOUT_MS = 15_000;
export const DEFAULT_AUTO_CHECK_INTERVAL_MS = 14_400_000; // 4 h
export const DEFAULT_WEB_VERSION = "0.1.0";
export const UPDATE_PREFS_STORAGE_KEY = "mumbo.web.updatePrefs.v1";

export const DEFAULT_STABLE_MANIFEST_URL =
  "https://github.com/mumbo-org/mumbo/releases/latest/download/update-manifest.json";
export const DEFAULT_PREVIEW_MANIFEST_URL =
  "https://github.com/mumbo-org/mumbo/releases/download/preview/update-manifest.json";

export const ALLOWED_UPDATE_CHANNELS = ["stable", "preview"] as const;
export const ALLOWED_UPDATE_PLATFORMS = [
  "macos",
  "ios",
  "windows",
  "linux",
  "android",
  "web",
] as const;
export const ALLOWED_UPDATE_ARCHES = ["universal", "arm64", "x64", "noarch"] as const;
export const ALLOWED_UPDATE_FORMATS = [
  "dmg",
  "zip",
  "tar_gz",
  "apk",
  "app_store_link",
  "release_link",
  "web_bundle",
] as const;
export const ALLOWED_UPDATE_INSTALL_MODES = [
  "in_app_replace",
  "apk_package_installer",
  "external_release_link",
  "web_reload",
] as const;

export type UpdateChannel = (typeof ALLOWED_UPDATE_CHANNELS)[number];
export type UpdatePlatform = (typeof ALLOWED_UPDATE_PLATFORMS)[number];
export type UpdateArch = (typeof ALLOWED_UPDATE_ARCHES)[number];
export type UpdateFormat = (typeof ALLOWED_UPDATE_FORMATS)[number];
export type UpdateInstallMode = (typeof ALLOWED_UPDATE_INSTALL_MODES)[number];

export type WebUpdateStatus = "idle" | "checking" | "up_to_date" | "available" | "error";

export interface ParsedSemVer {
  major: number;
  minor: number;
  patch: number;
  prerelease: readonly string[];
  build: readonly string[];
  raw: string;
}

export interface UpdateArtifact {
  platform: UpdatePlatform;
  arch: UpdateArch;
  format: UpdateFormat;
  install_mode: UpdateInstallMode;
  url: string;
  mirror_urls?: string[];
  filename?: string;
  sha256?: string;
  size_bytes?: number;
  min_os_version?: string;
}

export interface UpdateManifest {
  schema_version: 1;
  channel: UpdateChannel;
  version: string;
  tag: string;
  generated_at: string;
  min_supported_version?: string;
  release_notes_url?: string;
  release_notes_markdown?: string;
  artifacts: UpdateArtifact[];
}

export interface WebUpdateCheckState {
  currentVersion: string;
  channel: UpdateChannel;
  autoCheckEnabled: boolean;
  customManifestUrl: string;
  status: WebUpdateStatus;
  latestVersion: string | null;
  latestChannel: UpdateChannel | null;
  releaseTag: string | null;
  releaseNotesUrl: string | null;
  releaseNotesMarkdown: string | null;
  minSupportedVersion: string | null;
  updateRequired: boolean;
  artifact: UpdateArtifact | null;
  dismissedVersion: string | null;
  lastCheckedAt: string | null;
  errorMessage: string | null;
}

export interface UpdatePreferences {
  channel: UpdateChannel;
  autoCheckEnabled: boolean;
  customManifestUrl: string;
  dismissedVersion: string | null;
  lastCheckedAt: string | null;
}

export interface UpdateStorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
}

export type ManifestValidationResult =
  | { ok: true; manifest: UpdateManifest }
  | { ok: false; path: string; message: string };

export type ManifestUrlValidationResult =
  | { ok: true; url: string; isRelative: boolean }
  | { ok: false; message: string };

export interface WebUpdateCheckOptions {
  currentVersion: string;
  channel: UpdateChannel;
  customManifestUrl?: string;
  fetchImpl?: typeof fetch;
  signal?: AbortSignal;
  now?: () => Date;
  timeoutMs?: number;
}

export type WebUpdateCheckResult =
  | {
      status: "available";
      manifest: UpdateManifest;
      artifact: UpdateArtifact;
      updateRequired: boolean;
      checkedAt: string;
      manifestUrl: string;
    }
  | {
      status: "up_to_date";
      manifest: UpdateManifest;
      checkedAt: string;
      manifestUrl: string;
    }
  | {
      status: "error";
      errorMessage: string;
      checkedAt: string;
      manifestUrl: string;
    };

export interface UpdateUiLabels {
  aboutTab: string;
  aboutSectionTitle: string;
  clientName: string;
  currentVersionLabel: string;
  licenseLabel: string;
  noticesLabel: string;
  noticesBody: string;
  updatesSectionTitle: string;
  statusLabel: string;
  statusIdle: string;
  statusChecking: string;
  statusUpToDate: string;
  statusAvailable: (version: string) => string;
  statusRequired: (version: string) => string;
  statusError: string;
  lastCheckedPrefix: (relative: string) => string;
  checkButton: string;
  checkingButton: string;
  reloadToUpdateButton: string;
  autoCheckLabel: string;
  channelLabel: string;
  channelStable: string;
  channelPreview: string;
  customUrlLabel: string;
  customUrlPlaceholder: string;
  customUrlHint: string;
  applyButton: string;
  resetButton: string;
  dismissedVersionLabel: string;
  clearButton: string;
  releaseNotesTitle: string;
  promptNewVersion: string;
  promptRequiredVersion: string;
  promptReload: string;
  promptDismiss: string;
  promptDismissAria: string;
  activeCallDeferralBanner: string;
  activeCallReloadConfirm: string;
  activeCallLater: string;
  activeCallNotice: string;
  justNow: string;
  minutesAgo: (n: number) => string;
  hoursAgo: (n: number) => string;
  daysAgo: (n: number) => string;
}

const ROOT_ALLOWED_KEYS = new Set([
  "schema_version",
  "channel",
  "version",
  "tag",
  "generated_at",
  "min_supported_version",
  "release_notes_url",
  "release_notes_markdown",
  "artifacts",
]);

const ARTIFACT_ALLOWED_KEYS = new Set([
  "platform",
  "arch",
  "format",
  "install_mode",
  "url",
  "mirror_urls",
  "filename",
  "sha256",
  "size_bytes",
  "min_os_version",
]);

const CHANNEL_SET = new Set<string>(ALLOWED_UPDATE_CHANNELS);
const PLATFORM_SET = new Set<string>(ALLOWED_UPDATE_PLATFORMS);
const ARCH_SET = new Set<string>(ALLOWED_UPDATE_ARCHES);
const FORMAT_SET = new Set<string>(ALLOWED_UPDATE_FORMATS);
const INSTALL_MODE_SET = new Set<string>(ALLOWED_UPDATE_INSTALL_MODES);

const SEMVER_RE =
  /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$/;
const NUMERIC_IDENT_RE = /^[0-9]+$/;
const RELEASE_TAG_RE = /^[^\s\x00-\x1f\x7f]+$/;
const STRICT_HTTPS_URL_RE =
  /^https:\/\/[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*(?::[0-9]{1,5})?(?:[/?#][^\s]*)?$/;
const CONTROL_CHAR_RE = /[\x00-\x1f\x7f]/;
const WHITESPACE_RE = /\s/;
const FILENAME_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const SHA256_LOWER_HEX_RE = /^[0-9a-f]{64}$/;
const RFC3339_RE =
  /^(\d{4})-(\d{2})-(\d{2})[Tt](\d{2}):(\d{2}):(\d{2})(?:\.\d+)?([Zz]|[+-](\d{2}):(\d{2}))$/;

const ERROR_MAX_LENGTH = 240;

function hasOwn(obj: Record<string, unknown>, key: string): boolean {
  return Object.prototype.hasOwnProperty.call(obj, key);
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isLeapYear(year: number): boolean {
  return (year % 4 === 0 && year % 100 !== 0) || year % 400 === 0;
}

function daysInMonth(year: number, month: number): number {
  switch (month) {
    case 2:
      return isLeapYear(year) ? 29 : 28;
    case 4:
    case 6:
    case 9:
    case 11:
      return 30;
    default:
      return 31;
  }
}

export function getRuntimeWebVersion(): string {
  const candidates: unknown[] = [
    (import.meta as { env?: Record<string, unknown> }).env?.VITE_MUMBO_VERSION,
    typeof __MUMBO_APP_VERSION__ === "string" ? __MUMBO_APP_VERSION__ : undefined,
    typeof __MUMBO_WEB_VERSION__ === "string" ? __MUMBO_WEB_VERSION__ : undefined,
  ];
  for (const candidate of candidates) {
    if (typeof candidate !== "string") continue;
    const trimmed = candidate.trim();
    if (trimmed.length > 0 && parseSemVer(trimmed)) {
      return trimmed;
    }
  }
  return DEFAULT_WEB_VERSION;
}

export function isValidUpdateChannel(value: unknown): value is UpdateChannel {
  return typeof value === "string" && CHANNEL_SET.has(value);
}

export function parseSemVer(raw: unknown): ParsedSemVer | null {
  if (typeof raw !== "string") return null;
  if (raw.length < 5 || raw.length > 64) return null;
  const match = SEMVER_RE.exec(raw);
  if (!match) return null;

  const major = Number(match[1]);
  const minor = Number(match[2]);
  const patch = Number(match[3]);
  if (!Number.isSafeInteger(major) || !Number.isSafeInteger(minor) || !Number.isSafeInteger(patch)) {
    return null;
  }

  const prerelease = match[4] ? match[4].split(".") : [];
  for (const ident of prerelease) {
    // SemVer 2.0.0 §9: numeric identifiers must not include leading zeroes.
    if (NUMERIC_IDENT_RE.test(ident) && ident.length > 1 && ident.startsWith("0")) {
      return null;
    }
  }

  const build = match[5] ? match[5].split(".") : [];
  return { major, minor, patch, prerelease, build, raw };
}

function compareNumericStrings(a: string, b: string): number {
  if (a.length !== b.length) return a.length < b.length ? -1 : 1;
  if (a === b) return 0;
  return a < b ? -1 : 1;
}

/**
 * Compares two strict SemVer 2.0.0 strings per §11 precedence rules.
 * Build metadata is ignored. Returns `-1 | 0 | 1`, or `null` if either input is invalid.
 */
export function compareSemVer(aRaw: string, bRaw: string): -1 | 0 | 1 | null {
  const a = parseSemVer(aRaw);
  const b = parseSemVer(bRaw);
  if (!a || !b) return null;

  if (a.major !== b.major) return a.major < b.major ? -1 : 1;
  if (a.minor !== b.minor) return a.minor < b.minor ? -1 : 1;
  if (a.patch !== b.patch) return a.patch < b.patch ? -1 : 1;

  const aPre = a.prerelease;
  const bPre = b.prerelease;
  if (aPre.length === 0 && bPre.length === 0) return 0;
  if (aPre.length === 0) return 1;
  if (bPre.length === 0) return -1;

  const len = Math.min(aPre.length, bPre.length);
  for (let i = 0; i < len; i += 1) {
    const ai = aPre[i];
    const bi = bPre[i];
    if (ai === bi) continue;

    const aNum = NUMERIC_IDENT_RE.test(ai);
    const bNum = NUMERIC_IDENT_RE.test(bi);
    if (aNum && bNum) {
      return compareNumericStrings(ai, bi) < 0 ? -1 : 1;
    }
    if (aNum !== bNum) {
      // Numeric identifiers always have lower precedence than non-numeric identifiers.
      return aNum ? -1 : 1;
    }
    return ai < bi ? -1 : 1;
  }

  if (aPre.length === bPre.length) return 0;
  return aPre.length < bPre.length ? -1 : 1;
}

export function isValidRfc3339DateTime(raw: unknown): raw is string {
  if (typeof raw !== "string") return false;
  const match = RFC3339_RE.exec(raw);
  if (!match) return false;

  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const hour = Number(match[4]);
  const minute = Number(match[5]);
  const second = Number(match[6]);

  if (month < 1 || month > 12) return false;
  if (day < 1 || day > daysInMonth(year, month)) return false;
  if (hour > 23 || minute > 59 || second > 60) return false;

  if (match[8] !== undefined && match[9] !== undefined) {
    const tzHour = Number(match[8]);
    const tzMinute = Number(match[9]);
    if (tzHour > 23 || tzMinute > 59) return false;
  }
  return true;
}

export function isValidStrictHttpsUrl(raw: unknown): raw is string {
  if (typeof raw !== "string") return false;
  if (raw.length < 10 || raw.length > MAX_MANIFEST_URL_LENGTH) return false;
  if (CONTROL_CHAR_RE.test(raw) || WHITESPACE_RE.test(raw)) return false;
  if (!STRICT_HTTPS_URL_RE.test(raw)) return false;

  try {
    const parsed = new URL(raw);
    if (parsed.protocol !== "https:") return false;
    if (parsed.username !== "" || parsed.password !== "") return false;
    if (parsed.port !== "") {
      const portNum = Number(parsed.port);
      if (!Number.isInteger(portNum) || portNum < 1 || portNum > 65_535) return false;
    }
    return true;
  } catch {
    return false;
  }
}

export function isValidArtifactFilename(raw: unknown): raw is string {
  if (typeof raw !== "string") return false;
  if (raw.length < 1 || raw.length > 128) return false;
  if (raw.includes("..")) return false;
  return FILENAME_RE.test(raw);
}

export function isValidSha256Hex(raw: unknown): raw is string {
  return typeof raw === "string" && SHA256_LOWER_HEX_RE.test(raw);
}

/**
 * Validates an optional custom manifest URL override.
 * - Empty/whitespace clears the override (default channel feed will be used).
 * - Accepts strict lowercase `https://` URLs with no embedded userinfo or whitespace.
 * - Accepts safe same-origin relative paths (`./update-manifest.json`, `/update-manifest.json`).
 * - Rejects remote `http://`, protocol-relative `//`, `javascript:`, `data:`, and traversal paths.
 */
export function validateCustomManifestUrl(raw: string): ManifestUrlValidationResult {
  if (typeof raw !== "string") {
    return { ok: false, message: "Manifest URL must be a string." };
  }
  const trimmed = raw.trim();
  if (trimmed.length === 0) {
    return { ok: true, url: "", isRelative: false };
  }
  if (trimmed.length > MAX_MANIFEST_URL_LENGTH) {
    return { ok: false, message: "Manifest URL exceeds maximum length." };
  }
  if (CONTROL_CHAR_RE.test(trimmed) || WHITESPACE_RE.test(trimmed)) {
    return { ok: false, message: "Manifest URL must not contain whitespace or control characters." };
  }

  if (trimmed.startsWith("./") || (trimmed.startsWith("/") && !trimmed.startsWith("//"))) {
    if (trimmed.includes("\\") || trimmed.includes("@")) {
      return { ok: false, message: "Relative manifest path contains invalid characters." };
    }
    const pathOnly = trimmed.split(/[?#]/, 1)[0] ?? "";
    if (/(^|\/)\.\.(\/|$)/.test(pathOnly)) {
      return { ok: false, message: "Relative manifest path must not contain '..' segments." };
    }
    try {
      const probe = new URL(trimmed, "https://same-origin.invalid");
      if (
        probe.origin !== "https://same-origin.invalid" ||
        probe.username !== "" ||
        probe.password !== ""
      ) {
        return { ok: false, message: "Relative manifest path must stay on the same origin." };
      }
      return { ok: true, url: trimmed, isRelative: true };
    } catch {
      return { ok: false, message: "Relative manifest path is malformed." };
    }
  }

  if (!isValidStrictHttpsUrl(trimmed)) {
    return {
      ok: false,
      message: "Manifest URL must use lowercase https:// without userinfo, or a same-origin relative path.",
    };
  }
  return { ok: true, url: trimmed, isRelative: false };
}

export function resolveManifestUrl(
  channel: UpdateChannel,
  customManifestUrl = "",
): ManifestUrlValidationResult {
  const custom = validateCustomManifestUrl(customManifestUrl);
  if (!custom.ok) return custom;
  if (custom.url.length > 0) return custom;
  return {
    ok: true,
    url: channel === "preview" ? DEFAULT_PREVIEW_MANIFEST_URL : DEFAULT_STABLE_MANIFEST_URL,
    isRelative: false,
  };
}

/**
 * Strips query parameters, fragments, userinfo, and Bearer tokens from error strings
 * so tokens or private mirror paths never leak into UI copy.
 */
export function redactUpdateErrorMessage(raw: string): string {
  const redacted = raw
    .replace(/\b(Bearer)\s+[A-Za-z0-9._~+/=-]+/gi, "$1 [redacted]")
    .replace(/(https?:\/\/)[^/\s@]+@/gi, "$1[redacted]@")
    .replace(/(https?:\/\/[^\s?#"'<>]+)[?#][^\s"'<>]*/gi, "$1")
    .replace(/(\/[A-Za-z0-9._~/%-]*)[?#][^\s"'<>]*/g, "$1")
    .replace(/[\r\n\t]+/g, " ")
    .replace(/\s{2,}/g, " ")
    .trim();

  if (redacted.length === 0) return "Unable to check for updates.";
  return redacted.length > ERROR_MAX_LENGTH
    ? `${redacted.slice(0, ERROR_MAX_LENGTH - 1)}…`
    : redacted;
}

export function validateUpdateManifest(input: unknown): ManifestValidationResult {
  if (!isPlainObject(input)) {
    return { ok: false, path: "/", message: "Manifest root must be a JSON object." };
  }

  for (const key of Object.keys(input)) {
    if (!ROOT_ALLOWED_KEYS.has(key)) {
      return { ok: false, path: "/", message: `Unexpected root property "${key}".` };
    }
  }

  if (!hasOwn(input, "schema_version") || input.schema_version !== UPDATE_MANIFEST_SCHEMA_VERSION) {
    return { ok: false, path: "/schema_version", message: "schema_version must be integer 1." };
  }

  if (!hasOwn(input, "channel") || !isValidUpdateChannel(input.channel)) {
    return { ok: false, path: "/channel", message: "channel must be 'stable' or 'preview'." };
  }

  if (!hasOwn(input, "version") || !parseSemVer(input.version)) {
    return { ok: false, path: "/version", message: "version must be strict SemVer 2.0.0 without leading 'v'." };
  }

  if (
    !hasOwn(input, "tag") ||
    typeof input.tag !== "string" ||
    input.tag.length < 1 ||
    input.tag.length > 64 ||
    !RELEASE_TAG_RE.test(input.tag)
  ) {
    return { ok: false, path: "/tag", message: "tag must be a non-empty slug without whitespace or control characters." };
  }

  if (!hasOwn(input, "generated_at") || !isValidRfc3339DateTime(input.generated_at)) {
    return { ok: false, path: "/generated_at", message: "generated_at must be a valid RFC 3339 timestamp." };
  }

  if (hasOwn(input, "min_supported_version") && !parseSemVer(input.min_supported_version)) {
    return {
      ok: false,
      path: "/min_supported_version",
      message: "min_supported_version must be strict SemVer 2.0.0 without leading 'v'.",
    };
  }

  if (hasOwn(input, "release_notes_url") && !isValidStrictHttpsUrl(input.release_notes_url)) {
    return {
      ok: false,
      path: "/release_notes_url",
      message: "release_notes_url must use strict https:// without userinfo.",
    };
  }

  if (
    hasOwn(input, "release_notes_markdown") &&
    (typeof input.release_notes_markdown !== "string" ||
      input.release_notes_markdown.length > MAX_RELEASE_NOTES_LENGTH)
  ) {
    return {
      ok: false,
      path: "/release_notes_markdown",
      message: `release_notes_markdown must be a string up to ${MAX_RELEASE_NOTES_LENGTH} characters.`,
    };
  }

  if (!hasOwn(input, "artifacts") || !Array.isArray(input.artifacts)) {
    return { ok: false, path: "/artifacts", message: "artifacts must be an array." };
  }
  if (input.artifacts.length < 1 || input.artifacts.length > MAX_UPDATE_ARTIFACTS) {
    return {
      ok: false,
      path: "/artifacts",
      message: `artifacts must contain between 1 and ${MAX_UPDATE_ARTIFACTS} entries.`,
    };
  }

  const seenTuples = new Set<string>();
  const validatedArtifacts: UpdateArtifact[] = [];

  for (let i = 0; i < input.artifacts.length; i += 1) {
    const rawEntry = input.artifacts[i];
    const basePath = `/artifacts/${i}`;
    if (!isPlainObject(rawEntry)) {
      return { ok: false, path: basePath, message: "Artifact entry must be an object." };
    }

    for (const key of Object.keys(rawEntry)) {
      if (!ARTIFACT_ALLOWED_KEYS.has(key)) {
        return { ok: false, path: basePath, message: `Unexpected artifact property "${key}".` };
      }
    }

    if (!hasOwn(rawEntry, "platform") || typeof rawEntry.platform !== "string" || !PLATFORM_SET.has(rawEntry.platform)) {
      return { ok: false, path: `${basePath}/platform`, message: "Invalid artifact platform." };
    }
    if (!hasOwn(rawEntry, "arch") || typeof rawEntry.arch !== "string" || !ARCH_SET.has(rawEntry.arch)) {
      return { ok: false, path: `${basePath}/arch`, message: "Invalid artifact arch." };
    }
    if (!hasOwn(rawEntry, "format") || typeof rawEntry.format !== "string" || !FORMAT_SET.has(rawEntry.format)) {
      return { ok: false, path: `${basePath}/format`, message: "Invalid artifact format." };
    }
    if (
      !hasOwn(rawEntry, "install_mode") ||
      typeof rawEntry.install_mode !== "string" ||
      !INSTALL_MODE_SET.has(rawEntry.install_mode)
    ) {
      return { ok: false, path: `${basePath}/install_mode`, message: "Invalid artifact install_mode." };
    }
    if (!hasOwn(rawEntry, "url") || !isValidStrictHttpsUrl(rawEntry.url)) {
      return { ok: false, path: `${basePath}/url`, message: "Artifact url must use strict https:// without userinfo." };
    }

    const tupleKey = `${rawEntry.platform}|${rawEntry.arch}|${rawEntry.format}`;
    if (seenTuples.has(tupleKey)) {
      return { ok: false, path: basePath, message: `Duplicate artifact tuple (${rawEntry.platform}, ${rawEntry.arch}, ${rawEntry.format}).` };
    }
    seenTuples.add(tupleKey);

    let mirrorUrls: string[] | undefined;
    if (hasOwn(rawEntry, "mirror_urls")) {
      if (!Array.isArray(rawEntry.mirror_urls) || rawEntry.mirror_urls.length > MAX_MIRROR_URLS) {
        return {
          ok: false,
          path: `${basePath}/mirror_urls`,
          message: `mirror_urls must be an array with at most ${MAX_MIRROR_URLS} entries.`,
        };
      }
      const seenMirrors = new Set<string>();
      mirrorUrls = [];
      for (let m = 0; m < rawEntry.mirror_urls.length; m += 1) {
        const candidate = rawEntry.mirror_urls[m];
        if (!isValidStrictHttpsUrl(candidate)) {
          return {
            ok: false,
            path: `${basePath}/mirror_urls/${m}`,
            message: "Mirror URL must use strict https:// without userinfo.",
          };
        }
        if (seenMirrors.has(candidate)) {
          return {
            ok: false,
            path: `${basePath}/mirror_urls`,
            message: "mirror_urls entries must be unique.",
          };
        }
        seenMirrors.add(candidate);
        mirrorUrls.push(candidate);
      }
    }

    let minOsVersion: string | undefined;
    if (hasOwn(rawEntry, "min_os_version")) {
      if (
        typeof rawEntry.min_os_version !== "string" ||
        rawEntry.min_os_version.length < 1 ||
        rawEntry.min_os_version.length > 32
      ) {
        return {
          ok: false,
          path: `${basePath}/min_os_version`,
          message: "min_os_version must be a string between 1 and 32 characters.",
        };
      }
      minOsVersion = rawEntry.min_os_version;
    }

    const installMode = rawEntry.install_mode as UpdateInstallMode;
    const entry: UpdateArtifact = {
      platform: rawEntry.platform as UpdatePlatform,
      arch: rawEntry.arch as UpdateArch,
      format: rawEntry.format as UpdateFormat,
      install_mode: installMode,
      url: rawEntry.url,
    };
    if (mirrorUrls !== undefined) entry.mirror_urls = mirrorUrls;
    if (minOsVersion !== undefined) entry.min_os_version = minOsVersion;

    if (installMode === "external_release_link") {
      if (hasOwn(rawEntry, "filename")) {
        return { ok: false, path: `${basePath}/filename`, message: "external_release_link must omit filename." };
      }
      if (hasOwn(rawEntry, "sha256")) {
        return { ok: false, path: `${basePath}/sha256`, message: "external_release_link must omit sha256." };
      }
      if (hasOwn(rawEntry, "size_bytes")) {
        return { ok: false, path: `${basePath}/size_bytes`, message: "external_release_link must omit size_bytes." };
      }
    } else {
      if (!hasOwn(rawEntry, "filename") || !isValidArtifactFilename(rawEntry.filename)) {
        return {
          ok: false,
          path: `${basePath}/filename`,
          message: "Downloadable artifact requires a safe basename filename.",
        };
      }
      if (!hasOwn(rawEntry, "sha256") || !isValidSha256Hex(rawEntry.sha256)) {
        return {
          ok: false,
          path: `${basePath}/sha256`,
          message: "Downloadable artifact requires a 64-character lowercase hex sha256.",
        };
      }
      if (
        !hasOwn(rawEntry, "size_bytes") ||
        typeof rawEntry.size_bytes !== "number" ||
        !Number.isInteger(rawEntry.size_bytes) ||
        rawEntry.size_bytes < 1 ||
        rawEntry.size_bytes > MAX_UPDATE_ARTIFACT_BYTES
      ) {
        return {
          ok: false,
          path: `${basePath}/size_bytes`,
          message: `Downloadable artifact size_bytes must be an integer between 1 and ${MAX_UPDATE_ARTIFACT_BYTES}.`,
        };
      }
      entry.filename = rawEntry.filename;
      entry.sha256 = rawEntry.sha256;
      entry.size_bytes = rawEntry.size_bytes;
    }

    validatedArtifacts.push(entry);
  }

  const manifest: UpdateManifest = {
    schema_version: 1,
    channel: input.channel,
    version: input.version as string,
    tag: input.tag,
    generated_at: input.generated_at,
    artifacts: validatedArtifacts,
  };
  if (hasOwn(input, "min_supported_version")) {
    manifest.min_supported_version = input.min_supported_version as string;
  }
  if (hasOwn(input, "release_notes_url")) {
    manifest.release_notes_url = input.release_notes_url as string;
  }
  if (hasOwn(input, "release_notes_markdown")) {
    manifest.release_notes_markdown = input.release_notes_markdown as string;
  }

  return { ok: true, manifest };
}

export function selectWebUpdateArtifact(manifest: UpdateManifest): UpdateArtifact | null {
  const candidates = manifest.artifacts.filter(
    (entry) =>
      entry.platform === "web" &&
      entry.format === "web_bundle" &&
      entry.install_mode === "web_reload",
  );
  if (candidates.length === 0) return null;
  return candidates.find((entry) => entry.arch === "noarch") ?? candidates[0];
}

export function shouldShowUpdatePrompt(
  state: Pick<WebUpdateCheckState, "status" | "latestVersion" | "dismissedVersion" | "updateRequired">,
): boolean {
  if (state.status !== "available" || !state.latestVersion) return false;
  if (state.updateRequired) return true;
  if (state.dismissedVersion && state.dismissedVersion === state.latestVersion) {
    return false;
  }
  return true;
}

/**
 * Pure policy deciding whether the floating `UpdatePromptPill` should surface.
 * Non-mandatory updates stay silent during active voice calls; mandatory updates
 * (`updateRequired === true`) surface immediately even during active calls.
 */
export function shouldRenderFloatingUpdatePrompt(
  state: Pick<WebUpdateCheckState, "status" | "latestVersion" | "dismissedVersion" | "updateRequired">,
  inVoice: boolean,
): boolean {
  if (!shouldShowUpdatePrompt(state)) return false;
  if (inVoice && !state.updateRequired) return false;
  return true;
}

/**
 * Pure staleness gate for periodic (`4 h`) and `visibilitychange` resume OTA checks.
 */
export function shouldRunAutoUpdateCheck(
  state: Pick<WebUpdateCheckState, "autoCheckEnabled" | "lastCheckedAt" | "status">,
  nowMs: number,
  intervalMs: number = DEFAULT_AUTO_CHECK_INTERVAL_MS,
): boolean {
  if (!state.autoCheckEnabled) return false;
  if (state.status === "checking") return false;
  if (!Number.isFinite(nowMs)) return false;
  const safeInterval =
    typeof intervalMs === "number" && Number.isFinite(intervalMs) && intervalMs > 0
      ? intervalMs
      : DEFAULT_AUTO_CHECK_INTERVAL_MS;
  if (!state.lastCheckedAt) return true;
  const lastCheckedMs = Date.parse(state.lastCheckedAt);
  if (!Number.isFinite(lastCheckedMs)) return true;
  return nowMs - lastCheckedMs >= safeInterval;
}

export const DEFAULT_UPDATE_PREFERENCES: Readonly<UpdatePreferences> = Object.freeze({
  channel: "stable",
  autoCheckEnabled: true,
  customManifestUrl: "",
  dismissedVersion: null,
  lastCheckedAt: null,
});

function resolveDefaultStorage(): UpdateStorageLike | null {
  try {
    const ls = (globalThis as { localStorage?: UpdateStorageLike }).localStorage;
    if (ls && typeof ls.getItem === "function" && typeof ls.setItem === "function") {
      return ls;
    }
  } catch {
    // Ignore storage access errors in restricted environments.
  }
  return null;
}

export function loadUpdatePreferences(
  storage: UpdateStorageLike | null = resolveDefaultStorage(),
): UpdatePreferences {
  if (!storage) return { ...DEFAULT_UPDATE_PREFERENCES };
  let raw: string | null = null;
  try {
    raw = storage.getItem(UPDATE_PREFS_STORAGE_KEY);
  } catch {
    return { ...DEFAULT_UPDATE_PREFERENCES };
  }
  if (!raw) return { ...DEFAULT_UPDATE_PREFERENCES };

  try {
    const parsed = JSON.parse(raw) as Partial<UpdatePreferences>;
    const channel: UpdateChannel = isValidUpdateChannel(parsed.channel)
      ? parsed.channel
      : "stable";
    const autoCheckEnabled =
      typeof parsed.autoCheckEnabled === "boolean" ? parsed.autoCheckEnabled : true;
    const customCandidate =
      typeof parsed.customManifestUrl === "string" ? parsed.customManifestUrl : "";
    const urlCheck = validateCustomManifestUrl(customCandidate);
    const customManifestUrl = urlCheck.ok ? urlCheck.url : "";
    const dismissedVersion =
      typeof parsed.dismissedVersion === "string" && parseSemVer(parsed.dismissedVersion)
        ? parsed.dismissedVersion
        : null;
    const lastCheckedAt =
      typeof parsed.lastCheckedAt === "string" && isValidRfc3339DateTime(parsed.lastCheckedAt)
        ? parsed.lastCheckedAt
        : null;

    return {
      channel,
      autoCheckEnabled,
      customManifestUrl,
      dismissedVersion,
      lastCheckedAt,
    };
  } catch {
    return { ...DEFAULT_UPDATE_PREFERENCES };
  }
}

export function saveUpdatePreferences(
  prefs: UpdatePreferences,
  storage: UpdateStorageLike | null = resolveDefaultStorage(),
): void {
  if (!storage) return;
  try {
    const urlCheck = validateCustomManifestUrl(prefs.customManifestUrl);
    const normalized: UpdatePreferences = {
      channel: isValidUpdateChannel(prefs.channel) ? prefs.channel : "stable",
      autoCheckEnabled: Boolean(prefs.autoCheckEnabled),
      customManifestUrl: urlCheck.ok ? urlCheck.url : "",
      dismissedVersion:
        prefs.dismissedVersion && parseSemVer(prefs.dismissedVersion)
          ? prefs.dismissedVersion
          : null,
      lastCheckedAt:
        prefs.lastCheckedAt && isValidRfc3339DateTime(prefs.lastCheckedAt)
          ? prefs.lastCheckedAt
          : null,
    };
    storage.setItem(UPDATE_PREFS_STORAGE_KEY, JSON.stringify(normalized));
  } catch {
    // Ignore quota / restricted storage errors.
  }
}

export function createInitialWebUpdateState(
  currentVersion: string = DEFAULT_WEB_VERSION,
  prefs: UpdatePreferences = DEFAULT_UPDATE_PREFERENCES,
): WebUpdateCheckState {
  const safeVersion = parseSemVer(currentVersion) ? currentVersion : DEFAULT_WEB_VERSION;
  return {
    currentVersion: safeVersion,
    channel: isValidUpdateChannel(prefs.channel) ? prefs.channel : "stable",
    autoCheckEnabled: Boolean(prefs.autoCheckEnabled),
    customManifestUrl: prefs.customManifestUrl,
    status: "idle",
    latestVersion: null,
    latestChannel: null,
    releaseTag: null,
    releaseNotesUrl: null,
    releaseNotesMarkdown: null,
    minSupportedVersion: null,
    updateRequired: false,
    artifact: null,
    dismissedVersion: prefs.dismissedVersion,
    lastCheckedAt: prefs.lastCheckedAt,
    errorMessage: null,
  };
}

function createCombinedAbortController(
  signal: AbortSignal | undefined,
  timeoutMs: number,
): { controller: AbortController; cleanup: () => void } {
  const controller = new AbortController();
  const onParentAbort = () => controller.abort(signal?.reason);
  if (signal) {
    if (signal.aborted) {
      controller.abort(signal.reason);
    } else {
      signal.addEventListener("abort", onParentAbort, { once: true });
    }
  }
  const timer = setTimeout(() => {
    controller.abort(new Error("Update check timed out."));
  }, timeoutMs);

  return {
    controller,
    cleanup: () => {
      clearTimeout(timer);
      signal?.removeEventListener("abort", onParentAbort);
    },
  };
}

async function readBoundedResponseText(response: Response, maxBytes: number): Promise<string> {
  const contentLengthHeader = response.headers?.get?.("content-length");
  if (contentLengthHeader) {
    const declared = Number(contentLengthHeader);
    if (Number.isFinite(declared) && declared > maxBytes) {
      throw new Error(`Manifest exceeds ${maxBytes} byte limit.`);
    }
  }

  const text = await response.text();
  const byteLength = new TextEncoder().encode(text).length;
  if (byteLength > maxBytes) {
    throw new Error(`Manifest exceeds ${maxBytes} byte limit.`);
  }
  return text;
}

export async function checkForWebUpdate(
  options: WebUpdateCheckOptions,
): Promise<WebUpdateCheckResult> {
  const nowDate = options.now ? options.now() : new Date();
  const checkedAt = nowDate.toISOString();

  if (!parseSemVer(options.currentVersion)) {
    return {
      status: "error",
      errorMessage: "Current Web version is not valid SemVer 2.0.0.",
      checkedAt,
      manifestUrl: "",
    };
  }
  if (!isValidUpdateChannel(options.channel)) {
    return {
      status: "error",
      errorMessage: "Update channel must be 'stable' or 'preview'.",
      checkedAt,
      manifestUrl: "",
    };
  }

  const resolvedUrl = resolveManifestUrl(options.channel, options.customManifestUrl ?? "");
  if (!resolvedUrl.ok) {
    return {
      status: "error",
      errorMessage: redactUpdateErrorMessage(resolvedUrl.message),
      checkedAt,
      manifestUrl: "",
    };
  }

  const fetchImpl = options.fetchImpl ?? globalThis.fetch;
  if (typeof fetchImpl !== "function") {
    return {
      status: "error",
      errorMessage: "Fetch API is unavailable in this environment.",
      checkedAt,
      manifestUrl: resolvedUrl.url,
    };
  }

  const timeoutMs =
    typeof options.timeoutMs === "number" && Number.isFinite(options.timeoutMs) && options.timeoutMs > 0
      ? options.timeoutMs
      : DEFAULT_UPDATE_FETCH_TIMEOUT_MS;
  const { controller, cleanup } = createCombinedAbortController(options.signal, timeoutMs);

  try {
    const response = await fetchImpl(resolvedUrl.url, {
      method: "GET",
      headers: { Accept: "application/json" },
      cache: "no-store",
      credentials: "omit",
      redirect: "follow",
      signal: controller.signal,
    });

    if (response.url && response.url.length > 0) {
      if (!resolvedUrl.isRelative && !isValidStrictHttpsUrl(response.url)) {
        return {
          status: "error",
          errorMessage: "Update manifest redirect violated HTTPS-only policy.",
          checkedAt,
          manifestUrl: resolvedUrl.url,
        };
      }
      if (resolvedUrl.isRelative) {
        try {
          const redirected = new URL(response.url);
          if (redirected.username !== "" || redirected.password !== "") {
            return {
              status: "error",
              errorMessage: "Update manifest redirect must not contain userinfo.",
              checkedAt,
              manifestUrl: resolvedUrl.url,
            };
          }
        } catch {
          return {
            status: "error",
            errorMessage: "Update manifest redirect URL is invalid.",
            checkedAt,
            manifestUrl: resolvedUrl.url,
          };
        }
      }
    }

    if (!response.ok) {
      return {
        status: "error",
        errorMessage: redactUpdateErrorMessage(`Update feed returned HTTP ${response.status}.`),
        checkedAt,
        manifestUrl: resolvedUrl.url,
      };
    }

    const bodyText = await readBoundedResponseText(response, MAX_MANIFEST_RESPONSE_BYTES);
    let parsedJson: unknown;
    try {
      parsedJson = JSON.parse(bodyText);
    } catch {
      return {
        status: "error",
        errorMessage: "Update manifest is not valid JSON.",
        checkedAt,
        manifestUrl: resolvedUrl.url,
      };
    }

    const validation = validateUpdateManifest(parsedJson);
    if (!validation.ok) {
      return {
        status: "error",
        errorMessage: redactUpdateErrorMessage(`Invalid manifest at ${validation.path}: ${validation.message}`),
        checkedAt,
        manifestUrl: resolvedUrl.url,
      };
    }

    const manifest = validation.manifest;
    const webArtifact = selectWebUpdateArtifact(manifest);
    if (!webArtifact) {
      return {
        status: "error",
        errorMessage: "Update manifest does not contain a web_bundle/web_reload artifact.",
        checkedAt,
        manifestUrl: resolvedUrl.url,
      };
    }

    const cmp = compareSemVer(manifest.version, options.currentVersion);
    if (cmp === null) {
      return {
        status: "error",
        errorMessage: "Unable to compare manifest version with current version.",
        checkedAt,
        manifestUrl: resolvedUrl.url,
      };
    }

    const minSupportedCmp = manifest.min_supported_version
      ? compareSemVer(options.currentVersion, manifest.min_supported_version)
      : null;
    const updateRequired = minSupportedCmp !== null && minSupportedCmp < 0;

    if (cmp > 0) {
      return {
        status: "available",
        manifest,
        artifact: webArtifact,
        updateRequired,
        checkedAt,
        manifestUrl: resolvedUrl.url,
      };
    }

    return {
      status: "up_to_date",
      manifest,
      checkedAt,
      manifestUrl: resolvedUrl.url,
    };
  } catch (err) {
    const rawMessage = err instanceof Error ? err.message : String(err);
    return {
      status: "error",
      errorMessage: redactUpdateErrorMessage(rawMessage),
      checkedAt,
      manifestUrl: resolvedUrl.url,
    };
  } finally {
    cleanup();
  }
}

export function formatRelativeUpdateCheckTime(
  isoTimestamp: string | null,
  locale: string = "en",
  nowMs: number = Date.now(),
): string | null {
  if (!isoTimestamp) return null;
  const parsedMs = Date.parse(isoTimestamp);
  if (!Number.isFinite(parsedMs)) return null;
  const labels = getUpdateUiLabels(locale);
  const diffSec = Math.max(0, Math.floor((nowMs - parsedMs) / 1000));
  if (diffSec < 60) return labels.justNow;
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return labels.minutesAgo(diffMin);
  const diffHours = Math.floor(diffMin / 60);
  if (diffHours < 24) return labels.hoursAgo(diffHours);
  const diffDays = Math.floor(diffHours / 24);
  return labels.daysAgo(diffDays);
}

export function getUpdateUiLabels(locale: string = "en"): UpdateUiLabels {
  const isZh = locale.trim().toLowerCase().startsWith("zh");
  if (isZh) {
    return {
      aboutTab: "关于",
      aboutSectionTitle: "关于 Mumbo Web",
      clientName: "Mumbo Web",
      currentVersionLabel: "当前版本",
      licenseLabel: "许可证",
      noticesLabel: "说明",
      noticesBody: "零 CDN、零外部脚本的原生 Web 客户端，通过 HTTPS 更新清单与 SemVer 2.0.0 检测新版本。",
      updatesSectionTitle: "更新",
      statusLabel: "状态",
      statusIdle: "尚未检查",
      statusChecking: "正在检查更新…",
      statusUpToDate: "已是最新版本",
      statusAvailable: (version) => `发现新版本 ${version}`,
      statusRequired: (version) => `需要更新至 ${version}`,
      statusError: "检查更新失败",
      lastCheckedPrefix: (relative) => `上次检查：${relative}`,
      checkButton: "检查更新…",
      checkingButton: "正在检查…",
      reloadToUpdateButton: "重新加载以更新",
      autoCheckLabel: "自动检查更新",
      channelLabel: "更新通道",
      channelStable: "稳定版",
      channelPreview: "预览版",
      customUrlLabel: "自定义清单 URL（可选 HTTPS）",
      customUrlPlaceholder: "./update-manifest.json",
      customUrlHint: "留空使用默认通道。仅接受小写 https://（无 userinfo）或同源相对路径。",
      applyButton: "应用",
      resetButton: "重置",
      dismissedVersionLabel: "已忽略版本",
      clearButton: "清除",
      releaseNotesTitle: "更新说明",
      promptNewVersion: "发现新版本",
      promptRequiredVersion: "需要更新",
      promptReload: "重新加载",
      promptDismiss: "忽略",
      promptDismissAria: "忽略更新提示",
      activeCallDeferralBanner: "重新加载将断开当前语音频道通话。",
      activeCallReloadConfirm: "重新加载并离开通话",
      activeCallLater: "稍后",
      activeCallNotice: "通话进行中 — 更新不会自动重新加载。",
      justNow: "刚刚",
      minutesAgo: (n) => `${n} 分钟前`,
      hoursAgo: (n) => `${n} 小时前`,
      daysAgo: (n) => `${n} 天前`,
    };
  }
  return {
    aboutTab: "About",
    aboutSectionTitle: "About Mumbo Web",
    clientName: "Mumbo Web",
    currentVersionLabel: "Client Version",
    licenseLabel: "License",
    noticesLabel: "Notices",
    noticesBody:
      "Zero-CDN Web client built with Preact and LiveKit. Update checks use HTTPS-only manifests and strict SemVer 2.0.0 comparison.",
    updatesSectionTitle: "Updates",
    statusLabel: "Status",
    statusIdle: "Not checked yet",
    statusChecking: "Checking for updates…",
    statusUpToDate: "Up to date",
    statusAvailable: (version) => `Update available: ${version}`,
    statusRequired: (version) => `Update required: ${version}`,
    statusError: "Update check failed",
    lastCheckedPrefix: (relative) => `Last checked: ${relative}`,
    checkButton: "Check for Updates…",
    checkingButton: "Checking…",
    reloadToUpdateButton: "Reload to Update",
    autoCheckLabel: "Automatically check for updates",
    channelLabel: "Update Channel",
    channelStable: "Stable",
    channelPreview: "Preview",
    customUrlLabel: "Custom Manifest URL (Optional HTTPS)",
    customUrlPlaceholder: "./update-manifest.json",
    customUrlHint:
      "Leave empty for default channel feed. Accepts lowercase https:// (no userinfo) or a same-origin relative path.",
    applyButton: "Apply",
    resetButton: "Reset",
    dismissedVersionLabel: "Dismissed version",
    clearButton: "Clear",
    releaseNotesTitle: "Release Notes",
    promptNewVersion: "New version available",
    promptRequiredVersion: "Update required",
    promptReload: "Reload",
    promptDismiss: "Dismiss",
    promptDismissAria: "Dismiss update notification",
    activeCallDeferralBanner: "Reloading will disconnect your active voice call.",
    activeCallReloadConfirm: "Reload & Leave Call",
    activeCallLater: "Later",
    activeCallNotice: "Voice call in progress — update will not reload automatically.",
    justNow: "just now",
    minutesAgo: (n) => `${n}m ago`,
    hoursAgo: (n) => `${n}h ago`,
    daysAgo: (n) => `${n}d ago`,
  };
}
