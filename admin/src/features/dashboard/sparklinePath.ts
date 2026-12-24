export interface SparklineGeometry {
  linePath: string;
  areaPath: string;
}

export function buildSparklinePath(
  values: ReadonlyArray<number>,
  width = 96,
  height = 30,
  padding = 2,
): SparklineGeometry {
  if (values.length === 0) {
    return { linePath: "", areaPath: "" };
  }

  const min = Math.min(...values);
  const max = Math.max(...values);
  const span = max - min;
  const innerW = Math.max(1, width - padding * 2);
  const innerH = Math.max(1, height - padding * 2);

  const points = values.map((val, idx) => {
    const x =
      values.length === 1
        ? padding + innerW / 2
        : padding + (idx / (values.length - 1)) * innerW;
    const norm = span === 0 ? 0.5 : (val - min) / span;
    const y = padding + (1 - norm) * innerH;
    return {
      x: Number(x.toFixed(1)),
      y: Number(y.toFixed(1)),
    };
  });

  if (points.length === 1) {
    const p = points[0];
    const linePath = `M${padding},${p.y} L${(width - padding).toFixed(1)},${p.y}`;
    const baseline = (height - padding).toFixed(1);
    const areaPath = `${linePath} L${(width - padding).toFixed(1)},${baseline} L${padding},${baseline} Z`;
    return { linePath, areaPath };
  }

  const linePath = points
    .map((p, idx) => `${idx === 0 ? "M" : "L"}${p.x},${p.y}`)
    .join(" ");
  const baseline = (height - padding).toFixed(1);
  const first = points[0];
  const last = points[points.length - 1];
  const areaPath = `${linePath} L${last.x},${baseline} L${first.x},${baseline} Z`;

  return { linePath, areaPath };
}
