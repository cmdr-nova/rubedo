import type { Viewport } from '@xyflow/svelte';
import {
  canvas as emptyCanvas,
  canvasOf,
  leaf,
  pathTo,
  remove as removeWindow,
  update,
  valid,
  VIEW,
  windows as windowsIn,
  type Canvas,
  type Placed,
  type Tile,
} from '../tiles/tree';
import {
  canvases,
  cleaned,
  NOTE,
  SIZE,
  sizeOf,
  sizesItself,
  type Away,
  type Float,
  type Saved,
  type Window,
} from './types';

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null;
}

function read(key: string): Record<string, unknown> | null {
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(key) ?? '');
    return isRecord(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

type LegacyNode = Window & {
  position?: { x: number; y: number };
  width?: number;
  height?: number;
};

type LegacyPlaced = Placed & { name?: string };

function isViewport(value: unknown): value is Viewport {
  return (
    isRecord(value) &&
    typeof value.x === 'number' &&
    typeof value.y === 'number' &&
    typeof value.zoom === 'number' &&
    !!value.zoom
  );
}

/** A board saved before layouts: one canvas, its windows where they sat. */
function fromCanvas(saved: Record<string, unknown> | null): Saved {
  const nodes: LegacyNode[] = Array.isArray(saved?.nodes)
    ? (saved.nodes as LegacyNode[])
    : [];
  const windows: Record<string, Window> = {};
  const children: Placed[] = [];
  nodes.forEach((node, at) => {
    if (!node?.id || windows[node.id]) return;
    windows[node.id] = cleaned(node);
    const width = node.width ?? sizeOf(node.type).width;
    const height = sizesItself(node.type)
      ? undefined
      : (node.height ?? SIZE.height);
    children.push({
      tile: leaf(node.id),
      x: node.position?.x ?? 0,
      y: node.position?.y ?? 0,
      width,
      height,
      z: at + 1,
    });
  });
  return {
    windows,
    root: emptyCanvas(
      children,
      isViewport(saved?.viewport) ? saved.viewport : VIEW,
    ),
    floats: [],
    left: null,
    away: {},
  };
}

/** A tree saved before tiles had names: a group's name was on its place on the canvas, and tabs held windows and named the shown one. */
function named(tile: Tile): Tile {
  if (tile?.kind === 'canvas' && Array.isArray(tile.children)) {
    for (const placed of tile.children as LegacyPlaced[]) {
      if (placed?.name !== undefined && placed.tile)
        placed.tile.name ??= placed.name;
      delete placed?.name;
      named(placed?.tile);
    }
  } else if (
    (tile?.kind === 'split' || tile?.kind === 'tabs') &&
    Array.isArray(tile.children)
  ) {
    tile.children.forEach(named);
    if (tile.kind === 'tabs') {
      const shown = tile.children.find(
        (child) => child?.kind === 'leaf' && child.window === tile.active,
      );
      if (shown) tile.active = shown.id;
    }
  }
  return tile;
}

export function loadBoard(id: string): Saved {
  const saved = read(`albedo.board.v3:${id}`);
  if (
    !saved ||
    !isRecord(saved.root) ||
    typeof saved.root.kind !== 'string' ||
    !isRecord(saved.windows)
  )
    return fromCanvas(read(`albedo.board.v2:${id}`));
  const windows: Record<string, Window> = {};
  for (const window of Object.values(saved.windows as Record<string, Window>))
    if (window?.id) windows[window.id] = cleaned(window);
  let root: Tile = named(saved.root as Tile);
  for (const missing of windowsIn(root).filter((window) => !windows[window]))
    root = removeWindow(root, missing);
  if (!valid(root))
    root = emptyCanvas(
      Object.keys(windows).map((window, at) => ({
        tile: leaf(window),
        x: at * 40,
        y: at * 40,
        width: SIZE.width,
        height: SIZE.height,
        z: at + 1,
      })),
    );
  const floats: Float[] = (
    Array.isArray(saved.floats) ? (saved.floats as Float[]) : []
  ).filter(
    (float) =>
      float?.tile?.kind === 'leaf' &&
      windows[float.tile.window] &&
      !pathTo(root, float.tile.window),
  );
  // A note never sits in a tile: one tiled before notes floated floats now.
  for (const note of windowsIn(root).filter(
    (window) => windows[window].type === 'note' && !canvasOf(root, window),
  )) {
    root = removeWindow(root, note);
    floats.push({
      tile: leaf(note),
      x: 40 + floats.length * 24,
      y: 40 + floats.length * 24,
      width: NOTE.width,
      z: floats.length + 1,
    });
  }
  const shown = new Set([
    ...windowsIn(root),
    ...floats.map((float) => float.tile.window),
  ]);
  for (const window of Object.keys(windows))
    if (!shown.has(window)) delete windows[window];
  const left =
    isRecord(saved.left) &&
    isRecord(saved.left.canvas) &&
    saved.left.canvas.kind === 'canvas' &&
    isRecord(saved.left.tiled) &&
    typeof saved.left.tiled.kind === 'string'
      ? {
          canvas: named(saved.left.canvas as Canvas) as Canvas,
          tiled: named(saved.left.tiled as Tile),
        }
      : null;
  const away: Record<string, Away> = {};
  for (const [awayId, gone] of Object.entries(
    (isRecord(saved.away) ? saved.away : {}) as Record<
      string,
      Away & { window?: Window }
    >,
  )) {
    const awayRoot = gone?.root?.kind ? gone.root : undefined;
    // Saved when only a window popped out, as `window`.
    const pane =
      gone?.window?.id === awayId
        ? {
            tile:
              (awayRoot && pathTo(awayRoot, awayId)?.at(-1)) || leaf(awayId),
            windows: { [awayId]: gone.window },
          }
        : gone;
    if (!pane?.tile?.kind || typeof pane.windows !== 'object') continue;
    away[awayId] = {
      tile: pane.tile,
      windows: Object.fromEntries(
        Object.entries(pane.windows).map(([window, record]) => [
          window,
          cleaned(record),
        ]),
      ),
      spot: gone.spot ?? null,
      root: awayRoot,
    };
  }
  return { windows, root, floats, left, away };
}

/** The tree with each canvas's view as it now stands. */
export function withViews(root: Tile, views: Record<string, Viewport>): Tile {
  let next = root;
  for (const canvas of canvases(root))
    if (views[canvas.id])
      next = update(
        next,
        canvas.id,
        (tile) => ({ ...tile, viewport: views[canvas.id] }) as Canvas,
      );
  return next;
}

export function saveBoard(
  key: string,
  state: Saved & { views: Record<string, Viewport> },
): void {
  localStorage.setItem(
    key,
    JSON.stringify({
      windows: state.windows,
      root: withViews(state.root, state.views),
      floats: state.floats,
      left: state.left,
      away: state.away,
    }),
  );
}

export function forgetSavedBoard(id: string): void {
  localStorage.removeItem(`albedo.board.v3:${id}`);
  localStorage.removeItem(`albedo.board.v2:${id}`);
}
