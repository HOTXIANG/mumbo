/**
 * Zero-CDN, zero-WebGL, pure TypeScript Liquid Glass capability detector,
 * deterministic inline SVG `<filter>` ID generator, and procedural
 * `feDisplacementMap` refraction config builder for Mumbo Web.
 *
 * Strictly enforces the Cross-Platform Scroll-Performance Red Line (#670 / #676):
 * - Static floating chrome (`placement: "static-chrome"`) may use layered
 *   inline SVG `feDisplacementMap` + CSS `backdrop-filter` on capable desktop
 *   Chromium engines, degrading cleanly to CSS `backdrop-filter` or solid
 *   surfaces elsewhere.
 * - Scrolling rows (`placement: "scrolling-row"`) ALWAYS resolve to `"none"`
 *   (zero `backdrop-filter`, zero SVG `url(#...)` refraction).
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping (no enums or parameter properties).
 */

export type LiquidGlassCapability = "svg-refraction" | "backdrop-blur" | "solid-fallback";

export type LiquidGlassSurfaceRole =
  | "toolbar"
  | "composer"
  | "modal"
  | "popover"
  | "scroll-edge"
  | "floating-gallery-badge";

export type LiquidGlassPlacement = "static-chrome" | "scrolling-row";

export type LiquidGlassFilterEffect = LiquidGlassCapability | "none";

export interface LiquidGlassEnvironment {
  userAgent?: string;
  maxTouchPoints?: number;
  prefersReducedMotion?: boolean;
  prefersReducedTransparency?: boolean;
  supportsBackdropFilter?: boolean;
  supportsSvgBackdropFilter?: boolean;
}

export interface LiquidGlassRolePreset {
  readonly role: LiquidGlassSurfaceRole;
  readonly filterId: string;
  readonly scale: number;
  readonly baseFrequency: string;
  readonly numOctaves: number;
  readonly blurStdDeviation: number;
  readonly specularSlope: number;
  readonly specularIntercept: number;
  readonly backdropBlurPx: number;
  readonly saturationPercent: number;
  readonly seed: number;
}

export interface LiquidGlassFilterConfig extends LiquidGlassRolePreset {
  readonly id: string;
  readonly placement: "static-chrome";
}

export interface LiquidGlassSurfaceAttrs {
  readonly "data-glass-surface": LiquidGlassPlacement;
  readonly "data-glass-role"?: LiquidGlassSurfaceRole;
}

export const LIQUID_GLASS_SURFACE_ROLES: readonly LiquidGlassSurfaceRole[] = [
  "toolbar",
  "composer",
  "modal",
  "popover",
  "scroll-edge",
  "floating-gallery-badge",
] as const;

export const LIQUID_GLASS_FILTER_IDS: Readonly<Record<LiquidGlassSurfaceRole, string>> = {
  toolbar: "mumbo-lg-toolbar",
  composer: "mumbo-lg-composer",
  modal: "mumbo-lg-modal",
  popover: "mumbo-lg-popover",
  "scroll-edge": "mumbo-lg-scroll-edge",
  "floating-gallery-badge": "mumbo-lg-gallery-badge",
};

export const LIQUID_GLASS_ROLE_PRESETS: Readonly<
  Record<LiquidGlassSurfaceRole, LiquidGlassRolePreset>
> = {
  toolbar: {
    role: "toolbar",
    filterId: LIQUID_GLASS_FILTER_IDS.toolbar,
    scale: 5,
    baseFrequency: "0.012 0.018",
    numOctaves: 2,
    blurStdDeviation: 1.4,
    specularSlope: 1.08,
    specularIntercept: 0.02,
    backdropBlurPx: 22,
    saturationPercent: 180,
    seed: 7,
  },
  composer: {
    role: "composer",
    filterId: LIQUID_GLASS_FILTER_IDS.composer,
    scale: 6,
    baseFrequency: "0.014 0.020",
    numOctaves: 2,
    blurStdDeviation: 1.6,
    specularSlope: 1.1,
    specularIntercept: 0.025,
    backdropBlurPx: 18,
    saturationPercent: 160,
    seed: 13,
  },
  modal: {
    role: "modal",
    filterId: LIQUID_GLASS_FILTER_IDS.modal,
    scale: 8,
    baseFrequency: "0.010 0.014",
    numOctaves: 2,
    blurStdDeviation: 2.0,
    specularSlope: 1.06,
    specularIntercept: 0.015,
    backdropBlurPx: 22,
    saturationPercent: 180,
    seed: 23,
  },
  popover: {
    role: "popover",
    filterId: LIQUID_GLASS_FILTER_IDS.popover,
    scale: 6,
    baseFrequency: "0.013 0.017",
    numOctaves: 2,
    blurStdDeviation: 1.5,
    specularSlope: 1.08,
    specularIntercept: 0.02,
    backdropBlurPx: 20,
    saturationPercent: 175,
    seed: 31,
  },
  "scroll-edge": {
    role: "scroll-edge",
    filterId: LIQUID_GLASS_FILTER_IDS["scroll-edge"],
    scale: 3,
    baseFrequency: "0.008 0.016",
    numOctaves: 1,
    blurStdDeviation: 1.8,
    specularSlope: 1.04,
    specularIntercept: 0.01,
    backdropBlurPx: 10,
    saturationPercent: 140,
    seed: 41,
  },
  "floating-gallery-badge": {
    role: "floating-gallery-badge",
    filterId: LIQUID_GLASS_FILTER_IDS["floating-gallery-badge"],
    scale: 4,
    baseFrequency: "0.016 0.022",
    numOctaves: 2,
    blurStdDeviation: 1.2,
    specularSlope: 1.12,
    specularIntercept: 0.03,
    backdropBlurPx: 14,
    saturationPercent: 165,
    seed: 53,
  },
};

const SVG_ID_SAFE_PATTERN = /^[a-zA-Z][a-zA-Z0-9_-]*$/;

function safeMatchMedia(query: string): boolean {
  if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
    return false;
  }
  try {
    return window.matchMedia(query).matches;
  } catch {
    return false;
  }
}

function safeCssSupports(property: string, value: string): boolean {
  if (typeof CSS === "undefined" || typeof CSS.supports !== "function") {
    return false;
  }
  try {
    return CSS.supports(property, value);
  } catch {
    return false;
  }
}

function resolveUserAgent(env?: LiquidGlassEnvironment): string {
  if (typeof env?.userAgent === "string") return env.userAgent;
  if (typeof navigator !== "undefined" && typeof navigator.userAgent === "string") {
    return navigator.userAgent;
  }
  return "";
}

function resolveMaxTouchPoints(env?: LiquidGlassEnvironment): number {
  if (typeof env?.maxTouchPoints === "number" && Number.isFinite(env.maxTouchPoints)) {
    return env.maxTouchPoints;
  }
  if (typeof navigator !== "undefined" && typeof navigator.maxTouchPoints === "number") {
    return navigator.maxTouchPoints;
  }
  return 0;
}

export function detectPrefersReducedMotion(env?: LiquidGlassEnvironment): boolean {
  if (typeof env?.prefersReducedMotion === "boolean") return env.prefersReducedMotion;
  return safeMatchMedia("(prefers-reduced-motion: reduce)");
}

export function detectPrefersReducedTransparency(env?: LiquidGlassEnvironment): boolean {
  if (typeof env?.prefersReducedTransparency === "boolean") return env.prefersReducedTransparency;
  return safeMatchMedia("(prefers-reduced-transparency: reduce)");
}

export function detectIsFirefox(userAgent?: string): boolean {
  const ua = userAgent ?? resolveUserAgent();
  return /firefox|fxios/i.test(ua);
}

export function detectIsSafari(userAgent?: string): boolean {
  const ua = userAgent ?? resolveUserAgent();
  if (!/safari/i.test(ua)) return false;
  return !/(chrome|chromium|crios|crmo|edg|edgios|edga|opr|opera|android|fxios|firefox)/i.test(ua);
}

export function detectIsMobileBrowser(userAgent?: string, maxTouchPoints?: number): boolean {
  const ua = userAgent ?? resolveUserAgent();
  const touchPoints = maxTouchPoints ?? resolveMaxTouchPoints();
  if (/(android|iphone|ipad|ipod|windows phone|mobile|tablet|silk|kindle)/i.test(ua)) {
    return true;
  }
  // iPadOS desktop-class Safari reports Macintosh with multi-touch support.
  return /macintosh/i.test(ua) && touchPoints > 1;
}

export function detectSupportsBackdropFilter(env?: LiquidGlassEnvironment): boolean {
  if (typeof env?.supportsBackdropFilter === "boolean") return env.supportsBackdropFilter;
  return (
    safeCssSupports("backdrop-filter", "blur(1px)") ||
    safeCssSupports("-webkit-backdrop-filter", "blur(1px)")
  );
}

export function detectSupportsSvgBackdropFilter(env?: LiquidGlassEnvironment): boolean {
  if (typeof env?.supportsSvgBackdropFilter === "boolean") {
    return env.supportsSvgBackdropFilter;
  }
  return safeCssSupports("backdrop-filter", "url(#mumbo-lg-probe)");
}

/**
 * Resolves the active Liquid Glass rendering capability tier.
 * Pure when `env` is supplied; safe in non-DOM Node/SSR runtimes.
 */
export function detectLiquidGlassCapability(env?: LiquidGlassEnvironment): LiquidGlassCapability {
  if (detectPrefersReducedTransparency(env)) {
    return "solid-fallback";
  }
  if (!detectSupportsBackdropFilter(env)) {
    return "solid-fallback";
  }

  const ua = resolveUserAgent(env);
  const touchPoints = resolveMaxTouchPoints(env);
  if (detectIsFirefox(ua) || detectIsSafari(ua) || detectIsMobileBrowser(ua, touchPoints)) {
    return "backdrop-blur";
  }

  // Respect prefers-reduced-motion by downgrading displacement refraction to calm CSS blur.
  if (detectPrefersReducedMotion(env)) {
    return "backdrop-blur";
  }

  return detectSupportsSvgBackdropFilter(env) ? "svg-refraction" : "backdrop-blur";
}

/**
 * Hard surface-role guard enforcing the Scroll-Performance Red Line (#670).
 * Any `scrolling-row` surface unconditionally resolves to `"none"`.
 */
export function resolveSurfaceGlassEffect(
  placement: LiquidGlassPlacement,
  capability: LiquidGlassCapability,
): LiquidGlassFilterEffect {
  if (placement === "scrolling-row") {
    return "none";
  }
  return capability;
}

function sanitizeFilterIdSegment(raw: string): string {
  const cleaned = raw.replace(/[^a-zA-Z0-9_-]+/g, "-").replace(/^-+|-+$/g, "");
  if (cleaned.length === 0) return "mumbo-lg";
  return /^[a-zA-Z]/.test(cleaned) ? cleaned : `lg-${cleaned}`;
}

/**
 * Creates a deterministic, collision-free inline SVG `<filter>` ID generator
 * safe for CSS `url(#id)` references across repeated mounts/instances.
 */
export function createLiquidGlassFilterIdGenerator(
  prefix = "mumbo-lg",
): (role: LiquidGlassSurfaceRole) => string {
  const safePrefix = sanitizeFilterIdSegment(prefix);
  let seq = 0;
  return (role: LiquidGlassSurfaceRole): string => {
    seq += 1;
    const candidate = `${safePrefix}-${role}-${seq}`;
    return SVG_ID_SAFE_PATTERN.test(candidate)
      ? candidate
      : `mumbo-lg-${sanitizeFilterIdSegment(role)}-${seq}`;
  };
}

/**
 * Builds a procedural SVG `feDisplacementMap` + `feGaussianBlur` filter config
 * scaled for the requested static floating chrome surface role.
 * Returns `null` unconditionally for `scrolling-row` placements.
 */
export function buildLiquidGlassFilterConfig(
  role: LiquidGlassSurfaceRole,
  options: {
    id?: string;
    placement?: LiquidGlassPlacement;
    reducedMotion?: boolean;
  } = {},
): LiquidGlassFilterConfig | null {
  const placement = options.placement ?? "static-chrome";
  if (placement === "scrolling-row") {
    return null;
  }
  const preset = LIQUID_GLASS_ROLE_PRESETS[role];
  const rawId = options.id ?? preset.filterId;
  const id = SVG_ID_SAFE_PATTERN.test(rawId) ? rawId : preset.filterId;
  return {
    ...preset,
    id,
    placement: "static-chrome",
    scale: options.reducedMotion ? 0 : preset.scale,
  };
}

export function buildAllLiquidGlassFilterConfigs(
  options: {
    generateId?: (role: LiquidGlassSurfaceRole) => string;
    reducedMotion?: boolean;
  } = {},
): readonly LiquidGlassFilterConfig[] {
  const configs: LiquidGlassFilterConfig[] = [];
  for (const role of LIQUID_GLASS_SURFACE_ROLES) {
    const id = options.generateId ? options.generateId(role) : LIQUID_GLASS_FILTER_IDS[role];
    const config = buildLiquidGlassFilterConfig(role, {
      id,
      placement: "static-chrome",
      reducedMotion: options.reducedMotion,
    });
    if (config) {
      configs.push(config);
    }
  }
  return configs;
}

/**
 * Computes the CSS `backdrop-filter` value for a surface role & capability tier.
 */
export function computeLiquidGlassBackdropFilter(
  role: LiquidGlassSurfaceRole,
  capability: LiquidGlassCapability,
  options: {
    placement?: LiquidGlassPlacement;
    filterId?: string;
  } = {},
): string {
  const placement = options.placement ?? "static-chrome";
  const effect = resolveSurfaceGlassEffect(placement, capability);
  if (effect === "none" || effect === "solid-fallback") {
    return "none";
  }
  const preset = LIQUID_GLASS_ROLE_PRESETS[role];
  const blurPart = `blur(${preset.backdropBlurPx}px) saturate(${preset.saturationPercent}%)`;
  if (effect === "svg-refraction") {
    const rawId = options.filterId ?? preset.filterId;
    const safeId = SVG_ID_SAFE_PATTERN.test(rawId) ? rawId : preset.filterId;
    return `url(#${safeId}) ${blurPart}`;
  }
  return blurPart;
}

/**
 * Produces semantic data attributes tagging static chrome vs scrolling rows.
 */
export function buildLiquidGlassSurfaceAttrs(
  role: LiquidGlassSurfaceRole,
  placement: LiquidGlassPlacement = "static-chrome",
): LiquidGlassSurfaceAttrs {
  if (placement === "scrolling-row") {
    return { "data-glass-surface": "scrolling-row" };
  }
  return {
    "data-glass-surface": "static-chrome",
    "data-glass-role": role,
  };
}

/**
 * Serializes one procedural filter config to zero-CDN inline SVG markup.
 */
export function serializeLiquidGlassFilterSvg(config: LiquidGlassFilterConfig): string {
  return [
    `<filter id="${config.id}" x="-4%" y="-4%" width="108%" height="108%" color-interpolation-filters="sRGB">`,
    `<feTurbulence type="fractalNoise" baseFrequency="${config.baseFrequency}" numOctaves="${config.numOctaves}" seed="${config.seed}" result="noise" />`,
    `<feGaussianBlur in="noise" stdDeviation="${config.blurStdDeviation}" result="softNoise" />`,
    `<feDisplacementMap in="SourceGraphic" in2="softNoise" scale="${config.scale}" xChannelSelector="R" yChannelSelector="G" result="refracted" />`,
    `<feComponentTransfer in="refracted">`,
    `<feFuncR type="linear" slope="${config.specularSlope}" intercept="${config.specularIntercept}" />`,
    `<feFuncG type="linear" slope="${config.specularSlope}" intercept="${config.specularIntercept}" />`,
    `<feFuncB type="linear" slope="${config.specularSlope}" intercept="${config.specularIntercept}" />`,
    `</feComponentTransfer>`,
    `</filter>`,
  ].join("");
}

/**
 * Serializes the full hidden inline SVG `<defs>` block with zero external URLs.
 * Omits `xmlns` intentionally because inline HTML5 SVG requires none and this
 * keeps the markup strictly free of any URL scheme strings.
 */
export function serializeLiquidGlassDefsSvg(
  configs: readonly LiquidGlassFilterConfig[] = buildAllLiquidGlassFilterConfigs(),
): string {
  const inner = configs.map((cfg) => serializeLiquidGlassFilterSvg(cfg)).join("");
  return `<svg class="liquid-glass-svg-defs" aria-hidden="true" width="0" height="0" focusable="false"><defs>${inner}</defs></svg>`;
}

/**
 * Subscribes to OS reduced-motion / reduced-transparency media query updates.
 * Safe no-op in non-DOM runtimes.
 */
export function subscribeLiquidGlassEnvironment(onChange: () => void): () => void {
  if (typeof window === "undefined" || typeof window.matchMedia !== "function") {
    return () => {};
  }
  const queries = [
    "(prefers-reduced-motion: reduce)",
    "(prefers-reduced-transparency: reduce)",
  ];
  const listeners: Array<{ mq: MediaQueryList; handler: () => void }> = [];
  for (const query of queries) {
    try {
      const mq = window.matchMedia(query);
      const handler = () => onChange();
      mq.addEventListener("change", handler);
      listeners.push({ mq, handler });
    } catch {
      // Ignore unsupported media query environments.
    }
  }
  return () => {
    for (const { mq, handler } of listeners) {
      try {
        mq.removeEventListener("change", handler);
      } catch {
        // Ignore teardown errors.
      }
    }
  };
}
