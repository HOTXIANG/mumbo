//! Headless, zero-dependency `org.kde.StatusNotifierItem` `IconPixmap` renderer
//! and cache for the Linux desktop client.
//!
//! Replicates the canonical 5-state NeoMumble speaking person silhouette tokens
//! from `docs/ui-reference/tray-speaking-indicator/README.md` (permitted under
//! the narrow OS-level system tray chrome exception in `docs/UI_DESIGN_RULES.md`):
//! - `Speaking`: `#34C759` luminous green person silhouette with soft radial glow
//! - `Muted`: `#FF9500` orange person silhouette with bottom-right `mic.slash.fill` badge
//! - `Deafened`: `#FF3B30` red person silhouette with bottom-right `speaker.slash.fill` badge
//! - `Idle`: neutral monochrome `#8E8E8E` person silhouette (readable on Light & Dark panels)
//! - `Disconnected`: neutral monochrome person silhouette dimmed to `0.45` alpha
//!
//! Output follows the Freedesktop/KDE `StatusNotifierItem` `IconPixmap` wire
//! format (`a(iiay)`): `(width, height, bytes)` with big-endian network-byte-order
//! premultiplied ARGB32 (`[A, R, G, B]` per pixel, length `width * height * 4`).
//!
//! This module deliberately imports no `gtk4` / `libadwaita` crates so it
//! compiles and runs offline unit tests under `--no-default-features`.

use std::sync::OnceLock;

use crate::state::TrayVoiceStatus;

/// One `org.kde.StatusNotifierItem` `IconPixmap` entry: `(width, height, argb32_be_bytes)`.
pub type IconPixmapEntry = (i32, i32, Vec<u8>);

/// Logical 1× tray canvas size in points/pixels (matches Apple `MumboTrayIconRenderer`).
pub const TRAY_ICON_SIZE_1X: u32 = 22;
/// 2× HiDPI tray canvas size in pixels.
pub const TRAY_ICON_SIZE_2X: u32 = 44;

const BASE_CANVAS_PT: f32 = 22.0;
const SUPERSAMPLE: usize = 4;

const SPEAKING_RGB: (u8, u8, u8) = (0x34, 0xC7, 0x59);
const MUTED_RGB: (u8, u8, u8) = (0xFF, 0x95, 0x00);
const DEAFENED_RGB: (u8, u8, u8) = (0xFF, 0x3B, 0x30);
/// Balanced neutral monochrome gray (`R == G == B`) legible on both Light and Dark panels.
const NEUTRAL_RGB: (u8, u8, u8) = (0x8E, 0x8E, 0x8E);

const DISCONNECTED_ALPHA: f32 = 0.45;
/// Outer glow metrics matching `MumboTrayIconRenderer` (`shadowBlurRadius = 3.2 pt`,
/// `sigma ≈ radius / 2.0`, `opacity = 0.72`).
const OUTER_GLOW_SIGMA_PT: f32 = 1.6;
const OUTER_GLOW_OPACITY: f32 = 0.72;
/// Inner glow metrics matching `MumboTrayIconRenderer` (`shadowBlurRadius = 1.4 pt`,
/// `sigma ≈ radius / 2.0`, `opacity = 0.50`).
const INNER_GLOW_SIGMA_PT: f32 = 0.7;
const INNER_GLOW_OPACITY: f32 = 0.50;

/// Center nudge for badged states (`Muted` / `Deafened`) converted from macOS
/// bottom-left `(-1.0, +0.5)` pt to top-left Y-down `(-1.0, -0.5)` pt.
const BADGED_CENTER_PT: (f32, f32) = (10.0, 10.5);
const UNBADGED_CENTER_PT: (f32, f32) = (11.0, 11.0);
/// Bottom-right badge center aligned to the `22 × 22` pt canvas grid (near
/// macOS bottom-left `(15.6, 6.2)` pt -> top-left Y-down `(15.6, 15.8)` pt).
const BADGE_CENTER_PT: (f32, f32) = (15.5, 15.5);
const BADGE_KNOCKOUT_RADIUS_PT: f32 = 4.35;

/// Returns cached `22×22` (1×) and `44×44` (2× HiDPI) `IconPixmap` buffers for
/// `status`. Each state is rasterized once into a `OnceLock` and reused across
/// all subsequent D-Bus property reads with zero rasterization work.
pub fn icon_pixmap(status: TrayVoiceStatus) -> &'static [IconPixmapEntry] {
    static DEAFENED: OnceLock<Vec<IconPixmapEntry>> = OnceLock::new();
    static MUTED: OnceLock<Vec<IconPixmapEntry>> = OnceLock::new();
    static SPEAKING: OnceLock<Vec<IconPixmapEntry>> = OnceLock::new();
    static IDLE: OnceLock<Vec<IconPixmapEntry>> = OnceLock::new();
    static DISCONNECTED: OnceLock<Vec<IconPixmapEntry>> = OnceLock::new();

    let slot = match status {
        TrayVoiceStatus::Deafened => &DEAFENED,
        TrayVoiceStatus::Muted => &MUTED,
        TrayVoiceStatus::Speaking => &SPEAKING,
        TrayVoiceStatus::Idle => &IDLE,
        TrayVoiceStatus::Disconnected => &DISCONNECTED,
    };
    slot.get_or_init(|| {
        vec![
            render_icon_pixmap_at(status, TRAY_ICON_SIZE_1X),
            render_icon_pixmap_at(status, TRAY_ICON_SIZE_2X),
        ]
    })
    .as_slice()
}

/// Renders a single square `size × size` big-endian premultiplied ARGB32
/// `IconPixmap` entry for `status`.
pub fn render_icon_pixmap_at(status: TrayVoiceStatus, size: u32) -> IconPixmapEntry {
    let dim = size as usize;
    let inv_scale = BASE_CANVAS_PT / dim as f32;
    let (rgb, center, base_alpha, badge) = match status {
        TrayVoiceStatus::Speaking => (SPEAKING_RGB, UNBADGED_CENTER_PT, 1.0, BadgeKind::None),
        TrayVoiceStatus::Muted => (MUTED_RGB, BADGED_CENTER_PT, 1.0, BadgeKind::Muted),
        TrayVoiceStatus::Deafened => (DEAFENED_RGB, BADGED_CENTER_PT, 1.0, BadgeKind::Deafened),
        TrayVoiceStatus::Idle => (NEUTRAL_RGB, UNBADGED_CENTER_PT, 1.0, BadgeKind::None),
        TrayVoiceStatus::Disconnected => (
            NEUTRAL_RGB,
            UNBADGED_CENTER_PT,
            DISCONNECTED_ALPHA,
            BadgeKind::None,
        ),
    };

    let silhouette = sample_coverage(dim, inv_scale, |x, y| {
        in_person_silhouette(x, y, center.0, center.1)
    });

    let alpha_mask: Vec<f32> = match status {
        TrayVoiceStatus::Speaking => {
            let scale = dim as f32 / BASE_CANVAS_PT;
            let outer = gaussian_blur_alpha(&silhouette, dim, OUTER_GLOW_SIGMA_PT * scale);
            let inner = gaussian_blur_alpha(&silhouette, dim, INNER_GLOW_SIGMA_PT * scale);
            silhouette
                .iter()
                .zip(outer.iter().zip(inner.iter()))
                .map(|(&fg, (&o, &i))| {
                    let a_out = (o * OUTER_GLOW_OPACITY).clamp(0.0, 1.0);
                    let a_in = (i * INNER_GLOW_OPACITY).clamp(0.0, 1.0);
                    let a_glow = a_in + a_out * (1.0 - a_in);
                    (fg + a_glow * (1.0 - fg)).clamp(0.0, 1.0)
                })
                .collect()
        }
        TrayVoiceStatus::Muted | TrayVoiceStatus::Deafened => {
            let knockout = sample_coverage(dim, inv_scale, |x, y| {
                (x - BADGE_CENTER_PT.0).hypot(y - BADGE_CENTER_PT.1) <= BADGE_KNOCKOUT_RADIUS_PT
            });
            let badge_cov = sample_coverage(dim, inv_scale, |x, y| match badge {
                BadgeKind::Muted => in_mic_slash_badge(x, y, BADGE_CENTER_PT.0, BADGE_CENTER_PT.1),
                BadgeKind::Deafened => {
                    in_speaker_slash_badge(x, y, BADGE_CENTER_PT.0, BADGE_CENTER_PT.1)
                }
                BadgeKind::None => false,
            });
            silhouette
                .iter()
                .zip(knockout.iter().zip(badge_cov.iter()))
                .map(|(&fg, (&cut, &b))| {
                    // Transparent knockout moat around the badge lets the live panel show through.
                    let cleared = fg * (1.0 - cut);
                    (b + cleared * (1.0 - b)).clamp(0.0, 1.0)
                })
                .collect()
        }
        TrayVoiceStatus::Idle | TrayVoiceStatus::Disconnected => silhouette
            .into_iter()
            .map(|fg| (fg * base_alpha).clamp(0.0, 1.0))
            .collect(),
    };

    let mut bytes = Vec::with_capacity(dim * dim * 4);
    for alpha in alpha_mask {
        bytes.extend_from_slice(&encode_premultiplied_argb(rgb, alpha));
    }
    (size as i32, size as i32, bytes)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum BadgeKind {
    None,
    Muted,
    Deafened,
}

fn sample_coverage<F>(dim: usize, inv_scale: f32, inside: F) -> Vec<f32>
where
    F: Fn(f32, f32) -> bool,
{
    let inv_sub = 1.0 / SUPERSAMPLE as f32;
    let inv_total = 1.0 / (SUPERSAMPLE * SUPERSAMPLE) as f32;
    let mut out = vec![0.0_f32; dim * dim];
    for py in 0..dim {
        for px in 0..dim {
            let mut hits = 0usize;
            for sy in 0..SUPERSAMPLE {
                let y = (py as f32 + (sy as f32 + 0.5) * inv_sub) * inv_scale;
                for sx in 0..SUPERSAMPLE {
                    let x = (px as f32 + (sx as f32 + 0.5) * inv_sub) * inv_scale;
                    if inside(x, y) {
                        hits += 1;
                    }
                }
            }
            out[py * dim + px] = hits as f32 * inv_total;
        }
    }
    out
}

/// Filled `person.fill` silhouette in normalized `22 × 22` pt top-left coordinates.
fn in_person_silhouette(px: f32, py: f32, cx: f32, cy: f32) -> bool {
    let head_r = 2.85_f32;
    let head_cy = cy - 3.30;
    if (px - cx).hypot(py - head_cy) <= head_r {
        return true;
    }

    let x = (px - cx).abs();
    let half_w = 5.55_f32;
    let top_y = cy + 0.35;
    let bottom_y = cy + 5.85;
    let corner_r = 1.25_f32;
    let shoulder_cy = bottom_y - corner_r;

    if py < top_y || py > bottom_y || x > half_w {
        return false;
    }
    if py <= shoulder_cy {
        let nx = x / half_w;
        let ny = (shoulder_cy - py) / (shoulder_cy - top_y);
        nx.powf(2.2) + ny.powi(2) <= 1.0
    } else {
        let flat_hx = half_w - corner_r;
        x <= flat_hx || (x - flat_hx).hypot(py - shoulder_cy) <= corner_r
    }
}

/// Geometric `mic.slash.fill` badge centered at `(bx, by)` in normalized pt coordinates.
fn in_mic_slash_badge(px: f32, py: f32, bx: f32, by: f32) -> bool {
    let slash_d = sd_segment(px, py, bx - 2.8, by - 2.8, bx + 2.8, by + 2.8);
    if slash_d <= 0.62 {
        return true;
    }
    if slash_d <= 1.02 {
        return false;
    }

    // Microphone capsule body.
    if sd_rounded_box(px, py, bx, by - 0.95, 1.25, 2.00, 1.25) <= 0.0 {
        return true;
    }
    // U-shaped cradle arc wrapping the capsule bottom.
    if py >= by - 0.85 && ((px - bx).hypot(py - (by - 0.55)) - 1.95).abs() <= 0.48 {
        return true;
    }
    // Stand stem and base foot.
    if sd_segment(px, py, bx, by + 1.35, bx, by + 2.75) <= 0.48 {
        return true;
    }
    sd_segment(px, py, bx - 1.35, by + 2.75, bx + 1.35, by + 2.75) <= 0.48
}

/// Geometric `speaker.slash.fill` badge centered at `(bx, by)` in normalized pt coordinates.
fn in_speaker_slash_badge(px: f32, py: f32, bx: f32, by: f32) -> bool {
    let slash_d = sd_segment(px, py, bx - 2.8, by - 2.8, bx + 2.8, by + 2.8);
    if slash_d <= 0.62 {
        return true;
    }
    if slash_d <= 1.02 {
        return false;
    }

    // Rear speaker enclosure box.
    if px >= bx - 2.75 && px <= bx - 0.65 && (py - by).abs() <= 1.35 {
        return true;
    }
    // Flared forward speaker cone trapezoid.
    let cone_x0 = bx - 0.85;
    let cone_x1 = bx + 1.85;
    if px >= cone_x0 && px <= cone_x1 {
        let t = (px - cone_x0) / (cone_x1 - cone_x0);
        let half_h = 1.35 + t * 1.75;
        return (py - by).abs() <= half_h;
    }
    false
}

fn sd_rounded_box(px: f32, py: f32, cx: f32, cy: f32, hx: f32, hy: f32, radius: f32) -> f32 {
    let qx = (px - cx).abs() - hx + radius;
    let qy = (py - cy).abs() - hy + radius;
    qx.max(0.0).hypot(qy.max(0.0)) + qx.max(qy).min(0.0) - radius
}

fn sd_segment(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
    let pax = px - ax;
    let pay = py - ay;
    let bax = bx - ax;
    let bay = by - ay;
    let denom = bax * bax + bay * bay;
    let h = if denom > 0.0 {
        ((pax * bax + pay * bay) / denom).clamp(0.0, 1.0)
    } else {
        0.0
    };
    (pax - bax * h).hypot(pay - bay * h)
}

fn gaussian_blur_alpha(src: &[f32], size: usize, sigma: f32) -> Vec<f32> {
    if sigma <= 0.0 {
        return src.to_vec();
    }
    let radius = (sigma * 3.0).ceil() as isize;
    let mut kernel = Vec::with_capacity((radius * 2 + 1) as usize);
    let mut sum = 0.0_f32;
    let denom = 2.0 * sigma * sigma;
    for i in -radius..=radius {
        let x = i as f32;
        let w = (-(x * x) / denom).exp();
        kernel.push(w);
        sum += w;
    }
    for w in &mut kernel {
        *w /= sum;
    }

    let mut horiz = vec![0.0_f32; size * size];
    for y in 0..size {
        for x in 0..size {
            let mut acc = 0.0_f32;
            for (k_idx, &w) in kernel.iter().enumerate() {
                let sx = x as isize + (k_idx as isize - radius);
                if sx >= 0 && sx < size as isize {
                    acc += src[y * size + sx as usize] * w;
                }
            }
            horiz[y * size + x] = acc;
        }
    }

    let mut out = vec![0.0_f32; size * size];
    for y in 0..size {
        for x in 0..size {
            let mut acc = 0.0_f32;
            for (k_idx, &w) in kernel.iter().enumerate() {
                let sy = y as isize + (k_idx as isize - radius);
                if sy >= 0 && sy < size as isize {
                    acc += horiz[sy as usize * size + x] * w;
                }
            }
            out[y * size + x] = acc;
        }
    }
    out
}

fn encode_premultiplied_argb(rgb: (u8, u8, u8), alpha_f: f32) -> [u8; 4] {
    let a = (alpha_f.clamp(0.0, 1.0) * 255.0).round() as u8;
    if a == 0 {
        return [0, 0, 0, 0];
    }
    let af = u32::from(a);
    let r = (u32::from(rgb.0) * af + 127) / 255;
    let g = (u32::from(rgb.1) * af + 127) / 255;
    let b = (u32::from(rgb.2) * af + 127) / 255;
    [a, r as u8, g as u8, b as u8]
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALL_STATES: [TrayVoiceStatus; 5] = [
        TrayVoiceStatus::Deafened,
        TrayVoiceStatus::Muted,
        TrayVoiceStatus::Speaking,
        TrayVoiceStatus::Idle,
        TrayVoiceStatus::Disconnected,
    ];

    fn pixel_at(entry: &IconPixmapEntry, x: usize, y: usize) -> [u8; 4] {
        let w = entry.0 as usize;
        let idx = (y * w + x) * 4;
        [
            entry.2[idx],
            entry.2[idx + 1],
            entry.2[idx + 2],
            entry.2[idx + 3],
        ]
    }

    fn count_opaque(entry: &IconPixmapEntry) -> usize {
        entry
            .2
            .as_chunks::<4>()
            .0
            .iter()
            .filter(|p| p[0] > 0)
            .count()
    }

    #[test]
    fn caches_both_1x_and_2x_big_endian_argb32_for_all_states() {
        for status in ALL_STATES {
            let first = icon_pixmap(status);
            let second = icon_pixmap(status);
            assert!(
                std::ptr::eq(first, second),
                "expected cached slice pointer reuse for {status:?}"
            );
            assert_eq!(first.len(), 2);
            assert_eq!((first[0].0, first[0].1), (22, 22));
            assert_eq!(first[0].2.len(), 22 * 22 * 4);
            assert_eq!((first[1].0, first[1].1), (44, 44));
            assert_eq!(first[1].2.len(), 44 * 44 * 4);

            for entry in first {
                let coverage = count_opaque(entry);
                let total_pixels = (entry.0 * entry.1) as usize;
                assert!(
                    coverage > total_pixels / 10 && coverage < total_pixels,
                    "unexpected silhouette coverage {coverage}/{total_pixels} for {status:?}"
                );
                // Premultiplied ARGB32 invariant: RGB channels never exceed A.
                for px in entry.2.as_chunks::<4>().0 {
                    assert!(
                        px[1] <= px[0] && px[2] <= px[0] && px[3] <= px[0],
                        "non-premultiplied ARGB pixel {px:?} for {status:?}"
                    );
                }
            }
        }
    }

    #[test]
    fn speaking_renders_34c759_silhouette_and_soft_radial_glow() {
        let entries = icon_pixmap(TrayVoiceStatus::Speaking);
        let idle_entries = icon_pixmap(TrayVoiceStatus::Idle);
        for (speaking, idle) in entries.iter().zip(idle_entries.iter()) {
            let size = speaking.0 as usize;
            let scale = size / 22;
            // Solid head interior pixel must be exact [A=255, R=0x34, G=0xC7, B=0x59].
            let head_px = pixel_at(speaking, 11 * scale, 8 * scale);
            assert_eq!(head_px, [0xFF, 0x34, 0xC7, 0x59]);

            // Soft radial glow extends cleanly outside the Idle silhouette in green.
            let mut glow_pixels = 0usize;
            for px_pair in speaking
                .2
                .as_chunks::<4>()
                .0
                .iter()
                .zip(idle.2.as_chunks::<4>().0.iter())
            {
                let (sp, id) = px_pair;
                if id[0] == 0 && sp[0] > 0 && sp[0] < 0xFF {
                    assert!(
                        sp[2] > sp[1] && sp[2] > sp[3],
                        "expected green-dominant glow pixel, got {sp:?}"
                    );
                    glow_pixels += 1;
                }
            }
            assert!(
                glow_pixels > 20 * scale * scale,
                "expected soft radial glow halo for {size}x{size}, got {glow_pixels} px"
            );
        }
    }

    #[test]
    fn muted_and_deafened_render_distinct_badges_with_semantic_colors() {
        let muted = icon_pixmap(TrayVoiceStatus::Muted);
        let deafened = icon_pixmap(TrayVoiceStatus::Deafened);

        for (m, d) in muted.iter().zip(deafened.iter()) {
            let size = m.0 as usize;
            let scale = size / 22;

            // Badged silhouette head interior (shifted left/up to balance badge).
            assert_eq!(pixel_at(m, 10 * scale, 7 * scale), [0xFF, 0xFF, 0x95, 0x00]);
            assert_eq!(pixel_at(d, 10 * scale, 7 * scale), [0xFF, 0xFF, 0x3B, 0x30]);

            // Inspect bottom-right badge region for exact semantic colors and distinct shapes.
            let mut muted_badge_hits = 0usize;
            let mut deafened_badge_hits = 0usize;
            let mut shape_diffs = 0usize;
            for y in (12 * scale)..size {
                for x in (12 * scale)..size {
                    let mp = pixel_at(m, x, y);
                    let dp = pixel_at(d, x, y);
                    if mp == [0xFF, 0xFF, 0x95, 0x00] {
                        muted_badge_hits += 1;
                    }
                    if dp == [0xFF, 0xFF, 0x3B, 0x30] {
                        deafened_badge_hits += 1;
                    }
                    if (mp[0] > 128) != (dp[0] > 128) {
                        shape_diffs += 1;
                    }
                }
            }
            assert!(
                muted_badge_hits > 0,
                "missing opaque #FF9500 pixels in muted badge region ({size}x{size})"
            );
            assert!(
                deafened_badge_hits > 0,
                "missing opaque #FF3B30 pixels in deafened badge region ({size}x{size})"
            );
            assert!(
                shape_diffs > 0,
                "muted and deafened badges must differ geometrically ({size}x{size})"
            );
        }
    }

    #[test]
    fn idle_is_monochrome_and_disconnected_is_dimmed_to_45_percent_alpha() {
        let idle = icon_pixmap(TrayVoiceStatus::Idle);
        let disc = icon_pixmap(TrayVoiceStatus::Disconnected);

        for (id, dc) in idle.iter().zip(disc.iter()) {
            let size = id.0 as usize;
            let scale = size / 22;

            let id_center = pixel_at(id, 11 * scale, 8 * scale);
            let dc_center = pixel_at(dc, 11 * scale, 8 * scale);
            assert_eq!(id_center[0], 0xFF);
            assert_eq!(id_center[1], id_center[2]);
            assert_eq!(id_center[2], id_center[3]);

            let expected_alpha = (255.0_f32 * DISCONNECTED_ALPHA).round() as u8;
            assert!(
                dc_center[0].abs_diff(expected_alpha) <= 1,
                "expected disconnected alpha ~{expected_alpha}, got {}",
                dc_center[0]
            );
            assert_eq!(dc_center[1], dc_center[2]);
            assert_eq!(dc_center[2], dc_center[3]);

            for (ip, dp) in
                id.2.as_chunks::<4>()
                    .0
                    .iter()
                    .zip(dc.2.as_chunks::<4>().0.iter())
            {
                assert_eq!(ip[1], ip[2]);
                assert_eq!(ip[2], ip[3]);
                let expected = (f32::from(ip[0]) * DISCONNECTED_ALPHA).round() as u8;
                assert!(
                    dp[0].abs_diff(expected) <= 1,
                    "expected pixel alpha ~{expected} (0.45 * {}), got {}",
                    ip[0],
                    dp[0]
                );
            }
        }
    }
}
