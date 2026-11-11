// The two pieces of d3 the trace used (d3-scale's clamped linear scale with its
// ticks, and d3-shape's horizontal link), written out so the client does not
// carry the rest of either package. Both follow d3 v4 exactly.

/**
 * A clamped piecewise-linear scale from an ascending domain onto a range, as
 * `scaleLinear().domain(domain).range(range).clamp(true)`, with its inverse.
 */
export function piecewise(
  domain: number[],
  range: number[],
): ((value: number) => number) & { invert: (value: number) => number } {
  const map = (from: number[], to: number[], value: number) => {
    const last = from.length - 1;
    const x = Math.min(Math.max(value, from[0]), from[last]);
    // The segment holding x: the first point past it, as bisectRight from 1.
    let low = 1;
    let high = last;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (from[middle] > x) high = middle;
      else low = middle + 1;
    }
    const at = low - 1;
    const span = from[at + 1] - from[at];
    return (
      to[at] + (span ? (x - from[at]) / span : 0.5) * (to[at + 1] - to[at])
    );
  };
  return Object.assign((value: number) => map(domain, range, value), {
    invert: (value: number) => map(range, domain, value),
  });
}

const E10 = Math.sqrt(50);
const E5 = Math.sqrt(10);
const E2 = Math.sqrt(2);

/** Round values from start to stop, about count of them: d3-array's `ticks` for start <= stop. */
export function ticks(start: number, stop: number, count: number): number[] {
  if (!(count > 0)) return [];
  if (start === stop) return [start];
  const [first, last, increment] = tickSpec(start, stop, count);
  if (!(last >= first)) return [];
  return Array.from({ length: last - first + 1 }, (_, index) =>
    increment < 0 ? (first + index) / -increment : (first + index) * increment,
  );
}

function tickSpec(
  start: number,
  stop: number,
  count: number,
): [number, number, number] {
  const step = (stop - start) / Math.max(0, count);
  const power = Math.floor(Math.log10(step));
  const error = step / 10 ** power;
  const factor = error >= E10 ? 10 : error >= E5 ? 5 : error >= E2 ? 2 : 1;
  let first: number;
  let last: number;
  let increment: number;
  if (power < 0) {
    increment = 10 ** -power / factor;
    first = Math.round(start * increment);
    last = Math.round(stop * increment);
    if (first / increment < start) ++first;
    if (last / increment > stop) --last;
    increment = -increment;
  } else {
    increment = 10 ** power * factor;
    first = Math.round(start / increment);
    last = Math.round(stop / increment);
    if (first * increment < start) ++first;
    if (last * increment > stop) --last;
  }
  if (last < first && 0.5 <= count && count < 2)
    return tickSpec(start, stop, count * 2);
  return [first, last, increment];
}

/** An S-curve from one point to another, leaving and arriving level: d3-shape's `linkHorizontal()` path, to 3 decimals as d3 writes it. */
export function horizontalLink(
  [x0, y0]: [number, number],
  [x1, y1]: [number, number],
): string {
  const [a, b, c, d, middle] = [x0, y0, x1, y1, (x0 + x1) / 2].map(
    (value) => Math.round(value * 1000) / 1000,
  );
  return `M${a},${b}C${middle},${b},${middle},${d},${c},${d}`;
}
