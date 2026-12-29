import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  LIQUID_GLASS_FILTER_IDS,
  LIQUID_GLASS_ROLE_PRESETS,
  LIQUID_GLASS_SURFACE_ROLES,
  buildAllLiquidGlassFilterConfigs,
  buildLiquidGlassFilterConfig,
  buildLiquidGlassSurfaceAttrs,
  computeLiquidGlassBackdropFilter,
  createLiquidGlassFilterIdGenerator,
  detectIsFirefox,
  detectIsMobileBrowser,
  detectIsSafari,
  detectLiquidGlassCapability,
  resolveSurfaceGlassEffect,
  serializeLiquidGlassDefsSvg,
  serializeLiquidGlassFilterSvg,
} from "../src/app/liquid-glass.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = join(TEST_DIR, "..");

const CHROME_DESKTOP_UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36";
const EDGE_DESKTOP_UA =
  "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36 Edg/134.0.0.0";
const FIREFOX_DESKTOP_UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 14.7; rv:136.0) Gecko/20100101 Firefox/136.0";
const SAFARI_DESKTOP_UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15";
const MOBILE_SAFARI_UA =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1";
const ANDROID_CHROME_UA =
  "Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Mobile Safari/537.36";
const IPADOS_DESKTOP_SAFARI_UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Safari/605.1.15";

interface ParsedCssRule {
  readonly selector: string;
  readonly body: string;
  readonly context: string;
  readonly order: number;
}

function parseCssRules(css: string): ParsedCssRule[] {
  const rules: ParsedCssRule[] = [];
  const cleaned = css.replace(/\/\*[\s\S]*?\*\//g, "");
  let order = 0;

  function walk(input: string, context: string): void {
    let cursor = 0;
    while (cursor < input.length) {
      const openIdx = input.indexOf("{", cursor);
      if (openIdx === -1) break;
      const header = input.slice(cursor, openIdx).trim();
      let depth = 1;
      let i = openIdx + 1;
      while (i < input.length && depth > 0) {
        if (input[i] === "{") depth += 1;
        else if (input[i] === "}") depth -= 1;
        i += 1;
      }
      const body = input.slice(openIdx + 1, i - 1);
      if (header.startsWith("@media") || header.startsWith("@supports")) {
        walk(body, header);
      } else if (!header.startsWith("@keyframes")) {
        for (const rawPart of header.split(",")) {
          const selector = rawPart.trim();
          if (selector) {
            rules.push({ selector, body, context, order });
            order += 1;
          }
        }
      }
      cursor = i;
    }
  }

  walk(cleaned, "root");
  return rules;
}

/**
 * Computes CSS selector specificity `[id, classAttrPseudo, type]`,
 * treating `:where(...)` as zero specificity per Selectors Level 4.
 */
function computeSpecificity(selector: string): [number, number, number] {
  let stripped = selector.replace(/:where\([^)]*\)/g, "");
  const ids = (stripped.match(/#[a-zA-Z0-9_-]+/g) ?? []).length;
  stripped = stripped.replace(/#[a-zA-Z0-9_-]+/g, "");
  const attrs = (stripped.match(/\[[^\]]+\]/g) ?? []).length;
  stripped = stripped.replace(/\[[^\]]+\]/g, "");
  const classes = (stripped.match(/\.[a-zA-Z0-9_-]+/g) ?? []).length;
  stripped = stripped.replace(/\.[a-zA-Z0-9_-]+/g, "");
  const pseudoClasses = (stripped.match(/(?<!:):[a-zA-Z-]+/g) ?? []).length;
  stripped = stripped.replace(/::?[a-zA-Z-]+/g, "");
  const types = stripped
    .split(/[\s>+~]+/)
    .filter((token) => /^[a-zA-Z][a-zA-Z0-9-]*$/.test(token)).length;
  return [ids, classes + attrs + pseudoClasses, types];
}

function compareSpecificity(a: [number, number, number], b: [number, number, number]): number {
  if (a[0] !== b[0]) return a[0] - b[0];
  if (a[1] !== b[1]) return a[1] - b[1];
  return a[2] - b[2];
}

test("detectLiquidGlassCapability handles browser, accessibility, and SSR/Node capability matrix", () => {
  // Desktop Chromium with motion & transparency allowed -> svg-refraction.
  assert.equal(
    detectLiquidGlassCapability({
      userAgent: CHROME_DESKTOP_UA,
      prefersReducedMotion: false,
      prefersReducedTransparency: false,
      supportsBackdropFilter: true,
      supportsSvgBackdropFilter: true,
    }),
    "svg-refraction",
  );
  assert.equal(
    detectLiquidGlassCapability({
      userAgent: EDGE_DESKTOP_UA,
      prefersReducedMotion: false,
      prefersReducedTransparency: false,
      supportsBackdropFilter: true,
      supportsSvgBackdropFilter: true,
    }),
    "svg-refraction",
  );

  // Chromium without SVG backdrop-filter support -> backdrop-blur.
  assert.equal(
    detectLiquidGlassCapability({
      userAgent: CHROME_DESKTOP_UA,
      prefersReducedMotion: false,
      prefersReducedTransparency: false,
      supportsBackdropFilter: true,
      supportsSvgBackdropFilter: false,
    }),
    "backdrop-blur",
  );

  // Firefox, Safari, mobile Chrome, mobile Safari, iPadOS -> backdrop-blur.
  for (const [ua, maxTouchPoints] of [
    [FIREFOX_DESKTOP_UA, 0],
    [SAFARI_DESKTOP_UA, 0],
    [MOBILE_SAFARI_UA, 5],
    [ANDROID_CHROME_UA, 5],
    [IPADOS_DESKTOP_SAFARI_UA, 5],
  ] as const) {
    assert.equal(
      detectLiquidGlassCapability({
        userAgent: ua,
        maxTouchPoints,
        prefersReducedMotion: false,
        prefersReducedTransparency: false,
        supportsBackdropFilter: true,
        supportsSvgBackdropFilter: true,
      }),
      "backdrop-blur",
      `Expected backdrop-blur for UA=${ua}`,
    );
  }

  assert.equal(detectIsFirefox(FIREFOX_DESKTOP_UA), true);
  assert.equal(detectIsFirefox(CHROME_DESKTOP_UA), false);
  assert.equal(detectIsSafari(SAFARI_DESKTOP_UA), true);
  assert.equal(detectIsSafari(CHROME_DESKTOP_UA), false);
  assert.equal(detectIsSafari(EDGE_DESKTOP_UA), false);
  assert.equal(detectIsMobileBrowser(ANDROID_CHROME_UA, 5), true);
  assert.equal(detectIsMobileBrowser(IPADOS_DESKTOP_SAFARI_UA, 5), true);
  assert.equal(detectIsMobileBrowser(SAFARI_DESKTOP_UA, 0), false);

  // prefers-reduced-motion downgrades away from svg-refraction.
  assert.equal(
    detectLiquidGlassCapability({
      userAgent: CHROME_DESKTOP_UA,
      prefersReducedMotion: true,
      prefersReducedTransparency: false,
      supportsBackdropFilter: true,
      supportsSvgBackdropFilter: true,
    }),
    "backdrop-blur",
  );

  // prefers-reduced-transparency -> solid-fallback even on capable Chromium.
  assert.equal(
    detectLiquidGlassCapability({
      userAgent: CHROME_DESKTOP_UA,
      prefersReducedMotion: false,
      prefersReducedTransparency: true,
      supportsBackdropFilter: true,
      supportsSvgBackdropFilter: true,
    }),
    "solid-fallback",
  );

  // No backdrop-filter support -> solid-fallback.
  assert.equal(
    detectLiquidGlassCapability({
      userAgent: CHROME_DESKTOP_UA,
      prefersReducedMotion: false,
      prefersReducedTransparency: false,
      supportsBackdropFilter: false,
      supportsSvgBackdropFilter: false,
    }),
    "solid-fallback",
  );

  // SSR / Node environment without window or CSS.supports -> graceful solid-fallback.
  assert.equal(detectLiquidGlassCapability(), "solid-fallback");
});

test("filter ID generation is deterministic, collision-free, and safe for url(#id)", () => {
  const canonicalIds = new Set(Object.values(LIQUID_GLASS_FILTER_IDS));
  assert.equal(canonicalIds.size, LIQUID_GLASS_SURFACE_ROLES.length);
  for (const id of canonicalIds) {
    assert.match(id, /^[a-zA-Z][a-zA-Z0-9_-]*$/);
  }

  const genA = createLiquidGlassFilterIdGenerator("mumbo-lg");
  const genB = createLiquidGlassFilterIdGenerator("mumbo-lg");
  const firstRun = LIQUID_GLASS_SURFACE_ROLES.map((role) => genA(role));
  const secondRun = LIQUID_GLASS_SURFACE_ROLES.map((role) => genB(role));
  assert.deepEqual(firstRun, secondRun, "Fresh generators must be deterministic");

  const repeated = new Set<string>();
  for (let i = 0; i < 4; i += 1) {
    for (const role of LIQUID_GLASS_SURFACE_ROLES) {
      const id = genA(role);
      assert.match(id, /^[a-zA-Z][a-zA-Z0-9_-]*$/);
      assert.equal(repeated.has(id), false, `Duplicate generated filter ID: ${id}`);
      repeated.add(id);
    }
  }
});

test("surface-role guard hard-denies refraction and blur on scrolling-row placements", () => {
  for (const cap of ["svg-refraction", "backdrop-blur", "solid-fallback"] as const) {
    assert.equal(resolveSurfaceGlassEffect("scrolling-row", cap), "none");
    assert.equal(resolveSurfaceGlassEffect("static-chrome", cap), cap);
  }

  for (const role of LIQUID_GLASS_SURFACE_ROLES) {
    assert.equal(buildLiquidGlassFilterConfig(role, { placement: "scrolling-row" }), null);
    assert.equal(
      computeLiquidGlassBackdropFilter(role, "svg-refraction", { placement: "scrolling-row" }),
      "none",
    );
    const rowAttrs = buildLiquidGlassSurfaceAttrs(role, "scrolling-row");
    assert.equal(rowAttrs["data-glass-surface"], "scrolling-row");
    assert.equal(rowAttrs["data-glass-role"], undefined);

    const staticAttrs = buildLiquidGlassSurfaceAttrs(role, "static-chrome");
    assert.equal(staticAttrs["data-glass-surface"], "static-chrome");
    assert.equal(staticAttrs["data-glass-role"], role);

    const cfg = buildLiquidGlassFilterConfig(role, { placement: "static-chrome" });
    assert.ok(cfg);
    assert.ok(cfg.scale > 0);
    const reducedCfg = buildLiquidGlassFilterConfig(role, {
      placement: "static-chrome",
      reducedMotion: true,
    });
    assert.ok(reducedCfg);
    assert.equal(reducedCfg.scale, 0);

    const svgFilter = computeLiquidGlassBackdropFilter(role, "svg-refraction");
    assert.ok(svgFilter.startsWith(`url(#${LIQUID_GLASS_FILTER_IDS[role]}) `));
    assert.ok(svgFilter.includes("blur("));
    assert.equal(computeLiquidGlassBackdropFilter(role, "solid-fallback"), "none");
  }
});

test("serialized SVG defs contain feDisplacementMap + feGaussianBlur and zero external URLs", () => {
  const configs = buildAllLiquidGlassFilterConfigs();
  assert.equal(configs.length, LIQUID_GLASS_SURFACE_ROLES.length);

  const defsSvg = serializeLiquidGlassDefsSvg(configs);
  assert.equal(/https?:\/\//i.test(defsSvg), false, "Inline SVG defs must contain zero http/https URLs");
  assert.ok(defsSvg.includes('aria-hidden="true"'));
  assert.ok(defsSvg.includes("<defs>"));

  for (const cfg of configs) {
    const filterXml = serializeLiquidGlassFilterSvg(cfg);
    assert.ok(filterXml.includes(`id="${cfg.id}"`));
    assert.ok(filterXml.includes("<feTurbulence "));
    assert.ok(filterXml.includes("<feGaussianBlur "));
    assert.ok(filterXml.includes("<feDisplacementMap "));
    assert.equal(/https?:\/\//i.test(filterXml), false);
  }
});

test("theme.css forbids backdrop-filter and SVG url(#...) refraction on #670 scrolling selectors and channel rows", () => {
  const css = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  const rules = parseCssRules(css);

  const forbiddenSelectors = [
    ".chat-bubble",
    ".chat-sender",
    ".chat-system-pill",
    ".chat-attachment-card",
    ".chat-typing-bubble",
    ".chat-stack-counter",
    ".chat-stack-grid-btn",
    ".chat-stack-chevron",
    ".chat-original-badge",
    ".channel-row",
    ".participant-row",
    ".dm-row",
  ];

  for (const forbidden of forbiddenSelectors) {
    const matchingRules = rules.filter((r) => r.selector.includes(forbidden));
    for (const rule of matchingRules) {
      assert.equal(
        /backdrop-filter\s*:/i.test(rule.body),
        false,
        `Forbidden backdrop-filter on "${rule.selector}"`,
      );
      assert.equal(
        /filter\s*:\s*[^;]*url\s*\(#/i.test(rule.body),
        false,
        `Forbidden SVG filter url(#...) on "${rule.selector}"`,
      );
      assert.equal(
        /feDisplacementMap/i.test(rule.body),
        false,
        `Forbidden feDisplacementMap on "${rule.selector}"`,
      );
    }
  }

  // Confirm static floating chrome rules reference only locally defined SVG filter IDs.
  const definedIds = new Set(Object.values(LIQUID_GLASS_FILTER_IDS));
  const urlRefs = [...css.matchAll(/url\(#(mumbo-lg-[a-zA-Z0-9_-]+)\)/g)].map((m) => m[1]);
  assert.ok(urlRefs.length > 0, "Expected static chrome SVG filter references in theme.css");
  for (const refId of urlRefs) {
    assert.equal(definedIds.has(refId), true, `Unknown Liquid Glass SVG filter ID referenced: ${refId}`);
  }

  // Confirm zero external URLs in our new TS module and App.tsx inline SVG defs.
  const liquidGlassSrc = readFileSync(join(WEB_ROOT, "src/app/liquid-glass.ts"), "utf8");
  assert.equal(/https?:\/\//i.test(liquidGlassSrc), false, "liquid-glass.ts must be zero-CDN");
  const appSrc = readFileSync(join(WEB_ROOT, "src/app/App.tsx"), "utf8");
  assert.ok(appSrc.includes("LiquidGlassSvgDefs"));
  assert.ok(appSrc.includes('data-glass-role="toolbar"'));
  assert.ok(appSrc.includes('data-glass-role="popover"'));
  assert.equal(/https?:\/\//i.test(appSrc), false, "App.tsx must be zero-CDN");
});

test("PreferencesModal, AudioMixerPage, and ChatPane tag static glass chrome and cover all fallback modes", () => {
  const prefsSrc = readFileSync(join(WEB_ROOT, "src/app/PreferencesModal.tsx"), "utf8");
  const mixerSrc = readFileSync(join(WEB_ROOT, "src/app/AudioMixerPage.tsx"), "utf8");
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  const css = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  const rules = parseCssRules(css);

  const expectedTags = [
    {
      label: ".prefs-modal",
      src: prefsSrc,
      tagPattern: /class="prefs-modal"[\s\S]{0,160}data-glass-surface="static-chrome"[\s\S]{0,80}data-glass-role="modal"/,
      filterId: LIQUID_GLASS_FILTER_IDS.modal,
      solidBg: "--glass-solid-bg-elevated",
    },
    {
      label: ".mixer-header",
      src: mixerSrc,
      tagPattern: /class="mixer-header"[\s\S]{0,160}data-glass-surface="static-chrome"[\s\S]{0,80}data-glass-role="toolbar"/,
      filterId: LIQUID_GLASS_FILTER_IDS.toolbar,
      solidBg: "--glass-solid-bg",
    },
    {
      label: ".chat-scroll-to-bottom",
      src: chatSrc,
      tagPattern: /class="chat-scroll-to-bottom"[\s\S]{0,160}data-glass-surface="static-chrome"[\s\S]{0,80}data-glass-role="popover"/,
      filterId: LIQUID_GLASS_FILTER_IDS.popover,
      solidBg: "--glass-solid-bg-elevated",
    },
  ] as const;

  for (const item of expectedTags) {
    assert.match(item.src, item.tagPattern, `Missing static-chrome attributes on ${item.label}`);
    assert.equal(/https?:\/\//i.test(item.src), false, `${item.label} source must remain zero-CDN`);

    const svgRule = rules.find(
      (r) =>
        r.context === "root" &&
        r.selector.includes('data-liquid-glass="svg-refraction"') &&
        r.selector.endsWith(item.label) &&
        r.body.includes(`url(#${item.filterId})`),
    );
    assert.ok(svgRule, `Missing svg-refraction rule for ${item.label} using #${item.filterId}`);

    const solidBgRule = rules.find(
      (r) =>
        r.context === "root" &&
        r.selector.includes('data-liquid-glass="solid-fallback"') &&
        r.selector.endsWith(item.label) &&
        r.body.includes(`var(${item.solidBg})`),
    );
    assert.ok(solidBgRule, `Missing solid-fallback background (${item.solidBg}) for ${item.label}`);

    const supportsBgRule = rules.find(
      (r) =>
        r.context.startsWith("@supports not") &&
        r.selector.endsWith(item.label) &&
        r.body.includes(`var(${item.solidBg})`),
    );
    assert.ok(supportsBgRule, `Missing @supports not background (${item.solidBg}) for ${item.label}`);

    const reducedTxBgRule = rules.find(
      (r) =>
        r.context.includes("prefers-reduced-transparency: reduce") &&
        r.selector.endsWith(item.label) &&
        r.body.includes(`var(${item.solidBg})`),
    );
    assert.ok(
      reducedTxBgRule,
      `Missing prefers-reduced-transparency background (${item.solidBg}) for ${item.label}`,
    );

    const baseRule = rules.find((r) => r.context === "root" && r.selector === item.label);
    assert.ok(baseRule, `Missing base rule for ${item.label}`);
    const baseSpec = computeSpecificity(baseRule.selector);
    for (const check of [
      {
        name: "solid-fallback",
        pred: (r: ParsedCssRule) =>
          r.context === "root" && r.selector.includes('data-liquid-glass="solid-fallback"'),
      },
      {
        name: "@supports not",
        pred: (r: ParsedCssRule) => r.context.startsWith("@supports not"),
      },
      {
        name: "prefers-reduced-transparency",
        pred: (r: ParsedCssRule) => r.context.includes("prefers-reduced-transparency: reduce"),
      },
    ]) {
      const fb = rules.find(
        (r) =>
          check.pred(r) &&
          r.selector.endsWith(item.label) &&
          /backdrop-filter\s*:\s*none\b/i.test(r.body),
      );
      assert.ok(fb, `Missing ${check.name} backdrop-filter: none rule for ${item.label}`);
      const fbSpec = computeSpecificity(fb.selector);
      assert.ok(
        compareSpecificity(fbSpec, baseSpec) > 0,
        `Fallback "${fb.selector}" [${fbSpec}] must outrank base "${baseRule.selector}" [${baseSpec}]`,
      );
    }
  }

  // Verify focused #942 role presets and CSS token alignment.
  assert.equal(LIQUID_GLASS_ROLE_PRESETS.toolbar.backdropBlurPx, 22);
  assert.equal(LIQUID_GLASS_ROLE_PRESETS.toolbar.saturationPercent, 180);
  assert.equal(LIQUID_GLASS_ROLE_PRESETS.modal.backdropBlurPx, 22);
  assert.equal(LIQUID_GLASS_ROLE_PRESETS.modal.saturationPercent, 180);
  assert.ok(LIQUID_GLASS_ROLE_PRESETS.composer.backdropBlurPx >= 18);
  assert.ok(LIQUID_GLASS_ROLE_PRESETS.composer.scale <= 5);
  assert.ok(css.includes("--self-accent: #0070b8;"));
  assert.ok(css.includes("--self-accent: #64d2ff;"));
  assert.ok(css.includes("--glass-bg: rgba(255, 255, 255, 0.76);"));
  assert.ok(css.includes("--glass-bg: rgba(44, 44, 46, 0.72);"));
  assert.ok(css.includes("--dm-header-bg: rgba(255, 255, 255, 0.76);"));
  assert.ok(css.includes("--modal-scrim-bg: rgba(0, 0, 0, 0.20);"));
  assert.ok(css.includes("--modal-scrim-bg: rgba(0, 0, 0, 0.17);"));
  assert.ok(css.includes("--channel-selected-bg: #aed3f4;"));
  assert.ok(css.includes("--channel-selected-bg: #246ba1;"));
  assert.ok(css.includes("--hangup-icon-color: #f32e31;"));
  assert.ok(css.includes("--hangup-icon-color: #ff7272;"));
  assert.ok(css.includes("--chat-glass-blur: blur(20px) saturate(170%);"));

  // Neutral Dark cards use top specular rim + hairline instead of outer drop shadow halos.
  const darkRootRule = rules.find(
    (r) => r.context === "root" && r.selector === ':root[data-theme="dark"]',
  );
  assert.ok(darkRootRule, "Expected :root[data-theme=\"dark\"] rule");
  const darkCardShadowMatch = darkRootRule.body.match(/--glass-shadow-card\s*:\s*([^;]+);/);
  assert.ok(darkCardShadowMatch, "Expected --glass-shadow-card in Dark theme");
  assert.equal(/rgba\(0,\s*0,\s*0/.test(darkCardShadowMatch[1]), false);
});

test("theme.css avoids nested Backdrop Roots and ensures fallbacks outrank refraction specificity", () => {
  const css = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  const rules = parseCssRules(css);

  // Transparent wrapper containers & nested toolbar pill must not create redundant Backdrop Roots.
  for (const wrapper of [
    ".image-gallery-topbar",
    ".image-gallery-meta-badges",
    ".toolbar-pill-group",
  ]) {
    const wrapperRules = rules.filter((r) => r.selector.endsWith(wrapper));
    for (const rule of wrapperRules) {
      assert.equal(
        /backdrop-filter\s*:/i.test(rule.body),
        false,
        `Nested Backdrop Root forbidden on wrapper "${rule.selector}" (${rule.context})`,
      );
    }
  }

  // Every active svg-refraction / backdrop-blur rule must be strictly outranked by
  // solid-fallback, @supports not, and @media (prefers-reduced-transparency: reduce).
  const activeRules = rules.filter(
    (r) =>
      r.context === "root" &&
      (r.selector.includes('data-liquid-glass="svg-refraction"') ||
        r.selector.includes('data-liquid-glass="backdrop-blur"')) &&
      /backdrop-filter\s*:\s*(?!none)/i.test(r.body),
  );
  assert.ok(activeRules.length > 0, "Expected active data-liquid-glass backdrop-filter rules");

  const fallbackContexts = [
    (r: ParsedCssRule) =>
      r.context === "root" && r.selector.includes('data-liquid-glass="solid-fallback"'),
    (r: ParsedCssRule) => r.context.startsWith("@supports not"),
    (r: ParsedCssRule) => r.context.includes("prefers-reduced-transparency: reduce"),
  ];

  for (const active of activeRules) {
    const targetMatch = active.selector.match(/\.[a-zA-Z0-9_-]+$/);
    assert.ok(targetMatch, `Could not extract target class from "${active.selector}"`);
    const targetClass = targetMatch[0];
    const activeSpec = computeSpecificity(active.selector);

    for (const matchContext of fallbackContexts) {
      const candidates = rules.filter(
        (r) =>
          matchContext(r) &&
          r.selector.endsWith(targetClass) &&
          /backdrop-filter\s*:\s*none\b/i.test(r.body),
      );
      assert.ok(
        candidates.length > 0,
        `Missing backdrop-filter: none fallback for ${targetClass} covering ${active.selector}`,
      );
      const bestFallback = candidates.reduce((best, cur) =>
        compareSpecificity(computeSpecificity(cur.selector), computeSpecificity(best.selector)) > 0
          ? cur
          : best,
      );
      const fallbackSpec = computeSpecificity(bestFallback.selector);
      const specCmp = compareSpecificity(fallbackSpec, activeSpec);
      assert.ok(
        specCmp > 0 || (specCmp === 0 && bestFallback.order > active.order),
        `Fallback "${bestFallback.selector}" [${fallbackSpec}] must outrank "${active.selector}" [${activeSpec}]`,
      );
    }
  }
});
