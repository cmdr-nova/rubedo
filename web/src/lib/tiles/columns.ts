import {
  FRAME,
  GUTTER,
  columnRow,
  leastAlong,
  normalize,
  paneTrail,
  rowAvailable,
  rowOverhead,
  split,
  update,
  windows,
  type Side,
  type Split,
  type Tabs,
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

function stacked(tile: Tile): tile is Split | Tabs {
  return (
    !tile.name &&
    (tile.kind === 'tabs' || (tile.kind === 'split' && tile.axis === 'column'))
  );
}

/** A column's windows, top to bottom (or its tabs, in order). */
function windowsOf(column: Tile): Tile[] {
  return stacked(column) ? column.children : [column];
}

/** The column without its `at`th window; one left stands alone. */
function without(column: Split | Tabs, at: number): Tile {
  const children = column.children.filter((_, index) => index !== at);
  return normalize(
    column.kind === 'split'
      ? {
          ...column,
          children,
          sizes: column.sizes.filter((_, index) => index !== at),
        }
      : { ...column, children },
  )!;
}

/** The column with `tile` at its bottom (a tab at its end), taking an even share of its height. */
function appended(column: Tile, tile: Tile): Tile {
  if (!stacked(column)) return split('column', [column, tile]);
  if (column.kind === 'tabs')
    return { ...column, children: [...column.children, tile] };
  const count = column.children.length;
  return {
    ...column,
    children: [...column.children, tile],
    sizes: [
      ...column.sizes.map((size) => (size * count) / (count + 1)),
      1 / (count + 1),
    ],
  };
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

/**
 * niri's `consume-window-into-column`: the top window of the column to the
 * right of the one holding `id` goes to the bottom of it. That column closes
 * when it held only that one. Null at the right end.
 */
export function consume(root: Tile, id: string, viewport: number): Tile | null {
  const strip = stripOf(root, viewport);
  const at = strip ? columnAt(strip.row, id) : -1;
  if (!strip || at < 0 || at + 1 >= strip.row.children.length) return null;
  const { row, widths } = strip;
  const next = row.children[at + 1];
  const taken = windowsOf(next);
  const children = [...row.children];
  const kept = [...widths];
  children[at] = appended(children[at], taken[0]);
  if (taken.length > 1) children[at + 1] = without(next as Split | Tabs, 0);
  else {
    children.splice(at + 1, 1);
    kept.splice(at + 1, 1);
  }
  return stripWith(row, children, kept, viewport);
}

/**
 * niri's `expel-window-from-column`: the bottom window of the column holding
 * `id` becomes a column of its own just right of it, as wide. Null when that
 * column has only one window.
 */
export function expel(root: Tile, id: string, viewport: number): Tile | null {
  const strip = stripOf(root, viewport);
  const at = strip ? columnAt(strip.row, id) : -1;
  if (!strip || at < 0) return null;
  const column = strip.row.children[at];
  const inside = windowsOf(column);
  if (inside.length < 2) return null;
  const last = inside.length - 1;
  return beside(
    strip,
    at,
    without(column as Split | Tabs, last),
    inside[last],
    'right',
    viewport,
  );
}

/**
 * niri's `consume-or-expel-window-left` and `-right` for pane `id` (a
 * window, or a section or canvas by its tile's id): when its column holds
 * more, it leaves for a column of its own on `side`, as wide as the one it
 * left, even from inside a side-by-side pair or a section; alone, it goes to
 * the bottom of the column on `side`, and its own closes. Null when there is
 * no column that way.
 */
export function consumeOrExpel(
  root: Tile,
  id: string,
  side: Extract<Side, 'left' | 'right'>,
  viewport: number,
): Tile | null {
  const strip = stripOf(root, viewport);
  const at = strip ? columnAt(strip.row, id) : -1;
  if (!strip || at < 0) return null;
  const { row, widths } = strip;
  const column = row.children[at];
  const trail = paneTrail(column, id);
  const own = trail?.at(-1);
  // A pane on a canvas keeps its place there.
  if (!own || trail!.slice(0, -1).some((tile) => tile.kind === 'canvas'))
    return null;
  // What its column keeps without it: nothing left (a section holding only
  // it) leaves it alone in the column.
  const rest = own === column ? null : update(column, own.id, () => null);
  if (rest && windows(rest).length)
    return beside(strip, at, rest, own, side, viewport);
  const to = side === 'left' ? at - 1 : at + 1;
  if (to < 0 || to >= row.children.length) return null;
  const children = [...row.children];
  const kept = [...widths];
  children[to] = appended(children[to], column);
  children.splice(at, 1);
  kept.splice(at, 1);
  return stripWith(row, children, kept, viewport);
}

/** The strip with column `at` left as `rest` and `own`, taken from it, in a column of its own on `side` of it, as wide. */
function beside(
  { row, widths }: Strip,
  at: number,
  rest: Tile,
  own: Tile,
  side: 'left' | 'right',
  viewport: number,
): Tile {
  const children = [...row.children];
  const kept = [...widths];
  children[at] = rest;
  const index = side === 'left' ? at : at + 1;
  children.splice(index, 0, own);
  kept.splice(index, 0, widths[at]);
  return stripWith(row, children, kept, viewport);
}

/** Where each column of a scrolling strip starts and how wide it is, in pixels from the strip's left. */
function extents(root: Tile, viewport: number) {
  const strip = stripOf(root, viewport);
  if (!strip || !columnRow(root) || root.span === undefined) return null;
  let left = root.name ? FRAME.row / 2 : 0;
  return {
    row: strip.row,
    /** The farthest the strip scrolls, as BoardView keeps it. */
    end: root.span * viewport - viewport,
    columns: strip.widths.map((width) => {
      const column = { left, width };
      left += width + GUTTER;
      return column;
    }),
  };
}

/**
 * niri's `center-column`: the strip offset that puts the column holding
 * `id` in the middle of the view, or at its left edge when it is wider than
 * the view, as far as the strip scrolls. Null when the board does not scroll.
 */
export function centerColumn(
  root: Tile,
  id: string,
  viewport: number,
): number | null {
  const strip = extents(root, viewport);
  const at = strip ? columnAt(strip.row, id) : -1;
  if (!strip || at < 0) return null;
  const { left, width } = strip.columns[at];
  return within(
    strip.end,
    width >= viewport ? left : left + width / 2 - viewport / 2,
  );
}

/** `offset` kept to the strip, 0 to `end`: the first and last columns stop at its edges. Null when it does not scroll. */
function within(end: number, offset: number): number | null {
  return end > 0.5 ? Math.min(Math.max(offset, 0), end) : null;
}

/**
 * niri's `center-visible-columns`: the strip offset that centres the columns
 * wholly in view at `offset` as one block, as far as the strip scrolls. Null
 * when the board does not scroll or none is wholly in view.
 */
export function centerVisible(
  root: Tile,
  offset: number,
  viewport: number,
): number | null {
  const strip = extents(root, viewport);
  const shown = strip?.columns.filter(
    ({ left, width }) =>
      left >= offset - 0.5 && left + width <= offset + viewport + 0.5,
  );
  if (!shown?.length) return null;
  const left = shown[0].left;
  const right = shown.at(-1)!.left + shown.at(-1)!.width;
  return within(strip!.end, (left + right) / 2 - viewport / 2);
}
