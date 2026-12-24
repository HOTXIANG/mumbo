import { buildSparklinePath } from "./sparklinePath.ts";

interface SparklineProps {
  values: ReadonlyArray<number>;
  label: string;
  tone?: "accent" | "ok" | "warn" | "danger";
}

const TONE_COLORS: Record<NonNullable<SparklineProps["tone"]>, string> = {
  accent: "var(--accent)",
  ok: "var(--ok)",
  warn: "var(--warn)",
  danger: "var(--danger)",
};

export function Sparkline({ values, label, tone = "accent" }: SparklineProps) {
  const width = 96;
  const height = 30;
  const { linePath, areaPath } = buildSparklinePath(values, width, height, 2);
  const color = TONE_COLORS[tone];

  return (
    <svg
      class="sparkline"
      viewBox={`0 0 ${width} ${height}`}
      role="img"
      aria-label={label}
      preserveAspectRatio="none"
    >
      {areaPath ? <path d={areaPath} fill={color} fill-opacity="0.14" stroke="none" /> : null}
      {linePath ? (
        <path
          d={linePath}
          fill="none"
          stroke={color}
          stroke-width="1.8"
          stroke-linecap="round"
          stroke-linejoin="round"
        />
      ) : null}
    </svg>
  );
}
