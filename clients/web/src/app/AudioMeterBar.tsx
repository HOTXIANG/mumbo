/**
 * Reusable live audio level meter bar bound to user-configured VAD thresholds.
 *
 * Placement invariant (Issue #374 / #377 / Apple UI benchmark):
 * MUST ONLY be rendered inside calibration / configuration surfaces
 * (Preferences -> Audio tab, AudioLoopbackSection, and standalone Audio Mixer page).
 * NEVER render on the main workspace toolbar, channel tree, or sidebar footer.
 */

import { formattedDbfs } from "./state.ts";

interface AudioMeterBarProps {
  /** Normalized live level in [0, 1] on the logarithmic [-60, 0] dBFS scale. */
  level: number;
  /** Normalized lower ("Silence Below") threshold in [0, 1]. */
  lowerThreshold: number;
  /** Normalized upper ("Speech Above") threshold in [0, 1]. */
  upperThreshold: number;
  /** Optional bar height in px (20px in Preferences, 24px in Mixer/Onboarding). */
  heightPx?: number;
  /** Whether the meter is currently muted/inactive. */
  muted?: boolean;
  /** Whether the post-VAD gate is currently open. */
  gateOpen?: boolean;
  /** Optional inline readout showing dBFS alongside %. */
  showReadout?: boolean;
  /** Accessible label for screen readers. */
  label?: string;
}

function clamp01(val: number): number {
  if (!Number.isFinite(val)) return 0;
  return Math.max(0, Math.min(1, val));
}

export function AudioMeterBar({
  level,
  lowerThreshold,
  upperThreshold,
  heightPx = 20,
  muted = false,
  gateOpen = false,
  showReadout = false,
  label = "Microphone input level",
}: AudioMeterBarProps) {
  const safeLower = clamp01(lowerThreshold);
  const safeUpper = Math.max(safeLower, clamp01(upperThreshold));
  const safeLevel = muted ? 0 : clamp01(level);
  const levelPct = Math.round(safeLevel * 100);
  const lowerPct = Math.round(safeLower * 100);
  const upperPct = Math.round(safeUpper * 100);
  const levelDbfsText = formattedDbfs(safeLevel, { showInfinityAtFloor: true });
  const valueText = `${levelDbfsText} (${levelPct}%)`;

  const trackBg = `linear-gradient(90deg, rgba(255, 69, 58, 0.20) 0% ${lowerPct}%, rgba(255, 214, 10, 0.22) ${lowerPct}% ${upperPct}%, rgba(48, 209, 88, 0.22) ${upperPct}% 100%)`;

  const bar = (
    <div
      class={`audio-meter-track${gateOpen && !muted ? " gate-open" : ""}`}
      style={{ height: `${heightPx}px`, background: trackBg }}
      role="meter"
      aria-label={label}
      aria-valuemin={0}
      aria-valuemax={100}
      aria-valuenow={levelPct}
      aria-valuetext={valueText}
    >
      <div
        class={`audio-meter-fill${muted ? " muted" : ""}`}
        style={{ width: `${levelPct}%` }}
      />
      <span
        class="audio-meter-marker lower"
        style={{ left: `${lowerPct}%` }}
        aria-hidden="true"
      />
      <span
        class="audio-meter-marker upper"
        style={{ left: `${upperPct}%` }}
        aria-hidden="true"
      />
    </div>
  );

  if (!showReadout) return bar;
  return (
    <div class="audio-meter-wrap">
      {bar}
      <span class="audio-meter-readout mono-val">{valueText}</span>
    </div>
  );
}
