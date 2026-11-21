import {
  FRAME,
  GUTTER,
  columnRow,
  leastAlong,
  pathTo,
  rowAvailable,
  rowOverhead,
  split,
  splitPreview,
  type Split,
  type Tile,
} from './tree';

export type ResizeEdges = { x: -1 | 0 | 1; y: -1 | 0 | 1 };
export type ResizePreview = {
  root: Tile;
  shift: number;
  /** Moving edge in board viewport CSS pixels. */
  snapX?: { at: number; kind: 'half' | 'edge' };
  /** Divider center in CSS pixels from its stack's top. */
  snapY?: number;
};

type EdgePlan = {
  edges: ResizeEdges;
  sample: (dx: number, dy: number) => ResizePreview;
};

/**
 * Snapshot a tiled edge drag. Use deltas from the grab point, not the previous
 * frame. Add `shift` to the original camera offset to anchor a left drag.
 * `heightOf` measures the split itself, including gutters but not its frame.
 * `dividerStops` returns neighboring gutter centers relative to that split's top.
 */
export function planResize(
  root: Tile,
  window: string,
  { x, y }: ResizeEdges,
  viewport: number,
  heightOf: (splitId: string) => number,
  snap?: { viewOffset: number; dividerStops?: (splitId: string) => number[] },
): EdgePlan | null {
  const path = pathTo(root, window);
  if (!path || path.some((tile) => tile.kind === 'canvas')) return null;

  const row = columnRow(root) ? root : null;
  const column = row ? path[1] : root;
  const columnAt = row ? row.children.indexOf(column) : 0;
  const available = row ? rowAvailable(row, viewport) : viewport;
  const width = row ? row.sizes[columnAt] * available : available;
  const across =
    x !== 0 &&
    Number.isFinite(width) &&
    Number.isFinite(viewport) &&
    viewport > 0 &&
    width > 0;
  const minWidth = across ? Math.min(width, leastAlong(column, 'row')) : 0;
  const wrapper = across && !row ? split('row', [root]) : null;
  let snapWidth: ((width?: number) => WidthStop | undefined) | undefined;
  if (across && snap) {
    const left =
      (row?.name ? FRAME.row / 2 : 0) -
      snap.viewOffset +
      (row?.sizes
        .slice(0, columnAt)
        .reduce((sum, size) => sum + size * available + GUTTER, 0) ?? 0);
    const fixed = x === 1 ? left : left + width;
    snapWidth = widthSnap(
      widthStops(viewport, fixed, x),
      viewport,
      minWidth,
      Infinity,
    );
  }

  let down: ((dy: number) => ResizePreview) | null = null;
  if (y !== 0) {
    for (let depth = path.length - 2; depth >= 0; depth--) {
      const stack = path[depth];
      if (
        stack.kind !== 'split' ||
        stack.axis !== 'column' ||
        stack.children.length < 2
      )
        continue;
      const at = stack.children.indexOf(path[depth + 1]);
      if (y === -1 && at === 0) break;
      const length = heightOf(stack.id) - GUTTER * (stack.children.length - 1);
      if (!(length > 0 && Number.isFinite(length))) break;
      // `before` counts the parts above the grabbed edge. A bottommost
      // grab can still redistribute height, but its outer edge cannot snap.
      const before = y === -1 ? at : at + 1;
      const stops =
        before < stack.children.length
          ? snap?.dividerStops?.(stack.id)
          : undefined;
      const resize = stackResize(stack, at, length, y, before, viewport, stops);
      const previewSizes = splitPreview(path.slice(0, depth), stack);
      down = (dy) => {
        const { sizes, snapY } = resize(dy * y);
        const preview: ResizePreview = { root: previewSizes(sizes), shift: 0 };
        if (snapY !== undefined) preview.snapY = snapY;
        return preview;
      };
      break;
    }
  }
  if (!across && !down) return null;

  const sample = (dx: number, dy: number): ResizePreview => {
    const preview: ResizePreview =
      Number.isFinite(dy) && down ? down(dy) : { root, shift: 0 };
    if (!across || !Number.isFinite(dx)) return preview;
    if (dx === 0) {
      snapWidth?.();
      return preview;
    }
    const raw = width + dx * x;
    const snapped = snapWidth?.(raw);
    const newWidth = Math.max(minWidth, snapped?.position ?? raw);
    const change = newWidth - width;
    const newAvailable = available + change;
    if (!Number.isFinite(newAvailable)) return preview;
    if (snapped) preview.snapX = snapped.snapX;
    if (Math.abs(change) < 1e-9) return preview;

    const next = preview.root;
    const shift = x === -1 ? change : 0;
    if (wrapper)
      return {
        ...preview,
        root: { ...wrapper, children: [next], span: newAvailable / viewport },
        shift,
      };
    const resized = next as Split;
    return {
      ...preview,
      root: {
        ...resized,
        sizes: row!.sizes.map(
          (size, at) =>
            (at === columnAt ? newWidth : size * available) / newAvailable,
        ),
        span: (newAvailable + rowOverhead(row!)) / viewport,
      },
      shift,
    };
  };
  return { edges: { x: across ? x : 0, y: down ? y : 0 }, sample };
}

type WidthStop = {
  position: number;
  snapX: NonNullable<ResizePreview['snapX']>;
};

/** Widths measured from a pane's fixed edge to the moving edge. */
function widthStops(
  viewport: number,
  fixed: number,
  direction: -1 | 1,
): WidthStop[] {
  const half = (viewport - GUTTER) / 2;
  return [
    { position: -fixed * direction, snapX: { at: 0, kind: 'edge' } },
    {
      position: (viewport - fixed) * direction,
      snapX: { at: viewport, kind: 'edge' },
    },
    { position: half, snapX: { at: fixed + half * direction, kind: 'half' } },
  ];
}

/** Prefer a reachable edge when a half-width latch could hold the drag there. */
function widthSnap(
  stops: WidthStop[],
  viewport: number,
  low: number,
  high: number,
) {
  const reachable = stops.filter(
    ({ position }) => position >= low && position <= high,
  );
  const edges = reachable.filter((stop) => stop.snapX.kind === 'edge');
  const hold = releaseDistance(viewport);
  return positionSnap(
    reachable.filter(
      ({ position, snapX }) =>
        snapX.kind === 'edge' ||
        (snapX.at > 0 &&
          snapX.at < viewport &&
          edges.every((edge) => Math.abs(position - edge.position) > hold)),
    ),
    viewport,
  );
}

type GutterGuide = Pick<ResizePreview, 'snapX' | 'snapY'>;
type GutterPreview = GutterGuide & { sizes: number[] };
type GutterStop = GutterGuide & { position: number };

/**
 * Trade shares across the gutter after child `at`. Length excludes the gutters;
 * deltas are from the grab, in layout CSS pixels. The pair starts at `start`
 * relative to the board's left edge (rows) or this split's top (columns).
 */
export function planGutter(
  split: Split,
  at: number,
  length: number,
  snap?: { viewport: number; start: number; dividerStops?: number[] },
): (delta: number) => GutterPreview {
  const from = split.sizes;
  const first = split.children[at];
  const second = split.children[at + 1];
  if (!(length > 0 && Number.isFinite(length)) || !first || !second)
    return () => ({ sizes: from });

  const original = from[at] * length;
  const secondLength = from[at + 1] * length;
  const pair = original + secondLength;
  // A pane already below its minimum can grow but cannot shrink further.
  const low = Math.min(original, leastAlong(first, split.axis));
  const high =
    original + Math.max(0, secondLength - leastAlong(second, split.axis));
  let snapFirst: ((width?: number) => GutterStop | undefined) | undefined;
  if (snap && Number.isFinite(snap.viewport) && snap.viewport > 0) {
    const { viewport, start } = snap;
    // Express both panes' targets as lengths of the first pane. Their moving
    // edges are one gutter apart; the column guide instead bisects the gutter.
    if (split.axis === 'row') {
      snapFirst = widthSnap(
        [
          ...widthStops(viewport, start, 1),
          ...widthStops(viewport, start + pair + GUTTER, -1).map((stop) => ({
            ...stop,
            position: pair - stop.position,
          })),
        ],
        viewport,
        low,
        high,
      );
    } else {
      const targets = (snap.dividerStops ?? []).map((snapY) => ({
        position: snapY - start - GUTTER / 2,
        snapY,
      }));
      snapFirst = positionSnap(
        targets.filter(({ position }) => position >= low && position <= high),
        viewport,
      );
    }
  }

  return (delta) => {
    if (delta === 0) {
      snapFirst?.();
      return { sizes: from };
    }
    if (!Number.isFinite(delta)) return { sizes: from };
    // Probe the raw drag to let a snap at a clamp release beyond the limit.
    const raw = original + delta;
    const { position, ...guide } = snapFirst?.(raw) ?? { position: raw };
    const width = Math.min(high, Math.max(low, position));
    if (Math.abs(width - original) < 1e-9) return { sizes: from, ...guide };
    const sizes = [...from];
    sizes[at] = width / length;
    sizes[at + 1] = from[at] + from[at + 1] - sizes[at];
    return { sizes, ...guide };
  };
}

function releaseDistance(viewport: number) {
  return Math.min(20, viewport * 0.02);
}

/** Tighten both bands on narrow boards. Call without a position to clear the latch. */
function positionSnap<T extends { position: number }>(
  stops: T[],
  viewport: number,
) {
  const capture = Math.min(12, viewport * 0.012);
  const release = releaseDistance(viewport);
  let held: T | undefined;
  return (position?: number): T | undefined => {
    if (
      position !== undefined &&
      held &&
      Math.abs(position - held.position) <= release
    )
      return held;
    held = undefined;
    if (position === undefined) return undefined;
    for (const stop of stops) {
      const distance = Math.abs(position - stop.position);
      if (
        distance <= capture &&
        (!held || distance < Math.abs(position - held.position))
      )
        held = stop;
    }
    return held;
  };
}

/** Share the remaining height by original weight, pinning siblings at their minima first. */
function stackResize(
  stack: Split,
  at: number,
  length: number,
  direction: -1 | 1,
  before: number,
  viewport: number,
  stops?: number[],
) {
  const heights = stack.sizes.map((size) => size * length);
  const minima = stack.children.map((child, index) =>
    Math.min(heights[index], leastAlong(child, 'column')),
  );
  const others = heights.flatMap((weight, index) =>
    index === at ? [] : [{ index, weight, min: minima[index] }],
  );
  const equal = others.every(({ weight }) => weight === 0);
  if (equal) for (const sibling of others) sibling.weight = 1;
  const weight = others.reduce((sum, sibling) => sum + sibling.weight, 0);
  const highest =
    length - others.reduce((sum, sibling) => sum + sibling.min, 0);
  // Largest minimum-to-weight ratio reaches its floor first as space shrinks.
  others.sort((a, b) => (b.min / b.weight || 0) - (a.min / a.weight || 0));
  const lowest = minima[at];
  const original = heights[at];
  const sizesAt = (height: number): number[] => {
    if (Math.abs(height - original) < 1e-9) return stack.sizes;
    const sizes = [...stack.sizes];
    sizes[at] = height / length;
    let left = length - height;
    let remaining = weight;
    for (const sibling of others) {
      const size = Math.max(
        sibling.min,
        remaining ? (left * sibling.weight) / remaining : 0,
      );
      sizes[sibling.index] = size / length;
      left -= size;
      remaining -= sibling.weight;
    }
    return sizes;
  };
  const centerOf = (sizes: number[]) => {
    let center = (before - 0.5) * GUTTER;
    for (let i = 0; i < before; i++) center += sizes[i] * length;
    return center;
  };
  const snapHeight = stops?.length
    ? dividerSnap(stops, lowest, highest, direction, viewport, (height) =>
        centerOf(sizesAt(height)),
      )
    : undefined;
  return (delta: number): { sizes: number[]; snapY?: number } => {
    if (delta === 0) {
      snapHeight?.();
      return { sizes: stack.sizes };
    }
    const raw = original + delta;
    const height = Math.min(highest, Math.max(lowest, raw));
    const sizes = sizesAt(height);
    // Keep moving the snap probe past the floor instead of locking a nearby
    // stop forever when the free gutter can go no farther.
    if (!snapHeight) return { sizes };
    const center = centerOf(sizes);
    const target = snapHeight(center + (raw - height) * direction);
    if (!target) return { sizes };
    // The free layout already aligns, including on a flat section at a limit.
    if (Math.abs(target.position - center) < 1e-9)
      return { sizes, snapY: target.position };
    if (sizes === stack.sizes) return { sizes };
    return { sizes: sizesAt(target.height), snapY: target.position };
  };
}

/** Invert the monotone gutter position once per reachable stop, at grab time. */
function dividerSnap(
  stops: number[],
  lowest: number,
  highest: number,
  direction: -1 | 1,
  viewport: number,
  centerAt: (height: number) => number,
) {
  const start = centerAt(lowest) * direction;
  const end = centerAt(highest) * direction;
  if (end - start < 1e-9) return undefined;
  const targets: { position: number; height: number }[] = [];
  for (const stop of stops) {
    const position = stop * direction;
    if (!Number.isFinite(position) || position < start || position > end)
      continue;
    let low = lowest;
    let high = highest;
    // At a limit with a flat section, use the end nearest the moving range.
    while (high - low > 1e-9) {
      const mid = low + (high - low) / 2;
      if (mid === low || mid === high) break;
      const center = centerAt(mid) * direction;
      if (center < position || (center === position && position === start))
        low = mid;
      else high = mid;
    }
    targets.push({ position: stop, height: low + (high - low) / 2 });
  }
  return targets.length ? positionSnap(targets, viewport) : undefined;
}
