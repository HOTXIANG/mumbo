//! Native Linux Liquid Glass material policy, G2 continuous superellipse
//! geometry, and GTK4/GSK scene-graph glass surfaces (`#679`).
//!
//! Design & governance rules:
//! - Matches `docs/ui-reference/liquid-glass-materials/README.md` (`lg-1`).
//! - Zero new external Cargo dependencies (`std` + existing `gtk4`/`libadwaita`).
//! - Explicitly avoids deprecated `GskGLShader` / `gsk::GLShaderNode` and heavy
//!   `wgpu` / `skia` / `tiny-skia` / `femtovg` backends.
//! - Scroll-performance red line (`#671`): [`SurfaceRole::ScrollingRow`] ALWAYS
//!   resolves to [`MaterialTier::SolidReducedMotionFallback`] — never
//!   [`MaterialTier::GskBlurGlass`].

use crate::chat_presentation::{
    MENTION_POPOVER_CORNER_RADIUS, OUTER_CORNER_RADIUS, SCROLL_EDGE_FADE_BAND_PX,
    SCROLL_EDGE_HORIZONTAL_FADE_BAND_PX, TOOLBAR_PILL_RADIUS,
};

/// Canonical Apple G2 continuous superellipse max reach ratio
/// (`clients/apple/Sources/MumboUI/IMessageBubbleShape.swift:437`).
pub const CONTINUOUS_CORNER_MAX_REACH: f64 = 1.528_664_946_6;

/// Canonical Tier 1 static chrome blur radius (px), aligned to Web `--glass-blur`.
pub const TIER1_BLUR_RADIUS_PX: f64 = 22.0;

/// Canonical Tier 2 overlay/popover blur radius (px), aligned to Web `--chat-glass-blur`.
pub const TIER2_BLUR_RADIUS_PX: f64 = 18.0;

/// Subtle bounded blur radius (px) applied to scroll-edge fade overlays.
pub const SCROLL_EDGE_BLUR_RADIUS_PX: f64 = 10.0;

/// Strict upper bound (px) preventing oversized `gsk::BlurNode` offscreen tiles.
pub const MAX_GSK_BLUR_RADIUS_PX: f64 = 24.0;

/// Corner radius (px) matching `.mumbo-audio-pill` and [`TOOLBAR_PILL_RADIUS`].
pub const AUDIO_PILL_CORNER_RADIUS: f64 = TOOLBAR_PILL_RADIUS as f64;

/// Corner radius (px) matching `.mumbo-composer-capsule`.
pub const COMPOSER_CAPSULE_CORNER_RADIUS: f64 = 18.0;

/// Corner radius (px) matching `.mumbo-glass-card` (`connect_card`).
pub const CONNECT_CARD_CORNER_RADIUS: f64 = 27.0;

/// Corner radius (px) matching `.mumbo-mention-popover` and floating popovers.
pub const POPOVER_CORNER_RADIUS: f64 = MENTION_POPOVER_CORNER_RADIUS as f64;

/// Fallback corner radius (px) matching [`OUTER_CORNER_RADIUS`].
pub const DEFAULT_GLASS_CORNER_RADIUS: f64 = OUTER_CORNER_RADIUS as f64;

/// Normalized linear RGBA color used by the headless `gsk::BlurNode` glass palette.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GlassPaletteRgba {
    pub r: f32,
    pub g: f32,
    pub b: f32,
    pub a: f32,
}

impl GlassPaletteRgba {
    pub const fn new(r: f32, g: f32, b: f32, a: f32) -> Self {
        Self { r, g, b, a }
    }
}

/// Active-vs-`:backdrop` Light/Dark color recipe for static `gsk::BlurNode`
/// glass backing layers, recalibrated to the focused macOS 27.3.1 benchmark
/// (`docs/ui-reference/liquid-glass-materials/README.md` §1.1–§1.3).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GlassBlurPalette {
    pub top_color: GlassPaletteRgba,
    pub bottom_color: GlassPaletteRgba,
    pub bloom_top: GlassPaletteRgba,
    pub bloom_bottom: GlassPaletteRgba,
    pub clear_white: GlassPaletteRgba,
    pub specular_top: GlassPaletteRgba,
    pub specular_bottom: GlassPaletteRgba,
}

/// Resolves the `gsk::BlurNode` glass backing palette for active key-window
/// vs. inactive `:backdrop` states in Light and Dark appearances.
pub const fn glass_blur_palette(is_dark: bool, is_backdrop: bool) -> GlassBlurPalette {
    match (is_dark, is_backdrop) {
        (true, false) => GlassBlurPalette {
            // Focused Dark (`#942`): `#3a3a3a`/`#3c3d3c` fill, `#677185` cool bloom, `white @ 0.26` rim.
            top_color: GlassPaletteRgba::new(0.23, 0.23, 0.25, 0.42),
            bottom_color: GlassPaletteRgba::new(0.17, 0.17, 0.19, 0.32),
            bloom_top: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.22),
            bloom_bottom: GlassPaletteRgba::new(0.40, 0.44, 0.52, 0.14),
            clear_white: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.0),
            specular_top: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.26),
            specular_bottom: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.0),
        },
        (true, true) => GlassBlurPalette {
            // Inactive Dark (`:backdrop`): visibly dimmer, flattened bloom and top rim.
            top_color: GlassPaletteRgba::new(0.18, 0.18, 0.20, 0.26),
            bottom_color: GlassPaletteRgba::new(0.15, 0.15, 0.17, 0.22),
            bloom_top: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.08),
            bloom_bottom: GlassPaletteRgba::new(0.50, 0.50, 0.54, 0.04),
            clear_white: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.0),
            specular_top: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.10),
            specular_bottom: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.0),
        },
        (false, false) => GlassBlurPalette {
            // Focused Light (`#942`): `#fbfbfb`/`#f2f7ff` cool bottom refraction, crisp white rim.
            top_color: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.52),
            bottom_color: GlassPaletteRgba::new(0.95, 0.97, 1.0, 0.36),
            bloom_top: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.48),
            bloom_bottom: GlassPaletteRgba::new(0.82, 0.88, 0.96, 0.20),
            clear_white: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.0),
            specular_top: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.85),
            specular_bottom: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.0),
        },
        (false, true) => GlassBlurPalette {
            // Inactive Light (`:backdrop`): muted neutral tint and reduced specular highlight.
            top_color: GlassPaletteRgba::new(0.94, 0.94, 0.96, 0.32),
            bottom_color: GlassPaletteRgba::new(0.91, 0.91, 0.93, 0.24),
            bloom_top: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.16),
            bloom_bottom: GlassPaletteRgba::new(0.88, 0.88, 0.90, 0.06),
            clear_white: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.0),
            specular_top: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.34),
            specular_bottom: GlassPaletteRgba::new(1.0, 1.0, 1.0, 0.0),
        },
    }
}

/// Layered specular highlight & graceful fallback CSS for static floating
/// Liquid Glass chrome and lightweight inline Photo Stack rims (`#679` / `#751`).
///
/// Recalibrated to `docs/ui-reference/liquid-glass-materials/README.md` (`#942`):
/// - Zero `backdrop-filter` / `GskGLShader` / `wgpu` / per-row blur rules.
/// - Light-only neutral drop shadows; Dark neutral chrome relies on `0.75px`
///   `white @ 0.24` top specular rims and `1px` hairlines.
/// - Explicit `:backdrop` inactive-window dimming rules.
/// - Inline Photo Stack badges inside `messages_box` receive crisp specular
///   CSS edge highlights ONLY (zero `gsk::BlurNode`).
pub const LIQUID_GLASS_CSS: &str = r#"
.mumbo-liquid-glass {
    background-clip: padding-box;
    transition: border-color 140ms ease-out, box-shadow 140ms ease-out;
}
.mumbo-dark .mumbo-liquid-glass-specular {
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.24), inset 0 -0.5px 0 rgba(255, 255, 255, 0.06);
}
.mumbo-dark .mumbo-liquid-glass-specular:backdrop {
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.08);
}
.mumbo-light .mumbo-liquid-glass-specular {
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 3px 8px rgba(0, 0, 0, 0.10);
}
.mumbo-light .mumbo-liquid-glass-specular:backdrop {
    border-color: rgba(0, 0, 0, 0.07);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.42), 0 1px 3px rgba(0, 0, 0, 0.04);
}

/* Software renderer frosted CSS fallback (zero gsk::BlurNode). */
.mumbo-dark .mumbo-liquid-glass-fallback {
    background-color: rgba(44, 44, 46, 0.86);
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.22);
}
.mumbo-dark .mumbo-liquid-glass-fallback:backdrop {
    background-color: rgba(38, 38, 40, 0.78);
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.08);
}
.mumbo-light .mumbo-liquid-glass-fallback {
    background-color: rgba(255, 255, 255, 0.90);
    border: 1px solid rgba(0, 0, 0, 0.09);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 2px 6px rgba(0, 0, 0, 0.08);
}
.mumbo-light .mumbo-liquid-glass-fallback:backdrop {
    background-color: rgba(242, 242, 245, 0.84);
    border-color: rgba(0, 0, 0, 0.07);
    box-shadow: none;
}

/* Reduced-motion / high-contrast / reduced-transparency solid fallback. */
.mumbo-dark .mumbo-liquid-glass-solid,
.mumbo-dark.mumbo-reduced-motion .mumbo-liquid-glass,
.mumbo-reduced-motion .mumbo-dark .mumbo-liquid-glass,
.mumbo-dark .mumbo-reduced-motion .mumbo-liquid-glass {
    background-color: #2c2c2e;
    border: 1px solid rgba(255, 255, 255, 0.24);
    box-shadow: none;
    transition: none;
}
.mumbo-dark .mumbo-liquid-glass-solid:backdrop {
    border-color: rgba(255, 255, 255, 0.14);
}
.mumbo-light .mumbo-liquid-glass-solid,
.mumbo-light.mumbo-reduced-motion .mumbo-liquid-glass,
.mumbo-reduced-motion .mumbo-light .mumbo-liquid-glass,
.mumbo-light .mumbo-reduced-motion .mumbo-liquid-glass {
    background-color: #ffffff;
    border: 1px solid rgba(0, 0, 0, 0.20);
    box-shadow: none;
    transition: none;
}
.mumbo-light .mumbo-liquid-glass-solid:backdrop {
    border-color: rgba(0, 0, 0, 0.12);
}

.mumbo-reduced-motion .mumbo-liquid-glass-specular {
    transition: none;
}

/* Glass surface wrapper draws GSK G2 squircle + BlurNode only; border/radius stay on the child. */
mumbo-glass-surface,
mumbo-glass-surface.mumbo-liquid-glass,
mumbo-glass-surface.mumbo-liquid-glass-specular,
mumbo-glass-surface.mumbo-liquid-glass-fallback,
mumbo-glass-surface.mumbo-liquid-glass-solid,
.mumbo-dark mumbo-glass-surface.mumbo-liquid-glass-specular,
.mumbo-light mumbo-glass-surface.mumbo-liquid-glass-specular,
.mumbo-dark mumbo-glass-surface.mumbo-liquid-glass-fallback,
.mumbo-light mumbo-glass-surface.mumbo-liquid-glass-fallback,
.mumbo-dark mumbo-glass-surface.mumbo-liquid-glass-solid,
.mumbo-light mumbo-glass-surface.mumbo-liquid-glass-solid,
.mumbo-dark.mumbo-reduced-motion mumbo-glass-surface.mumbo-liquid-glass,
.mumbo-light.mumbo-reduced-motion mumbo-glass-surface.mumbo-liquid-glass {
    background-color: transparent;
    border: none;
    box-shadow: none;
    padding: 0;
}

/* Static dialog / preferences surface specular rim (OS window chrome untouched). */
.mumbo-dark.mumbo-glass-dialog,
.mumbo-dark .mumbo-glass-dialog {
    background-color: rgba(31, 32, 32, 0.94);
    border-top: 1px solid rgba(255, 255, 255, 0.14);
}
.mumbo-dark.mumbo-glass-dialog:backdrop,
.mumbo-dark .mumbo-glass-dialog:backdrop {
    background-color: rgba(28, 28, 30, 0.92);
    border-top-color: rgba(255, 255, 255, 0.08);
}
.mumbo-light.mumbo-glass-dialog,
.mumbo-light .mumbo-glass-dialog {
    background-color: rgba(255, 255, 255, 0.95);
    border-top: 1px solid rgba(255, 255, 255, 0.85);
}
.mumbo-light.mumbo-glass-dialog:backdrop,
.mumbo-light .mumbo-glass-dialog:backdrop {
    background-color: rgba(245, 245, 247, 0.94);
    border-top-color: rgba(0, 0, 0, 0.06);
}

/* Floating popover body radii so specular rims match G2 squircle clipping. */
.mumbo-liquid-glass-popover,
.mumbo-profile-popover-body {
    border-radius: 14px;
}
.mumbo-dark .mumbo-liquid-glass-popover:backdrop,
.mumbo-dark .mumbo-profile-popover-body:backdrop {
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: none;
}
.mumbo-light .mumbo-liquid-glass-popover:backdrop,
.mumbo-light .mumbo-profile-popover-body:backdrop {
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}

/* Inline Photo Stack badges inside messages_box: pure CSS specular rim ONLY (zero gsk::BlurNode). */
.mumbo-stack-glass-pill {
    border: 0.75px solid rgba(255, 255, 255, 0.24);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.24), 0 1px 4px rgba(0, 0, 0, 0.24);
}
.mumbo-stack-glass-pill:backdrop {
    border-color: rgba(255, 255, 255, 0.14);
    box-shadow: 0 1px 2px rgba(0, 0, 0, 0.16);
}
.mumbo-stack-chevron-btn {
    border: 0.75px solid rgba(255, 255, 255, 0.24);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.24), 0 1px 4px rgba(0, 0, 0, 0.26);
}
.mumbo-stack-chevron-btn:backdrop {
    border-color: rgba(255, 255, 255, 0.14);
    box-shadow: 0 1px 2px rgba(0, 0, 0, 0.16);
}
.mumbo-dark .mumbo-stack-grid-pill {
    border: 0.75px solid rgba(255, 255, 255, 0.14);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.24);
}
.mumbo-dark .mumbo-stack-grid-pill:backdrop {
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: none;
}
.mumbo-light .mumbo-stack-grid-pill {
    border: 0.75px solid rgba(0, 0, 0, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 1px 3px rgba(0, 0, 0, 0.08);
}
.mumbo-light .mumbo-stack-grid-pill:backdrop {
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}
.mumbo-dark .mumbo-single-image-card {
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.14), 0 2px 6px rgba(0, 0, 0, 0.28);
}
.mumbo-dark .mumbo-stack-card {
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.14), 0 4px 10px rgba(0, 0, 0, 0.35);
}
.mumbo-light .mumbo-single-image-card {
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.62), 0 2px 6px rgba(0, 0, 0, 0.10);
}
.mumbo-light .mumbo-stack-card {
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.62), 0 4px 10px rgba(0, 0, 0, 0.14);
}
"#;

/// Scroll-edge fade band sizes re-exported from `chat_presentation`.
pub const GLASS_SCROLL_EDGE_BAND_PX: f64 = SCROLL_EDGE_FADE_BAND_PX;
pub const GLASS_SCROLL_EDGE_HORIZONTAL_BAND_PX: f64 = SCROLL_EDGE_HORIZONTAL_FADE_BAND_PX;

/// Quarter-circle cubic Bézier tangent handle ratio `4 * (sqrt(2) - 1) / 3`.
const CIRCLE_BEZIER_K: f64 = 0.552_284_749_830_793_6;

/// Exact G2 continuous corner control points normalized to `r = 1.0` with
/// corner vertex at `(0, 0)` and transition angle `theta = 25°`:
/// - Segment 1: `P0 = (reach, 0)` -> `P1 = (x1, 0)` -> `P2 = (x2, 0)` -> `P3 = (x3, y3)`
///   (`kappa(0) = 0.0`, `kappa(1) = -1.0`, exact G2 join to straight edge).
/// - Segment 2: `P3 = (x3, y3)` -> `P4 = (x4, y4)` -> `P5 = (y4, x4)` -> `P6 = (y3, x3)`
///   (40° circular shoulder arc with exact tangent continuity and `|kappa| ≈ 1.0`).
/// - Segment 3: exact mirror of Segment 1 across `u = v` to `(0, reach)`.
const SQUIRCLE_X1: f64 = 0.952_748_308_332_563_3;
const SQUIRCLE_X2: f64 = 0.778_305_337_357_060_1;
const SQUIRCLE_X3: f64 = 0.577_381_738_259_300_5;
const SQUIRCLE_Y3: f64 = 0.093_692_212_963_350_06;
const SQUIRCLE_X4: f64 = 0.364_306_384_018_309_9;
const SQUIRCLE_Y4: f64 = 0.193_050_882_410_013_14;

/// Exact 3-segment unit circle control points split at the same `theta = 25°`
/// transition angle (`k_side = (4/3) * tan(25°/4)`), enabling smooth linear
/// blending from circle (`reach = r`) to full G2 squircle (`reach = 1.52866 * r`)
/// while preserving `dot = 1.000000` tangent continuity at every blend factor.
const CIRCLE_SEG1_X1: f64 = 0.853_976_251_089_011_4;
const CIRCLE_SEG1_X2: f64 = 0.709_724_198_989_613_9;
const CIRCLE_SEG1_Y2: f64 = 0.031_979_910_025_727_72;

/// Classification determining whether a surface may use `gsk::BlurNode`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SurfaceRole {
    /// Stationary floating chrome outside virtualized scrolling lists (toolbar
    /// pill, composer capsule, welcome card, popovers, dialogs, scroll-edge fades).
    StaticChrome,
    /// Repeating item inside a scrolling list (`messages_box`, `channel_tree_box`).
    /// Always hard-denied [`MaterialTier::GskBlurGlass`].
    ScrollingRow,
}

/// Resolved rendering tier for a Mumbo Linux glass surface.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum MaterialTier {
    /// Native GTK4/GSK `gsk::BlurNode` + G2 squircle clip + specular CSS rim.
    GskBlurGlass,
    /// Translucent frosted CSS surface + specular border (zero `gsk::BlurNode`).
    FrostedCssFallback,
    /// High-contrast / reduced-motion / scrolling-row solid-tinted surface.
    SolidReducedMotionFallback,
}

impl MaterialTier {
    /// Whether this tier permits allocating a `gsk::BlurNode`.
    pub const fn allows_gsk_blur_node(self) -> bool {
        matches!(self, Self::GskBlurGlass)
    }

    /// Primary CSS class associated with this material tier.
    pub const fn css_class(self) -> &'static str {
        match self {
            Self::GskBlurGlass => "mumbo-liquid-glass",
            Self::FrostedCssFallback => "mumbo-liquid-glass-fallback",
            Self::SolidReducedMotionFallback => "mumbo-liquid-glass-solid",
        }
    }
}

/// Inputs used to deterministically resolve a [`MaterialTier`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct MaterialPolicyInput {
    pub animations_enabled: bool,
    pub is_software_renderer: bool,
    pub high_contrast_or_reduced_transparency: bool,
    pub surface_role: SurfaceRole,
}

/// Resolves the [`MaterialTier`] for a surface.
///
/// # Hard Invariant
/// [`SurfaceRole::ScrollingRow`] ALWAYS resolves to
/// [`MaterialTier::SolidReducedMotionFallback`] regardless of renderer or
/// animation preferences (preserving `#671` scroll performance).
pub const fn resolve_material_tier(input: MaterialPolicyInput) -> MaterialTier {
    match input.surface_role {
        SurfaceRole::ScrollingRow => MaterialTier::SolidReducedMotionFallback,
        SurfaceRole::StaticChrome => {
            if input.high_contrast_or_reduced_transparency || !input.animations_enabled {
                MaterialTier::SolidReducedMotionFallback
            } else if input.is_software_renderer {
                MaterialTier::FrostedCssFallback
            } else {
                MaterialTier::GskBlurGlass
            }
        }
    }
}

/// Returns `true` when a `GskRenderer` GType name represents a software or
/// non-GPU-accelerated renderer (e.g., `GskCairoRenderer`, `GskBroadwayRenderer`,
/// or Mesa `llvmpipe`/`softpipe`/`swrast` fallbacks).
///
/// Unknown/empty names conservatively return `true` so unrealized surfaces
/// never risk software-render stalls.
pub fn is_software_gsk_renderer_name(type_name: &str) -> bool {
    let trimmed = type_name.trim();
    if trimmed.is_empty() {
        return true;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.contains("cairo")
        || lower.contains("broadway")
        || lower.contains("llvmpipe")
        || lower.contains("softpipe")
        || lower.contains("swrast")
        || lower.contains("software")
    {
        return true;
    }
    !(lower.contains("glrenderer")
        || lower.contains("nglrenderer")
        || lower.contains("vulkanrenderer"))
}

/// Clamps a squircle corner radius safely into `[0.0, 0.5 * min(width, height)]`.
pub fn clamp_squircle_radius(width: f64, height: f64, radius: f64) -> f64 {
    if !width.is_finite() || !height.is_finite() || !radius.is_finite() {
        return 0.0;
    }
    if width <= 0.0 || height <= 0.0 || radius <= 0.0 {
        return 0.0;
    }
    let max_radius = 0.5 * width.min(height);
    radius.min(max_radius)
}

/// Clamps a GSK blur radius safely into `[0.0, MAX_GSK_BLUR_RADIUS_PX]`.
pub fn clamp_blur_radius(radius: f64) -> f64 {
    if !radius.is_finite() || radius <= 0.0 {
        return 0.0;
    }
    radius.min(MAX_GSK_BLUR_RADIUS_PX)
}

/// Computes the bounded blur radius for a scroll-edge overlay given its
/// `compute_scroll_edge_fade` opacity and policy inputs.
///
/// Returns strictly `0.0` at exact scroll edges (`fade_opacity <= 0.0`) or
/// whenever the resolved tier forbids `gsk::BlurNode`.
pub fn scroll_edge_blur_strength(fade_opacity: f64, policy: MaterialPolicyInput) -> f64 {
    if !fade_opacity.is_finite() || fade_opacity <= 0.0 {
        return 0.0;
    }
    if !resolve_material_tier(policy).allows_gsk_blur_node() {
        return 0.0;
    }
    clamp_blur_radius(SCROLL_EDGE_BLUR_RADIUS_PX * fade_opacity.clamp(0.0, 1.0))
}

/// Overscanned geometry & normalized gradient stop offsets for a scroll-edge
/// `gsk::BlurNode` pass so Gaussian feathering preserves full opacity at the
/// anchored edge (`y = 0` / `y = h` or `x = 0` / `x = w`) and never erodes
/// perpendicular borders inward.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct OverscannedScrollEdgeGeometry {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub grad_start: f64,
    pub grad_end: f64,
    /// Normalized stop offset (`0.0..=1.0`) where the solid plateau ends.
    pub plateau_stop: f64,
    /// Normalized stop offset (`plateau_stop..=1.0`) where fade reaches `0.0`.
    pub fade_end_stop: f64,
}

/// Computes overscanned fill bounds and 4-stop linear gradient geometry padded
/// by `blur_radius` on all 4 sides for a scroll-edge fade overlay.
///
/// Returns `None` for non-finite or non-positive widget dimensions.
pub fn overscanned_scroll_edge_geometry(
    width: f64,
    height: f64,
    is_vertical: bool,
    is_start: bool,
    blur_radius: f64,
) -> Option<OverscannedScrollEdgeGeometry> {
    if !width.is_finite() || !height.is_finite() || width <= 0.0 || height <= 0.0 {
        return None;
    }
    let pad = clamp_blur_radius(blur_radius);
    let span = if is_vertical { height } else { width };
    let total = span + 2.0 * pad;
    let plateau_stop = if total > 0.0 {
        (pad / total).clamp(0.0, 1.0)
    } else {
        0.0
    };
    let fade_end_stop = if total > 0.0 {
        ((pad + span) / total).clamp(plateau_stop, 1.0)
    } else {
        1.0
    };
    let (grad_start, grad_end) = if is_start {
        (-pad, span + pad)
    } else {
        (span + pad, -pad)
    };
    Some(OverscannedScrollEdgeGeometry {
        x: -pad,
        y: -pad,
        width: width + 2.0 * pad,
        height: height + 2.0 * pad,
        grad_start,
        grad_end,
        plateau_stop,
        fade_end_stop,
    })
}

/// 2D point used by the pure headless G2 squircle geometry builder.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Point2D {
    pub x: f64,
    pub y: f64,
}

/// Path command emitted by [`build_g2_squircle_path`].
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum SquircleCmd {
    MoveTo(Point2D),
    LineTo(Point2D),
    CubicTo {
        c1: Point2D,
        c2: Point2D,
        end: Point2D,
    },
    Close,
}

/// Single corner curve description in local normalized corner coordinates
/// (`(0, 0)` at the sharp rectangle vertex, edges extending along `+u` and `+v`).
#[derive(Debug, Clone, Copy)]
struct LocalCornerCurve {
    reach: f64,
    segments: [(Point2D, Point2D, Point2D); 3],
    use_single_circle_arc: bool,
    circle_arc: (Point2D, Point2D, Point2D),
}

fn lerp_f64(a: f64, b: f64, t: f64) -> f64 {
    a + (b - a) * t
}

fn compute_local_corner_curve(radius: f64, max_reach: f64) -> LocalCornerCurve {
    let target_reach = radius * CONTINUOUS_CORNER_MAX_REACH;
    let clamped_reach = target_reach.min(max_reach).max(radius);
    let blend = if target_reach > radius + 1e-9 {
        ((clamped_reach - radius) / (target_reach - radius)).clamp(0.0, 1.0)
    } else {
        0.0
    };

    // Exact quarter-circle cubic Bézier fallback when clamped strictly to `radius`
    // (e.g., 36x36 pill caps with r = 18).
    let k_r = radius * CIRCLE_BEZIER_K;
    let circle_arc = (
        Point2D {
            x: radius - k_r,
            y: 0.0,
        },
        Point2D {
            x: 0.0,
            y: radius - k_r,
        },
        Point2D { x: 0.0, y: radius },
    );

    if blend <= 1e-6 {
        return LocalCornerCurve {
            reach: radius,
            segments: [circle_arc; 3],
            use_single_circle_arc: true,
            circle_arc,
        };
    }

    // Smoothly blend control points `p1..p8` proportionally from the 3-segment
    // unit circle (`blend = 0.0`) to the exact G2 squircle (`blend = 1.0`).
    // Both endpoints share the same `P3` tangent ray, keeping exact G1 tangent
    // continuity (`dot = 1.0`) and smooth curvature across narrow bands like
    // `108x38, r = 18`.
    let r = radius;
    let p1x = lerp_f64(CIRCLE_SEG1_X1, SQUIRCLE_X1, blend);
    let p2x = lerp_f64(CIRCLE_SEG1_X2, SQUIRCLE_X2, blend);
    let p2y = lerp_f64(CIRCLE_SEG1_Y2, 0.0, blend);

    let p1 = Point2D { x: r * p1x, y: 0.0 };
    let p2 = Point2D {
        x: r * p2x,
        y: r * p2y,
    };
    let p3 = Point2D {
        x: r * SQUIRCLE_X3,
        y: r * SQUIRCLE_Y3,
    };
    let p4 = Point2D {
        x: r * SQUIRCLE_X4,
        y: r * SQUIRCLE_Y4,
    };
    let p5 = Point2D {
        x: r * SQUIRCLE_Y4,
        y: r * SQUIRCLE_X4,
    };
    let p6 = Point2D {
        x: r * SQUIRCLE_Y3,
        y: r * SQUIRCLE_X3,
    };
    let p7 = Point2D {
        x: r * p2y,
        y: r * p2x,
    };
    let p8 = Point2D { x: 0.0, y: r * p1x };
    let p9 = Point2D {
        x: 0.0,
        y: clamped_reach,
    };

    LocalCornerCurve {
        reach: clamped_reach,
        segments: [(p1, p2, p3), (p4, p5, p6), (p7, p8, p9)],
        use_single_circle_arc: false,
        circle_arc,
    }
}

/// Builds a closed clockwise G2 continuous superellipse (squircle) path for a
/// rectangle of size `(width, height)` with uniform corner `radius`.
///
/// Guarantees:
/// - Empty `Vec` for non-finite or non-positive `width` / `height`.
/// - Clean axis-aligned rectangle when clamped `radius <= 1e-6`.
/// - All points and Bézier control points lie strictly within `[0, width] × [0, height]`.
/// - Exact 4-way horizontal, vertical, and 180° rotational symmetry.
/// - Smooth fallback to exact circular arcs on tight pill/circle bounds.
pub fn build_g2_squircle_path(width: f64, height: f64, radius: f64) -> Vec<SquircleCmd> {
    if !width.is_finite() || !height.is_finite() || width <= 0.0 || height <= 0.0 {
        return Vec::new();
    }
    let r = clamp_squircle_radius(width, height, radius);
    if r <= 1e-6 {
        return vec![
            SquircleCmd::MoveTo(Point2D { x: 0.0, y: 0.0 }),
            SquircleCmd::LineTo(Point2D { x: width, y: 0.0 }),
            SquircleCmd::LineTo(Point2D {
                x: width,
                y: height,
            }),
            SquircleCmd::LineTo(Point2D { x: 0.0, y: height }),
            SquircleCmd::Close,
        ];
    }

    let max_reach = 0.5 * width.min(height);
    let curve = compute_local_corner_curve(r, max_reach);
    let reach = curve.reach;

    let mut cmds = Vec::with_capacity(if curve.use_single_circle_arc { 10 } else { 18 });

    // Start on the top edge after the top-left corner and walk clockwise.
    cmds.push(SquircleCmd::MoveTo(Point2D { x: reach, y: 0.0 }));

    // Helper mapping local corner (u, v) where u walks back from the corner
    // vertex along the incoming edge and v walks away along the outgoing edge.
    let emit_corner = |cmds: &mut Vec<SquircleCmd>, map: fn(f64, f64, f64, f64) -> Point2D| {
        if curve.use_single_circle_arc {
            let (c1, c2, end) = curve.circle_arc;
            cmds.push(SquircleCmd::CubicTo {
                c1: map(c1.x, c1.y, width, height),
                c2: map(c2.x, c2.y, width, height),
                end: map(end.x, end.y, width, height),
            });
        } else {
            for (c1, c2, end) in curve.segments {
                cmds.push(SquircleCmd::CubicTo {
                    c1: map(c1.x, c1.y, width, height),
                    c2: map(c2.x, c2.y, width, height),
                    end: map(end.x, end.y, width, height),
                });
            }
        }
    };

    // Top edge -> Top-right corner
    cmds.push(SquircleCmd::LineTo(Point2D {
        x: width - reach,
        y: 0.0,
    }));
    emit_corner(&mut cmds, |u, v, w, _h| Point2D { x: w - u, y: v });

    // Right edge -> Bottom-right corner
    cmds.push(SquircleCmd::LineTo(Point2D {
        x: width,
        y: height - reach,
    }));
    emit_corner(&mut cmds, |u, v, w, h| Point2D { x: w - v, y: h - u });

    // Bottom edge -> Bottom-left corner
    cmds.push(SquircleCmd::LineTo(Point2D {
        x: reach,
        y: height,
    }));
    emit_corner(&mut cmds, |u, v, _w, h| Point2D { x: u, y: h - v });

    // Left edge -> Top-left corner
    cmds.push(SquircleCmd::LineTo(Point2D { x: 0.0, y: reach }));
    emit_corner(&mut cmds, |u, v, _w, _h| Point2D { x: v, y: u });

    cmds.push(SquircleCmd::Close);
    cmds
}

// ---------------------------------------------------------------------------
// Native GTK4 / GSK Liquid Glass helpers (`#[cfg(feature = "gui")]`)
// ---------------------------------------------------------------------------

#[cfg(feature = "gui")]
pub use gui::*;

#[cfg(feature = "gui")]
mod gui {
    use std::cell::{Cell, RefCell};
    use std::rc::Rc;

    use adw::prelude::*;
    use adw::subclass::prelude::*;
    use gtk4 as gtk;
    use gtk4::{gdk, glib, graphene, gsk};
    use libadwaita as adw;

    use super::{
        build_g2_squircle_path, clamp_blur_radius, clamp_squircle_radius, glass_blur_palette,
        is_software_gsk_renderer_name, overscanned_scroll_edge_geometry, resolve_material_tier,
        scroll_edge_blur_strength, GlassPaletteRgba, MaterialPolicyInput, MaterialTier,
        SquircleCmd, SurfaceRole,
    };

    fn to_gdk_rgba(c: GlassPaletteRgba) -> gdk::RGBA {
        gdk::RGBA::new(c.r, c.g, c.b, c.a)
    }

    /// Returns `true` when the runtime GTK4 library is version 4.14 or newer.
    pub fn is_gtk_4_14_or_later() -> bool {
        let major = gtk::major_version();
        let minor = gtk::minor_version();
        major > 4 || (major == 4 && minor >= 14)
    }

    /// Detects whether `widget`'s native `GskRenderer` is software-backed.
    ///
    /// Conservatively returns `true` before realization so initial frames
    /// never risk stalls on unknown renderers.
    pub fn detect_software_renderer<W: IsA<gtk::Widget>>(widget: &W) -> bool {
        let Some(renderer) = widget.native().and_then(|n| n.renderer()) else {
            return true;
        };
        is_software_gsk_renderer_name(renderer.type_().name())
    }

    /// Returns whether libadwaita high-contrast mode is currently enabled.
    pub fn detect_high_contrast() -> bool {
        adw::StyleManager::default().is_high_contrast()
    }

    /// Resolves whether dark mode applies to `widget`, respecting explicit
    /// `.mumbo-dark` / `.mumbo-light` root overrides before falling back to
    /// `adw::StyleManager::default().is_dark()`.
    pub fn detect_is_dark<W: IsA<gtk::Widget>>(widget: &W) -> bool {
        widget
            .root()
            .map(|r| r.upcast::<gtk::Widget>())
            .map(|w| {
                if w.has_css_class("mumbo-dark") {
                    true
                } else if w.has_css_class("mumbo-light") {
                    false
                } else {
                    adw::StyleManager::default().is_dark()
                }
            })
            .unwrap_or_else(|| adw::StyleManager::default().is_dark())
    }

    /// Builds a [`MaterialPolicyInput`] from live GTK4/libadwaita state.
    pub fn widget_material_policy<W: IsA<gtk::Widget>>(
        widget: &W,
        animations_enabled: bool,
        surface_role: SurfaceRole,
    ) -> MaterialPolicyInput {
        MaterialPolicyInput {
            animations_enabled,
            is_software_renderer: detect_software_renderer(widget),
            high_contrast_or_reduced_transparency: detect_high_contrast(),
            surface_role,
        }
    }

    /// Resolves the live [`MaterialTier`] for `widget`.
    pub fn resolve_widget_material_tier<W: IsA<gtk::Widget>>(
        widget: &W,
        animations_enabled: bool,
        surface_role: SurfaceRole,
    ) -> MaterialTier {
        resolve_material_tier(widget_material_policy(
            widget,
            animations_enabled,
            surface_role,
        ))
    }

    /// Synchronizes Liquid Glass CSS classes on `widget` based on live policy.
    /// Hard-denies `.mumbo-liquid-glass` on [`SurfaceRole::ScrollingRow`].
    pub fn sync_liquid_glass_classes<W: IsA<gtk::Widget>>(
        widget: &W,
        animations_enabled: bool,
        surface_role: SurfaceRole,
    ) {
        let tier = resolve_widget_material_tier(widget, animations_enabled, surface_role);
        widget.remove_css_class("mumbo-liquid-glass");
        widget.remove_css_class("mumbo-liquid-glass-fallback");
        widget.remove_css_class("mumbo-liquid-glass-solid");
        widget.add_css_class(tier.css_class());

        match surface_role {
            SurfaceRole::StaticChrome => {
                if matches!(tier, MaterialTier::GskBlurGlass) {
                    widget.add_css_class("mumbo-liquid-glass-specular");
                } else {
                    widget.remove_css_class("mumbo-liquid-glass-specular");
                }
            }
            SurfaceRole::ScrollingRow => {
                widget.remove_css_class("mumbo-liquid-glass-specular");
            }
        }
    }

    /// Pushes a G2 continuous superellipse clip onto `snapshot` using
    /// `gsk::PathBuilder` on GTK 4.14+, falling back safely to
    /// `gsk::RoundedRect` on GTK 4.12 or degenerate radii.
    ///
    /// Returns `true` when a clip was pushed (caller must invoke `snapshot.pop()`).
    pub fn apply_g2_squircle_clip(
        snapshot: &gtk::Snapshot,
        width: f32,
        height: f32,
        radius: f32,
    ) -> bool {
        if !width.is_finite() || !height.is_finite() || width <= 0.0 || height <= 0.0 {
            return false;
        }
        let r = clamp_squircle_radius(f64::from(width), f64::from(height), f64::from(radius));

        if is_gtk_4_14_or_later() {
            let cmds = build_g2_squircle_path(f64::from(width), f64::from(height), r);
            if !cmds.is_empty() {
                let builder = gsk::PathBuilder::new();
                for cmd in cmds {
                    match cmd {
                        SquircleCmd::MoveTo(p) => builder.move_to(p.x as f32, p.y as f32),
                        SquircleCmd::LineTo(p) => builder.line_to(p.x as f32, p.y as f32),
                        SquircleCmd::CubicTo { c1, c2, end } => builder.cubic_to(
                            c1.x as f32,
                            c1.y as f32,
                            c2.x as f32,
                            c2.y as f32,
                            end.x as f32,
                            end.y as f32,
                        ),
                        SquircleCmd::Close => builder.close(),
                    }
                }
                let path = builder.to_path();
                snapshot.push_fill(&path, gsk::FillRule::Winding);
                return true;
            }
        }

        // Safe GTK 4.12 fallback using `gsk::RoundedRect`.
        let bounds = graphene::Rect::new(0.0, 0.0, width, height);
        let rr = gsk::RoundedRect::from_rect(bounds, r as f32);
        snapshot.push_rounded_clip(&rr);
        true
    }

    /// Appends a bounded `gsk::BlurNode` glass backing layer clipped to a G2
    /// continuous squircle plus a crisp top specular rim highlight.
    ///
    /// Note: GTK4/GSK4 does not provide a native compositor backdrop-readback
    /// render node, so `gsk::BlurNode` diffuses an overscanned frosted
    /// translucent wash combined with interior top/bottom luminous highlight
    /// sheen inside the G2 squircle clip. Foreground child text/icons are
    /// snapshotted afterward and remain razor sharp.
    ///
    /// Strictly a no-op when `tier` forbids `gsk::BlurNode` or bounds are degenerate.
    pub fn append_bounded_blur_glass_layer(
        snapshot: &gtk::Snapshot,
        width: f32,
        height: f32,
        radius: f32,
        blur_radius: f32,
        is_dark: bool,
        tier: MaterialTier,
    ) {
        append_bounded_blur_glass_layer_with_backdrop(
            snapshot,
            width,
            height,
            radius,
            blur_radius,
            is_dark,
            false,
            tier,
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub fn append_bounded_blur_glass_layer_with_backdrop(
        snapshot: &gtk::Snapshot,
        width: f32,
        height: f32,
        radius: f32,
        blur_radius: f32,
        is_dark: bool,
        is_backdrop: bool,
        tier: MaterialTier,
    ) {
        if !tier.allows_gsk_blur_node() {
            return;
        }
        let clamped_blur = clamp_blur_radius(f64::from(blur_radius)) as f32;
        if clamped_blur <= 0.0 {
            return;
        }
        if !apply_g2_squircle_clip(snapshot, width, height, radius) {
            return;
        }

        let pad = clamped_blur;
        let total_h = height + 2.0 * pad;
        let padded_bounds = graphene::Rect::new(-pad, -pad, width + 2.0 * pad, total_h);
        let top_stop = (pad / total_h).clamp(0.0, 1.0);
        let bottom_stop = ((pad + height) / total_h).clamp(top_stop, 1.0);
        let padded_start = graphene::Point::new(0.0, -pad);
        let padded_end = graphene::Point::new(0.0, height + pad);
        let start = graphene::Point::new(0.0, 0.0);

        let palette = glass_blur_palette(is_dark, is_backdrop);
        let top_color = to_gdk_rgba(palette.top_color);
        let bottom_color = to_gdk_rgba(palette.bottom_color);
        let bloom_top = to_gdk_rgba(palette.bloom_top);
        let bloom_bottom = to_gdk_rgba(palette.bloom_bottom);
        let clear_white = to_gdk_rgba(palette.clear_white);
        let specular_top = to_gdk_rgba(palette.specular_top);
        let specular_bottom = to_gdk_rgba(palette.specular_bottom);

        // Overscan the base translucent fill by `pad = clamped_blur` on all 4
        // sides so edges never erode inward against transparent space, and layer
        // interior top/bottom luminous sheen gradients inside the child snapshot
        // so `gsk::BlurNode` produces smooth diffused depth & ambient bloom.
        let inner = gtk::Snapshot::new();
        let tint_stops = [
            gsk::ColorStop::new(0.0, top_color),
            gsk::ColorStop::new(top_stop, top_color),
            gsk::ColorStop::new(bottom_stop, bottom_color),
            gsk::ColorStop::new(1.0, bottom_color),
        ];
        inner.append_linear_gradient(&padded_bounds, &padded_start, &padded_end, &tint_stops);

        let bloom_h = (height * 0.42).clamp(2.0, 28.0);
        let top_bloom_bounds = graphene::Rect::new(-pad, -pad, width + 2.0 * pad, bloom_h + pad);
        let top_bloom_stops = [
            gsk::ColorStop::new(0.0, bloom_top),
            gsk::ColorStop::new(1.0, clear_white),
        ];
        inner.append_linear_gradient(
            &top_bloom_bounds,
            &graphene::Point::new(0.0, 0.0),
            &graphene::Point::new(0.0, bloom_h),
            &top_bloom_stops,
        );

        let bot_bloom_h = (height * 0.30).clamp(2.0, 20.0);
        let bot_bloom_y = (height - bot_bloom_h).max(0.0);
        let bot_bloom_bounds =
            graphene::Rect::new(-pad, bot_bloom_y, width + 2.0 * pad, bot_bloom_h + pad);
        let bot_bloom_stops = [
            gsk::ColorStop::new(0.0, bloom_bottom),
            gsk::ColorStop::new(1.0, clear_white),
        ];
        inner.append_linear_gradient(
            &bot_bloom_bounds,
            &graphene::Point::new(0.0, height),
            &graphene::Point::new(0.0, bot_bloom_y),
            &bot_bloom_stops,
        );

        if let Some(child_node) = inner.to_node() {
            let blur_node = gsk::BlurNode::new(&child_node, clamped_blur);
            snapshot.append_node(&blur_node);
        }

        // Crisp unblurred top specular rim inside the G2 squircle clip.
        let sheen_h = (height * 0.24).clamp(1.0, 14.0);
        let sheen_bounds = graphene::Rect::new(0.0, 0.0, width, sheen_h);
        let sheen_end = graphene::Point::new(0.0, sheen_h);
        let sheen_stops = [
            gsk::ColorStop::new(0.0, specular_top),
            gsk::ColorStop::new(1.0, specular_bottom),
        ];
        snapshot.append_linear_gradient(&sheen_bounds, &start, &sheen_end, &sheen_stops);

        snapshot.pop();
    }

    mod imp {
        use super::*;

        pub struct MumboGlassSurface {
            pub corner_radius: Cell<f32>,
            pub blur_radius: Cell<f32>,
            pub animations_enabled: Cell<bool>,
            pub style_child: Cell<bool>,
        }

        impl Default for MumboGlassSurface {
            fn default() -> Self {
                Self {
                    corner_radius: Cell::new(super::super::DEFAULT_GLASS_CORNER_RADIUS as f32),
                    blur_radius: Cell::new(super::super::TIER1_BLUR_RADIUS_PX as f32),
                    animations_enabled: Cell::new(true),
                    style_child: Cell::new(true),
                }
            }
        }

        #[glib::object_subclass]
        impl ObjectSubclass for MumboGlassSurface {
            const NAME: &'static str = "MumboGlassSurface";
            type Type = super::MumboGlassSurface;
            type ParentType = adw::Bin;

            fn class_init(klass: &mut Self::Class) {
                klass.set_css_name("mumbo-glass-surface");
            }
        }

        impl ObjectImpl for MumboGlassSurface {}

        impl WidgetImpl for MumboGlassSurface {
            fn snapshot(&self, snapshot: &gtk::Snapshot) {
                let widget = self.obj();
                let w = widget.width() as f32;
                let h = widget.height() as f32;
                let anim_on = self.animations_enabled.get();
                let tier =
                    resolve_widget_material_tier(&*widget, anim_on, SurfaceRole::StaticChrome);
                if tier.allows_gsk_blur_node() && w > 0.0 && h > 0.0 {
                    let is_dark = detect_is_dark(&*widget);
                    let is_backdrop = widget.state_flags().contains(gtk::StateFlags::BACKDROP);
                    append_bounded_blur_glass_layer_with_backdrop(
                        snapshot,
                        w,
                        h,
                        self.corner_radius.get(),
                        self.blur_radius.get(),
                        is_dark,
                        is_backdrop,
                        tier,
                    );
                }
                self.parent_snapshot(snapshot);
            }
        }

        impl BinImpl for MumboGlassSurface {}
    }

    glib::wrapper! {
        /// Lightweight `adw::Bin` wrapper applying G2 continuous squircle
        /// clipping and bounded `gsk::BlurNode` glass backing strictly to
        /// static floating chrome (never scrolling rows).
        pub struct MumboGlassSurface(ObjectSubclass<imp::MumboGlassSurface>)
            @extends adw::Bin, gtk::Widget,
            @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
    }

    impl MumboGlassSurface {
        /// Creates a new glass surface wrapping `child` with bounded blur and
        /// synchronized Liquid Glass CSS classes on `child`.
        pub fn new(child: &impl IsA<gtk::Widget>, corner_radius: f64, blur_radius: f64) -> Self {
            Self::build_with_style_flag(child, corner_radius, blur_radius, true)
        }

        /// Creates a backdrop-only glass surface wrapping `child` without
        /// applying border/fill CSS classes to `child` (used when an outer
        /// container owns the border radius and visibility state).
        pub fn new_inner(
            child: &impl IsA<gtk::Widget>,
            corner_radius: f64,
            blur_radius: f64,
        ) -> Self {
            Self::build_with_style_flag(child, corner_radius, blur_radius, false)
        }

        fn build_with_style_flag(
            child: &impl IsA<gtk::Widget>,
            corner_radius: f64,
            blur_radius: f64,
            style_child: bool,
        ) -> Self {
            let obj: Self = glib::Object::new();
            let imp = obj.imp();
            imp.corner_radius.set(corner_radius.max(0.0) as f32);
            imp.blur_radius.set(clamp_blur_radius(blur_radius) as f32);
            imp.style_child.set(style_child);
            let anim_on = gtk::Settings::default()
                .map(|s| s.is_gtk_enable_animations())
                .unwrap_or(true);
            imp.animations_enabled.set(anim_on);
            obj.set_child(Some(child));
            if style_child {
                sync_liquid_glass_classes(child, anim_on, SurfaceRole::StaticChrome);
            }
            obj.connect_realize(|surface| {
                surface.sync_animations(surface.imp().animations_enabled.get());
            });
            obj
        }

        /// Updates the live animation flag, resyncs fallback CSS classes on the
        /// wrapped child chrome (when enabled), and queues a redraw so
        /// reduced-motion or high-contrast toggles take effect immediately.
        pub fn sync_animations(&self, enabled: bool) {
            let imp = self.imp();
            imp.animations_enabled.set(enabled);
            if imp.style_child.get() {
                if let Some(child) = self.child() {
                    sync_liquid_glass_classes(&child, enabled, SurfaceRole::StaticChrome);
                }
            }
            self.queue_draw();
        }
    }

    /// Orientation for [`MumboScrollEdgeWidget`].
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum GlassScrollEdgeAxis {
        Vertical,
        Horizontal,
    }

    type ScrollEdgeStrengthFn = Rc<dyn Fn() -> f64>;

    mod edge_imp {
        use super::*;

        pub struct MumboScrollEdgeWidget {
            pub axis: Cell<GlassScrollEdgeAxis>,
            pub is_start: Cell<bool>,
            pub strength_fn: RefCell<Option<ScrollEdgeStrengthFn>>,
        }

        impl Default for MumboScrollEdgeWidget {
            fn default() -> Self {
                Self {
                    axis: Cell::new(GlassScrollEdgeAxis::Vertical),
                    is_start: Cell::new(true),
                    strength_fn: RefCell::new(None),
                }
            }
        }

        #[glib::object_subclass]
        impl ObjectSubclass for MumboScrollEdgeWidget {
            const NAME: &'static str = "MumboScrollEdgeWidget";
            type Type = super::MumboScrollEdgeWidget;
            type ParentType = gtk::Widget;
        }

        impl ObjectImpl for MumboScrollEdgeWidget {}

        impl WidgetImpl for MumboScrollEdgeWidget {
            fn snapshot(&self, snapshot: &gtk::Snapshot) {
                let widget = self.obj();
                let w = widget.width() as f32;
                let h = widget.height() as f32;
                if w <= 0.0 || h <= 0.0 {
                    return;
                }
                // Clone the Rc before calling so no RefCell borrow is held across GTK calls.
                let strength_cb = self.strength_fn.borrow().clone();
                let Some(cb) = strength_cb else {
                    return;
                };
                let strength = cb();
                if !strength.is_finite() || strength <= 0.0 {
                    return;
                }

                let is_dark = detect_is_dark(&*widget);
                let (r, g, b) = if is_dark {
                    (0.118_f32, 0.118_f32, 0.118_f32)
                } else {
                    (0.961_f32, 0.961_f32, 0.969_f32)
                };
                let alpha = (0.88 * strength.clamp(0.0, 1.0)) as f32;
                let bounds = graphene::Rect::new(0.0, 0.0, w, h);
                let axis = self.axis.get();
                let is_start = self.is_start.get();
                let (start, end) = match (axis, is_start) {
                    (GlassScrollEdgeAxis::Vertical, true) => {
                        (graphene::Point::new(0.0, 0.0), graphene::Point::new(0.0, h))
                    }
                    (GlassScrollEdgeAxis::Vertical, false) => {
                        (graphene::Point::new(0.0, h), graphene::Point::new(0.0, 0.0))
                    }
                    (GlassScrollEdgeAxis::Horizontal, true) => {
                        (graphene::Point::new(0.0, 0.0), graphene::Point::new(w, 0.0))
                    }
                    (GlassScrollEdgeAxis::Horizontal, false) => {
                        (graphene::Point::new(w, 0.0), graphene::Point::new(0.0, 0.0))
                    }
                };
                let stops = [
                    gsk::ColorStop::new(0.0, gdk::RGBA::new(r, g, b, alpha)),
                    gsk::ColorStop::new(1.0, gdk::RGBA::new(r, g, b, 0.0)),
                ];

                let anim_on = gtk::Settings::default()
                    .map(|s| s.is_gtk_enable_animations())
                    .unwrap_or(true);
                let policy = widget_material_policy(&*widget, anim_on, SurfaceRole::StaticChrome);
                let blur_radius = scroll_edge_blur_strength(strength, policy) as f32;

                if blur_radius > 0.0 {
                    let is_vertical = matches!(axis, GlassScrollEdgeAxis::Vertical);
                    if let Some(geo) = overscanned_scroll_edge_geometry(
                        f64::from(w),
                        f64::from(h),
                        is_vertical,
                        is_start,
                        f64::from(blur_radius),
                    ) {
                        let padded_bounds = graphene::Rect::new(
                            geo.x as f32,
                            geo.y as f32,
                            geo.width as f32,
                            geo.height as f32,
                        );
                        let (pad_start, pad_end) = if is_vertical {
                            (
                                graphene::Point::new(0.0, geo.grad_start as f32),
                                graphene::Point::new(0.0, geo.grad_end as f32),
                            )
                        } else {
                            (
                                graphene::Point::new(geo.grad_start as f32, 0.0),
                                graphene::Point::new(geo.grad_end as f32, 0.0),
                            )
                        };
                        let solid = gdk::RGBA::new(r, g, b, alpha);
                        let clear = gdk::RGBA::new(r, g, b, 0.0);
                        let padded_stops = [
                            gsk::ColorStop::new(0.0, solid),
                            gsk::ColorStop::new(geo.plateau_stop as f32, solid),
                            gsk::ColorStop::new(geo.fade_end_stop as f32, clear),
                            gsk::ColorStop::new(1.0, clear),
                        ];
                        snapshot.push_clip(&bounds);
                        let inner = gtk::Snapshot::new();
                        inner.append_linear_gradient(
                            &padded_bounds,
                            &pad_start,
                            &pad_end,
                            &padded_stops,
                        );
                        if let Some(child_node) = inner.to_node() {
                            let blur_node = gsk::BlurNode::new(&child_node, blur_radius);
                            snapshot.append_node(&blur_node);
                        }
                        snapshot.pop();
                    } else {
                        snapshot.append_linear_gradient(&bounds, &start, &end, &stops);
                    }
                } else {
                    snapshot.append_linear_gradient(&bounds, &start, &end, &stops);
                }
            }
        }
    }

    glib::wrapper! {
        /// Zero-input-target overlay widget rendering soft scroll-edge fade bands
        /// with optional bounded `gsk::BlurNode` when hardware-accelerated and
        /// animations are enabled.
        pub struct MumboScrollEdgeWidget(ObjectSubclass<edge_imp::MumboScrollEdgeWidget>)
            @extends gtk::Widget,
            @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
    }

    impl MumboScrollEdgeWidget {
        pub fn new(
            axis: GlassScrollEdgeAxis,
            is_start: bool,
            band_px: i32,
            strength_fn: ScrollEdgeStrengthFn,
        ) -> Self {
            let obj: Self = glib::Object::new();
            let imp = obj.imp();
            imp.axis.set(axis);
            imp.is_start.set(is_start);
            *imp.strength_fn.borrow_mut() = Some(strength_fn);
            obj.set_can_target(false);
            obj.set_focusable(false);
            match axis {
                GlassScrollEdgeAxis::Vertical => {
                    obj.set_size_request(-1, band_px.max(1));
                    obj.set_hexpand(true);
                    obj.set_valign(if is_start {
                        gtk::Align::Start
                    } else {
                        gtk::Align::End
                    });
                }
                GlassScrollEdgeAxis::Horizontal => {
                    obj.set_size_request(band_px.max(1), -1);
                    obj.set_vexpand(true);
                    obj.set_halign(if is_start {
                        gtk::Align::Start
                    } else {
                        gtk::Align::End
                    });
                }
            }
            obj
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn collect_points(cmds: &[SquircleCmd]) -> Vec<Point2D> {
        let mut pts = Vec::new();
        for cmd in cmds {
            match *cmd {
                SquircleCmd::MoveTo(p) | SquircleCmd::LineTo(p) => pts.push(p),
                SquircleCmd::CubicTo { c1, c2, end } => {
                    pts.push(c1);
                    pts.push(c2);
                    pts.push(end);
                }
                SquircleCmd::Close => {}
            }
        }
        pts
    }

    fn contains_point_approx(pts: &[Point2D], target: Point2D, tol: f64) -> bool {
        pts.iter()
            .any(|p| (p.x - target.x).abs() <= tol && (p.y - target.y).abs() <= tol)
    }

    #[test]
    fn scrolling_row_always_hard_denies_gsk_blur_glass() {
        for animations_enabled in [false, true] {
            for is_software_renderer in [false, true] {
                for high_contrast_or_reduced_transparency in [false, true] {
                    let tier = resolve_material_tier(MaterialPolicyInput {
                        animations_enabled,
                        is_software_renderer,
                        high_contrast_or_reduced_transparency,
                        surface_role: SurfaceRole::ScrollingRow,
                    });
                    assert_eq!(tier, MaterialTier::SolidReducedMotionFallback);
                    assert!(!tier.allows_gsk_blur_node());
                    assert_eq!(tier.css_class(), "mumbo-liquid-glass-solid");
                }
            }
        }
    }

    #[test]
    fn static_chrome_tier_matrix() {
        // Best case: hardware renderer + animations + standard contrast -> GskBlurGlass.
        let full = resolve_material_tier(MaterialPolicyInput {
            animations_enabled: true,
            is_software_renderer: false,
            high_contrast_or_reduced_transparency: false,
            surface_role: SurfaceRole::StaticChrome,
        });
        assert_eq!(full, MaterialTier::GskBlurGlass);
        assert!(full.allows_gsk_blur_node());
        assert_eq!(full.css_class(), "mumbo-liquid-glass");

        // Software renderer -> FrostedCssFallback (no BlurNode).
        let sw = resolve_material_tier(MaterialPolicyInput {
            animations_enabled: true,
            is_software_renderer: true,
            high_contrast_or_reduced_transparency: false,
            surface_role: SurfaceRole::StaticChrome,
        });
        assert_eq!(sw, MaterialTier::FrostedCssFallback);
        assert!(!sw.allows_gsk_blur_node());
        assert_eq!(sw.css_class(), "mumbo-liquid-glass-fallback");

        // Reduced motion -> SolidReducedMotionFallback.
        let rm = resolve_material_tier(MaterialPolicyInput {
            animations_enabled: false,
            is_software_renderer: false,
            high_contrast_or_reduced_transparency: false,
            surface_role: SurfaceRole::StaticChrome,
        });
        assert_eq!(rm, MaterialTier::SolidReducedMotionFallback);
        assert!(!rm.allows_gsk_blur_node());

        // High contrast / reduced transparency -> SolidReducedMotionFallback even on GPU.
        let hc = resolve_material_tier(MaterialPolicyInput {
            animations_enabled: true,
            is_software_renderer: false,
            high_contrast_or_reduced_transparency: true,
            surface_role: SurfaceRole::StaticChrome,
        });
        assert_eq!(hc, MaterialTier::SolidReducedMotionFallback);
        assert!(!hc.allows_gsk_blur_node());

        // Combined software + high contrast / reduced motion -> SolidReducedMotionFallback.
        let both = resolve_material_tier(MaterialPolicyInput {
            animations_enabled: false,
            is_software_renderer: true,
            high_contrast_or_reduced_transparency: true,
            surface_role: SurfaceRole::StaticChrome,
        });
        assert_eq!(both, MaterialTier::SolidReducedMotionFallback);
    }

    #[test]
    fn software_renderer_name_detection() {
        assert!(is_software_gsk_renderer_name(""));
        assert!(is_software_gsk_renderer_name("   "));
        assert!(is_software_gsk_renderer_name("GskCairoRenderer"));
        assert!(is_software_gsk_renderer_name("GskBroadwayRenderer"));
        assert!(is_software_gsk_renderer_name("llvmpipe (LLVM 17)"));
        assert!(is_software_gsk_renderer_name("softpipe"));
        assert!(is_software_gsk_renderer_name("swrast"));
        assert!(is_software_gsk_renderer_name("UnknownFutureRenderer"));

        assert!(!is_software_gsk_renderer_name("GskGLRenderer"));
        assert!(!is_software_gsk_renderer_name("GskNglRenderer"));
        assert!(!is_software_gsk_renderer_name("GskVulkanRenderer"));
    }

    #[test]
    fn scroll_edge_blur_respects_edge_and_fallbacks() {
        let gpu = MaterialPolicyInput {
            animations_enabled: true,
            is_software_renderer: false,
            high_contrast_or_reduced_transparency: false,
            surface_role: SurfaceRole::StaticChrome,
        };
        assert_eq!(scroll_edge_blur_strength(0.0, gpu), 0.0);
        assert_eq!(scroll_edge_blur_strength(-0.5, gpu), 0.0);
        assert_eq!(scroll_edge_blur_strength(f64::NAN, gpu), 0.0);
        assert!((scroll_edge_blur_strength(1.0, gpu) - SCROLL_EDGE_BLUR_RADIUS_PX).abs() < 1e-9);
        assert!(
            (scroll_edge_blur_strength(0.5, gpu) - SCROLL_EDGE_BLUR_RADIUS_PX * 0.5).abs() < 1e-9
        );
        // Overshoot clamps cleanly to `SCROLL_EDGE_BLUR_RADIUS_PX`.
        assert_eq!(
            scroll_edge_blur_strength(2.5, gpu),
            SCROLL_EDGE_BLUR_RADIUS_PX
        );

        let sw = MaterialPolicyInput {
            is_software_renderer: true,
            ..gpu
        };
        assert_eq!(scroll_edge_blur_strength(1.0, sw), 0.0);

        let rm = MaterialPolicyInput {
            animations_enabled: false,
            ..gpu
        };
        assert_eq!(scroll_edge_blur_strength(1.0, rm), 0.0);

        let row = MaterialPolicyInput {
            surface_role: SurfaceRole::ScrollingRow,
            ..gpu
        };
        assert_eq!(scroll_edge_blur_strength(1.0, row), 0.0);
    }

    #[test]
    fn squircle_geometry_degenerate_and_clamping() {
        assert!(build_g2_squircle_path(0.0, 100.0, 18.0).is_empty());
        assert!(build_g2_squircle_path(100.0, 0.0, 18.0).is_empty());
        assert!(build_g2_squircle_path(-10.0, 100.0, 18.0).is_empty());
        assert!(build_g2_squircle_path(f64::NAN, 100.0, 18.0).is_empty());
        assert!(build_g2_squircle_path(100.0, f64::INFINITY, 18.0).is_empty());

        assert_eq!(clamp_squircle_radius(100.0, 36.0, 999.0), 18.0);
        assert_eq!(clamp_squircle_radius(100.0, 36.0, -5.0), 0.0);
        assert_eq!(clamp_squircle_radius(100.0, 36.0, f64::NAN), 0.0);
        assert_eq!(clamp_blur_radius(f64::NAN), 0.0);
        assert_eq!(clamp_blur_radius(-4.0), 0.0);
        assert_eq!(clamp_blur_radius(120.0), MAX_GSK_BLUR_RADIUS_PX);

        // Zero / negative radius produces a clean axis-aligned rectangle.
        let rect = build_g2_squircle_path(80.0, 40.0, 0.0);
        assert_eq!(rect.len(), 5);
        assert!(matches!(rect.first(), Some(SquircleCmd::MoveTo(_))));
        assert!(matches!(rect.last(), Some(SquircleCmd::Close)));
    }

    #[test]
    fn squircle_geometry_bounds_symmetry_and_zero_nans() {
        let cases = [
            (240.0, 120.0, 18.0),
            (300.0, 200.0, 27.0),
            (108.0, 36.0, 18.0), // 3-button toolbar pill (circular cap fallback)
            (1.0, 1.0, 0.5),
            (0.01, 0.01, 0.002),
            (100.0, 500.0, 22.0),
        ];
        for (w, h, r) in cases {
            let cmds = build_g2_squircle_path(w, h, r);
            assert!(!cmds.is_empty(), "empty path for ({w}, {h}, {r})");
            assert!(matches!(cmds.first(), Some(SquircleCmd::MoveTo(_))));
            assert!(matches!(cmds.last(), Some(SquircleCmd::Close)));

            let pts = collect_points(&cmds);
            for p in &pts {
                assert!(
                    p.x.is_finite() && p.y.is_finite(),
                    "non-finite point: {p:?}"
                );
                assert!(
                    p.x >= -1e-9 && p.x <= w + 1e-9 && p.y >= -1e-9 && p.y <= h + 1e-9,
                    "point out of bounds [{w}x{h}]: {p:?}"
                );
            }

            // Exact 4-way reflection & 180° rotational symmetry.
            for p in &pts {
                let mx = Point2D { x: w - p.x, y: p.y };
                let my = Point2D { x: p.x, y: h - p.y };
                let rot = Point2D {
                    x: w - p.x,
                    y: h - p.y,
                };
                assert!(
                    contains_point_approx(&pts, mx, 1e-9),
                    "missing X mirror for {p:?} in ({w}x{h}, r={r})"
                );
                assert!(
                    contains_point_approx(&pts, my, 1e-9),
                    "missing Y mirror for {p:?} in ({w}x{h}, r={r})"
                );
                assert!(
                    contains_point_approx(&pts, rot, 1e-9),
                    "missing 180° mirror for {p:?} in ({w}x{h}, r={r})"
                );
            }
        }
    }

    #[test]
    fn squircle_uses_g2_three_segment_path_when_room_allows() {
        // Large card with r = 18 easily fits reach = 18 * 1.52866 ≈ 27.52.
        let cmds = build_g2_squircle_path(240.0, 120.0, 18.0);
        let cubic_count = cmds
            .iter()
            .filter(|c| matches!(c, SquircleCmd::CubicTo { .. }))
            .count();
        assert_eq!(cubic_count, 12, "expected 4 corners * 3 G2 cubic segments");

        // Tight 36px-tall pill with r = 18 cleanly uses 4 circular quarter-arcs.
        let pill = build_g2_squircle_path(108.0, 36.0, 18.0);
        let pill_cubics = pill
            .iter()
            .filter(|c| matches!(c, SquircleCmd::CubicTo { .. }))
            .count();
        assert_eq!(
            pill_cubics, 4,
            "expected 4 circular cap arcs for tight pill"
        );
    }

    #[test]
    fn squircle_intermediate_blend_stays_g1_smooth_and_in_bounds() {
        // `108x38, r = 18` sits strictly inside `radius < max_reach < 1.52866 * radius`
        // (max_reach = 19.0, target_reach ≈ 27.516).
        let (w, h, r) = (108.0, 38.0, 18.0);
        let cmds = build_g2_squircle_path(w, h, r);
        let cubics: Vec<(Point2D, Point2D, Point2D)> = cmds
            .iter()
            .filter_map(|c| match *c {
                SquircleCmd::CubicTo { c1, c2, end } => Some((c1, c2, end)),
                _ => None,
            })
            .collect();
        assert_eq!(
            cubics.len(),
            12,
            "expected 4 corners * 3 blended cubic segments"
        );

        // Verify all points stay inside `[0, w] x [0, h]` and finite.
        for p in collect_points(&cmds) {
            assert!(p.x.is_finite() && p.y.is_finite());
            assert!(p.x >= -1e-9 && p.x <= w + 1e-9);
            assert!(p.y >= -1e-9 && p.y <= h + 1e-9);
        }

        // Verify exact G1 tangent continuity at the top-right shoulder join
        // (segment 0 end -> segment 1 start) and mirror symmetry.
        let (_s0_c1, s0_c2, s0_end) = cubics[0];
        let (s1_c1, _s1_c2, _s1_end) = cubics[1];
        let t_in_x = s0_end.x - s0_c2.x;
        let t_in_y = s0_end.y - s0_c2.y;
        let t_out_x = s1_c1.x - s0_end.x;
        let t_out_y = s1_c1.y - s0_end.y;
        let len_in = (t_in_x * t_in_x + t_in_y * t_in_y).sqrt();
        let len_out = (t_out_x * t_out_x + t_out_y * t_out_y).sqrt();
        assert!(len_in > 1e-6 && len_out > 1e-6);
        let dot = (t_in_x * t_out_x + t_in_y * t_out_y) / (len_in * len_out);
        assert!(
            (dot - 1.0).abs() < 1e-9,
            "expected exact G1 tangent join, got dot={dot}"
        );
    }

    #[test]
    fn overscanned_scroll_edge_geometry_preserves_edges() {
        assert!(overscanned_scroll_edge_geometry(0.0, 24.0, true, true, 10.0).is_none());
        assert!(overscanned_scroll_edge_geometry(100.0, f64::NAN, true, true, 10.0).is_none());

        let vs = overscanned_scroll_edge_geometry(320.0, 24.0, true, true, 10.0).unwrap();
        assert_eq!(vs.x, -10.0);
        assert_eq!(vs.y, -10.0);
        assert_eq!(vs.width, 340.0);
        assert_eq!(vs.height, 44.0);
        assert_eq!(vs.grad_start, -10.0);
        assert_eq!(vs.grad_end, 34.0);
        assert!((vs.plateau_stop - 10.0 / 44.0).abs() < 1e-12);
        assert!((vs.fade_end_stop - 34.0 / 44.0).abs() < 1e-12);

        let ve = overscanned_scroll_edge_geometry(320.0, 24.0, true, false, 10.0).unwrap();
        assert_eq!(ve.grad_start, 34.0);
        assert_eq!(ve.grad_end, -10.0);
        assert!((ve.plateau_stop - 10.0 / 44.0).abs() < 1e-12);
        assert!((ve.fade_end_stop - 34.0 / 44.0).abs() < 1e-12);

        let hs = overscanned_scroll_edge_geometry(20.0, 100.0, false, true, 10.0).unwrap();
        assert_eq!(hs.width, 40.0);
        assert_eq!(hs.height, 120.0);
        assert_eq!(hs.grad_start, -10.0);
        assert_eq!(hs.grad_end, 30.0);
        assert!((hs.plateau_stop - 10.0 / 40.0).abs() < 1e-12);
        assert!((hs.fade_end_stop - 30.0 / 40.0).abs() < 1e-12);

        let he = overscanned_scroll_edge_geometry(20.0, 100.0, false, false, 10.0).unwrap();
        assert_eq!(he.width, 40.0);
        assert_eq!(he.height, 120.0);
        assert_eq!(he.grad_start, 30.0);
        assert_eq!(he.grad_end, -10.0);
        assert!((he.plateau_stop - 10.0 / 40.0).abs() < 1e-12);
        assert!((he.fade_end_stop - 30.0 / 40.0).abs() < 1e-12);

        // Overshoot blur radius clamps cleanly to MAX_GSK_BLUR_RADIUS_PX.
        let clamped = overscanned_scroll_edge_geometry(200.0, 24.0, true, true, 99.0).unwrap();
        assert_eq!(clamped.x, -MAX_GSK_BLUR_RADIUS_PX);
        assert_eq!(clamped.height, 24.0 + 2.0 * MAX_GSK_BLUR_RADIUS_PX);
    }

    #[test]
    fn liquid_glass_palette_and_css_match_focused_benchmark_and_backdrop() {
        assert_eq!(COMPOSER_CAPSULE_CORNER_RADIUS, 18.0);
        assert_eq!(AUDIO_PILL_CORNER_RADIUS, 18.0);
        assert_eq!(TIER1_BLUR_RADIUS_PX, 22.0);
        assert_eq!(TIER2_BLUR_RADIUS_PX, 18.0);

        for is_dark in [false, true] {
            let active = glass_blur_palette(is_dark, false);
            let backdrop = glass_blur_palette(is_dark, true);
            for color in [
                active.top_color,
                active.bottom_color,
                active.bloom_top,
                active.bloom_bottom,
                active.specular_top,
                backdrop.top_color,
                backdrop.bottom_color,
                backdrop.bloom_top,
                backdrop.bloom_bottom,
                backdrop.specular_top,
            ] {
                for ch in [color.r, color.g, color.b, color.a] {
                    assert!((0.0..=1.0).contains(&ch), "RGBA out of range: {color:?}");
                }
            }
            assert!(active.top_color.a > backdrop.top_color.a);
            assert!(active.specular_top.a > backdrop.specular_top.a);
            assert!(active.bloom_top.a > backdrop.bloom_top.a);
        }

        // Specular CSS and `:backdrop` rules.
        for selector in [
            ".mumbo-dark .mumbo-liquid-glass-specular:backdrop",
            ".mumbo-light .mumbo-liquid-glass-specular:backdrop",
            ".mumbo-dark .mumbo-liquid-glass-fallback:backdrop",
            ".mumbo-light .mumbo-liquid-glass-fallback:backdrop",
            ".mumbo-dark .mumbo-liquid-glass-solid:backdrop",
            ".mumbo-light .mumbo-liquid-glass-solid:backdrop",
            ".mumbo-dark.mumbo-glass-dialog:backdrop",
            ".mumbo-light.mumbo-glass-dialog:backdrop",
            ".mumbo-stack-glass-pill:backdrop",
            ".mumbo-stack-chevron-btn:backdrop",
            ".mumbo-dark .mumbo-stack-grid-pill:backdrop",
            ".mumbo-light .mumbo-stack-grid-pill:backdrop",
        ] {
            assert!(
                LIQUID_GLASS_CSS.contains(selector),
                "missing backdrop selector {selector} in LIQUID_GLASS_CSS"
            );
        }

        // Dark neutral specular rim must have zero outer drop shadow and 0.75px specular edge.
        let dark_spec_start = LIQUID_GLASS_CSS
            .find(".mumbo-dark .mumbo-liquid-glass-specular {")
            .unwrap();
        let dark_spec_end = LIQUID_GLASS_CSS[dark_spec_start..].find('}').unwrap();
        let dark_spec_rule = &LIQUID_GLASS_CSS[dark_spec_start..=dark_spec_start + dark_spec_end];
        assert!(dark_spec_rule.contains("inset 0 0.75px 0 rgba(255, 255, 255, 0.24)"));
        assert!(!dark_spec_rule.contains("0 3px 8px"));

        assert!(LIQUID_GLASS_CSS.contains("0.75px solid rgba(255, 255, 255, 0.24)"));
        assert!(LIQUID_GLASS_CSS.contains("0 2px 6px rgba(0, 0, 0, 0.28)"));
        assert!(LIQUID_GLASS_CSS.contains("0 4px 10px rgba(0, 0, 0, 0.35)"));

        // Zero forbidden APIs inside CSS payload.
        for forbidden in [
            "GskGLShader",
            "GLShaderNode",
            "backdrop-filter",
            "wgpu",
            "tiny-skia",
            "femtovg",
        ] {
            assert!(
                !LIQUID_GLASS_CSS.contains(forbidden),
                "forbidden token {forbidden} found in LIQUID_GLASS_CSS"
            );
        }
    }
}
