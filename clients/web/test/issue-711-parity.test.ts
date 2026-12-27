import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  clipRectToViewport,
  computeQuickLookMorphOrigin,
  createThumbnailFrameRegistry,
  isValidThumbnailRect,
} from "../src/app/imessage.ts";
import type { RectLike } from "../src/app/imessage.ts";
import { snapVolumeGain } from "../src/app/state.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = join(TEST_DIR, "..");

test("isValidThumbnailRect and clipRectToViewport handle clipping, offscreen, and invalid rects", () => {
  assert.equal(isValidThumbnailRect(null), false);
  assert.equal(isValidThumbnailRect(undefined), false);
  assert.equal(isValidThumbnailRect({ left: 0, top: 0, width: 1, height: 100 }), false);
  assert.equal(isValidThumbnailRect({ left: Number.NaN, top: 0, width: 100, height: 100 }), false);
  assert.equal(isValidThumbnailRect({ left: 10, top: 20, width: 120, height: 80 }), true);

  const viewport: RectLike = { left: 260, top: 48, width: 800, height: 600 };

  // Fully visible
  assert.deepEqual(
    clipRectToViewport({ left: 300, top: 100, width: 200, height: 150 }, viewport),
    { left: 300, top: 100, width: 200, height: 150 },
  );

  // Partially clipped at top-left
  assert.deepEqual(
    clipRectToViewport({ left: 200, top: 20, width: 200, height: 150 }, viewport),
    { left: 260, top: 48, width: 140, height: 122 },
  );

  // Completely scrolled out above viewport
  assert.equal(
    clipRectToViewport({ left: 300, top: -200, width: 200, height: 150 }, viewport),
    null,
  );

  // Grazing edge (<= 1px visible)
  assert.equal(
    clipRectToViewport({ left: 300, top: 647.5, width: 200, height: 100 }, viewport),
    null,
  );
});

test("createThumbnailFrameRegistry scopes unregister by owner and survives channel switches", () => {
  let viewport: RectLike = { left: 0, top: 0, width: 1000, height: 700 };
  const registry = createThumbnailFrameRegistry({ getViewportRect: () => viewport });

  const oldChannelOwner = {};
  const newChannelOwner = {};

  // Old channel registers attachment A (object-contain single image).
  registry.setResolver("att-a", oldChannelOwner, {
    fillsBounds: false,
    resolver: () => ({ left: 20, top: 20, width: 240, height: 180 }),
  });

  // Channel switch mounts new channel owner BEFORE old channel owner unmounts.
  registry.setResolver("att-a", newChannelOwner, {
    fillsBounds: true,
    resolver: () => ({ left: 400, top: 220, width: 136, height: 120 }),
  });

  // Most recently mounted live owner wins.
  assert.deepEqual(registry.resolve("att-a"), {
    rect: { left: 400, top: 220, width: 136, height: 120 },
    fillsBounds: true,
  });

  // Unmounting old channel owner must NOT wipe the newly mounted channel owner.
  registry.unregisterOwner(oldChannelOwner);
  assert.deepEqual(registry.resolve("att-a"), {
    rect: { left: 400, top: 220, width: 136, height: 120 },
    fillsBounds: true,
  });

  // Scrolling target out of view clips to null instead of returning stale bounds.
  viewport = { left: 0, top: 500, width: 1000, height: 700 };
  assert.equal(registry.resolve("att-a"), null);

  // Unregistering new channel owner removes entry cleanly.
  viewport = { left: 0, top: 0, width: 1000, height: 700 };
  registry.unregisterOwner(newChannelOwner);
  assert.equal(registry.resolve("att-a"), null);
});

test("createThumbnailFrameRegistry falls back to stack front card for non-front siblings", () => {
  const registry = createThumbnailFrameRegistry({
    getViewportRect: () => ({ left: 0, top: 0, width: 1200, height: 800 }),
  });

  const stackOwner = {};
  const frontRect: RectLike = { left: 100, top: 200, width: 220, height: 260 };
  registry.setResolver("img-front", stackOwner, {
    fillsBounds: true,
    resolver: () => frontRect,
  });
  registry.setResolver("img-back", stackOwner, {
    fillsBounds: true,
    isFallback: true,
    resolver: () => frontRect,
  });

  assert.deepEqual(registry.resolve("img-front"), { rect: frontRect, fillsBounds: true });
  assert.deepEqual(registry.resolve("img-back"), { rect: frontRect, fillsBounds: true });

  // A dedicated mounted grid tile overrides the fallback for img-back.
  const gridTileOwner = {};
  const tileRect: RectLike = { left: 400, top: 200, width: 136, height: 120 };
  registry.setResolver("img-back", gridTileOwner, {
    fillsBounds: true,
    resolver: () => tileRect,
  });
  assert.deepEqual(registry.resolve("img-back"), { rect: tileRect, fillsBounds: true });

  registry.unregisterOwner(gridTileOwner);
  assert.deepEqual(registry.resolve("img-back"), { rect: frontRect, fillsBounds: true });

  registry.unregisterOwner(stackOwner);
  assert.equal(registry.resolve("img-back"), null);
});

test("computeQuickLookMorphOrigin distinguishes object-cover vs object-contain scale against targetFrame", () => {
  const viewport = { width: 1280, height: 800 };
  const sourceRect: RectLike = { left: 100, top: 100, width: 136, height: 120 };
  const targetFrame = { width: 680, height: 300 };

  const containOrigin = computeQuickLookMorphOrigin(sourceRect, viewport, {
    fillsBounds: false,
    targetFrame,
  });
  const coverOrigin = computeQuickLookMorphOrigin(sourceRect, viewport, {
    fillsBounds: true,
    targetFrame,
  });

  assert.ok(containOrigin);
  assert.ok(coverOrigin);
  // ratioW = 136 / 680 = 0.2, ratioH = 120 / 300 = 0.4
  assert.equal(containOrigin.scale, 0.2);
  assert.equal(coverOrigin.scale, 0.4);
  assert.equal(containOrigin.translateX, coverOrigin.translateX);
  assert.equal(containOrigin.translateY, coverOrigin.translateY);
});

test("participant volume 0.01 rounding and +/-2.5% magnetic snap around 100%", () => {
  const roundAndSnap = (raw: number) => snapVolumeGain(Math.round(raw * 100) / 100);
  assert.equal(roundAndSnap(0.974), 0.97);
  assert.equal(roundAndSnap(0.976), 1.0);
  assert.equal(roundAndSnap(1.0), 1.0);
  assert.equal(roundAndSnap(1.024), 1.0);
  assert.equal(roundAndSnap(1.026), 1.03);
  assert.equal(roundAndSnap(1.337), 1.34);
  assert.equal(roundAndSnap(-0.5), 0.0);
  assert.equal(roundAndSnap(2.5), 2.0);
});

test("Issue #711 UI parity invariants: split mixer, borderless search, tick-free slider, and live gallery bounds", () => {
  const mixerSrc = readFileSync(join(WEB_ROOT, "src/app/AudioMixerPage.tsx"), "utf8");
  const channelTreeSrc = readFileSync(join(WEB_ROOT, "src/app/ChannelTreePane.tsx"), "utf8");
  const modalSrc = readFileSync(join(WEB_ROOT, "src/app/ParticipantAudioModal.tsx"), "utf8");
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  const photoStackSrc = readFileSync(join(WEB_ROOT, "src/app/PhotoStackView.tsx"), "utf8");
  const gallerySrc = readFileSync(join(WEB_ROOT, "src/app/ImageGalleryModal.tsx"), "utf8");
  const cssSrc = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");

  // AudioMixerPage: split view chrome, Buffer footer, zero top-right "Add Plugin" button.
  assert.ok(mixerSrc.includes("mixer-split-sidebar"));
  assert.ok(mixerSrc.includes("mixer-sidebar-footer"));
  assert.ok(mixerSrc.includes("Buffer"));
  assert.ok(mixerSrc.includes("mixer-detail-header"));
  assert.equal(/Add Plugin/i.test(mixerSrc), false);
  assert.match(cssSrc, /\.mixer-detail-title-group\s*\{[^}]*padding-left:\s*12px/);

  // ChannelTreePane: borderless revealed search bar with no horizontal divider directly beneath it.
  assert.ok(channelTreeSrc.includes("pane-search-shell"));
  assert.match(cssSrc, /\.pane-search-shell\s*\{[^}]*border-bottom:\s*none/);
  assert.match(cssSrc, /\.pane-search-shell\.revealed\s*\{[^}]*border-bottom:\s*none/);

  // ParticipantAudioModal: tick-free range slider with 0.01 step and snapVolumeGain.
  assert.equal(/\blist=/.test(modalSrc), false);
  assert.equal(/<datalist/i.test(modalSrc), false);
  assert.ok(modalSrc.includes("step={0.01}"));
  assert.ok(modalSrc.includes("snapVolumeGain"));
  assert.ok(modalSrc.includes("volume-slider-tickless"));
  assert.match(cssSrc, /\.volume-slider-tickless\s*\{[^}]*appearance:\s*none/);

  // Gallery live bounds: owner-scoped registry, no clearAll on channel switch, cover vs contain.
  assert.ok(chatSrc.includes("createThumbnailFrameRegistry"));
  assert.equal(chatSrc.includes("clearAll()"), false);
  assert.ok(photoStackSrc.includes("thumbnailFrameRegistry.unregisterOwner"));
  assert.ok(photoStackSrc.includes("fillsBounds: showCaptionOverlay"));
  assert.ok(photoStackSrc.includes("fillsBounds: true"));
  assert.ok(gallerySrc.includes("resolveOriginFrame"));
  assert.ok(gallerySrc.includes('data-morph-fit={activeFillsBounds ? "cover" : "contain"}'));
  assert.ok(gallerySrc.includes("morph-cover"));
});
