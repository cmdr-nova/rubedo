import {
  GUTTER,
  columnRow,
  leastAlong,
  normalize,
  paneTrail,
  rowAvailable,
  rowOverhead,
  split,
  type Split,
  type Tile,
} from './tree';

// The column commands niri binds by default, on the tiled strip: the root row
// is the strip of columns, and each of its children is a column. A column's
// windows are the children of an unnamed stack or tabs block; anything else,
// a section included, is one window to these commands. Every command keeps
// the other columns at their pixel widths, so the strip widens or narrows
// rather than squeezing its neighbours. A root that is not yet a strip (one
// column) becomes one, as a resize makes it. Everything here is pure.

/** The widths niri's default `preset-column-widths` cycle through, as shares of the view. */
export const PRESETS = [1 / 3, 1 / 2, 2 / 3];

/** A share of the view as a column width: `n` columns of `1 / n` and their gutters fill it exactly. */
export function shareWidth(share: number, viewport: number): number {
  return share * (viewport + GUTTER) - GUTTER;
}

type Strip = { row: Split; widths: number[] };

/** The root as a strip of columns with their pixel widths; null on a canvas board or without a measured view. */
function stripOf(root: Tile, viewport: number): Strip | null {
  if (root.kind === 'canvas' || !(viewport > 0) || !Number.isFinite(viewport))
    return null;
  const row = columnRow(root) ? root : { ...split('row', [root]), span: 1 };
  const available = rowAvailable(row, viewport);
  return { row, widths: row.sizes.map((size) => size * available) };
}

/** The strip with these columns at these widths. */
function stripWith(
  row: Split,
  children: Tile[],
  widths: number[],
  viewport: number,
): Tile {
  const available = widths.reduce((sum, width) => sum + width, 0);
  // An unnamed row moved into the strip folds into it as columns sharing its
  // width, so the gutters are counted once the row is normalized.
  const next = normalize({
    ...row,
    children,
    sizes: widths.map((width) => width / available),
    span: 1,
  })!;
  return columnRow(next)
    ? { ...next, span: (available + rowOverhead(next)) / viewport }
    : next;
}

/** Which column of the strip holds pane `id` (a window, or a tile by its id); -1 for none. */
function columnAt(row: Split, id: string): number {
  const column = paneTrail(row, id)?.[1];
  return column ? row.children.indexOf(column) : -1;
}

/** The column holding pane `id`: a child of the strip, or the whole root before it is one; null when it is in none or the board is a canvas. */
export function columnTile(root: Tile, id: string): Tile | null {
  if (root.kind === 'canvas') return null;
  const path = paneTrail(root, id);
  return (columnRow(root) ? path?.[1] : path && root) ?? null;
}

/** The width of the column holding `id`, in pixels; null when it is in none. */
export function columnWidth(
  root: Tile,
  id: string,
  viewport: number,
): number | null {
  const strip = stripOf(root, viewport);
  const at = strip ? columnAt(strip.row, id) : -1;
  return strip && at >= 0 ? strip.widths[at] : null;
}

/** The column holding `id` at `width` pixels, no narrower than its windows allow; null when that changes nothing. */
export function setColumnWidth(
  root: Tile,
  id: string,
  width: number,
  viewport: number,
): Tile | null {
  const strip = stripOf(root, viewport);
  const at = strip ? columnAt(strip.row, id) : -1;
  if (!strip || at < 0 || !Number.isFinite(width)) return null;
  const next = Math.max(width, leastAlong(strip.row.children[at], 'row'));
  if (Math.abs(next - strip.widths[at]) < 0.5) return null;
  return stripWith(
    strip.row,
    strip.row.children,
    strip.widths.with(at, next),
    viewport,
  );
}

/**
 * niri's `switch-preset-column-width` (`step` 1) and its `-back` (`step` -1):
 * the next preset wider than the column now, or the first again past the
 * widest; back, the next narrower, or the widest again. A preset too narrow
 * for the column's windows is skipped.
 */
export function cycleWidth(
  root: Tile,
  id: string,
  viewport: number,
  step: 1 | -1,
): Tile | null {
  const strip = stripOf(root, viewport);
  const at = strip ? columnAt(strip.row, id) : -1;
  if (!strip || at < 0) return null;
  const least = leastAlong(strip.row.children[at], 'row');
  const stops = PRESETS.map((share) => shareWidth(share, viewport)).filter(
    (width) => width >= least - 0.5,
  );
  const now = strip.widths[at];
  const width =
    step > 0
      ? (stops.find((stop) => stop > now + 1) ?? stops[0])
      : (stops.findLast((stop) => stop < now - 1) ?? stops.at(-1));
  return width === undefined ? null : setColumnWidth(root, id, width, viewport);
}
