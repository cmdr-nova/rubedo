import { Position, type Edge, type Viewport } from '@xyflow/svelte';
import { hosts } from '../tiles/hosts';
import {
  canvasOf,
  find,
  frameOf,
  GUTTER,
  LEAST,
  leastAlong,
  windows as windowsIn,
  type Axis,
  type Canvas,
  type Leaf,
  type Placed,
  type Rect,
  type Side,
  type Tile,
} from '../tiles/tree';
import {
  canvases,
  chipForWindow,
  GAP,
  isNotePlaced,
  nodeIdOf,
  NOTE,
  placedBox,
  READABLE,
  sizesItself,
  type Window,
} from './types';

/** The element a window is shown in, wherever it sits, unless it is held unseen behind one filling the board. */
export function slotOf(window: string): HTMLElement | null {
  const slot = hosts.slot(window);
  return slot && getComputedStyle(slot).visibility !== 'hidden' ? slot : null;
}

/** The element a pane (a window or a tile of the layout) is drawn in, under `root`. */
export function tileElement(
  id: string,
  root: ParentNode = document,
): HTMLElement | null {
  return (
    (root === document ? slotOf(id) : null) ??
    root.querySelector<HTMLElement>(
      `[data-section="${CSS.escape(id)}"], [data-tile="${CSS.escape(id)}"]`,
    )
  );
}

/** Pulses a window's outline once, to show where it is (WindowSlot draws it). */
export function flash(window: string) {
  slotOf(window)?.animate([{ opacity: 1 }, { opacity: 0 }], {
    duration: 900,
    easing: 'ease-out',
    pseudoElement: '::before',
  });
}

/**
 * Facing sides for a line between two slots on a canvas, from how far apart
 * their centres are against their sizes: a separated axis wins over an
 * overlapping one, so the curve stays in the gap.
 */
export function tetherSides(source: Rect, target: Rect) {
  const dx = target.x + target.width / 2 - source.x - source.width / 2;
  const dy = target.y + target.height / 2 - source.y - source.height / 2;
  if (
    Math.abs(dx) / (source.width + target.width) >=
    Math.abs(dy) / (source.height + target.height)
  ) {
    return dx >= 0
      ? { sourceHandle: Position.Right, targetHandle: Position.Left }
      : { sourceHandle: Position.Left, targetHandle: Position.Right };
  }
  return dy >= 0
    ? { sourceHandle: Position.Bottom, targetHandle: Position.Top }
    : { sourceHandle: Position.Top, targetHandle: Position.Bottom };
}

export function paneRect(canvas: string | undefined) {
  return canvas
    ? (document
        .querySelector(`.canvas[data-canvas="${CSS.escape(canvas)}"]`)
        ?.getBoundingClientRect() ?? null)
    : null;
}

/** A box on screen in canvas `canvas`'s own units; null while that canvas is not on screen. */
export function screenToCanvas(
  canvas: string,
  shown: Viewport,
  rect: { left: number; top: number; width?: number; height?: number },
): Rect | null {
  const pane = paneRect(canvas);
  if (!pane) return null;
  const { x, y, zoom } = shown;
  return {
    x: (rect.left - pane.left - x) / zoom,
    y: (rect.top - pane.top - y) / zoom,
    width: (rect.width ?? 0) / zoom,
    height: (rect.height ?? 0) / zoom,
  };
}

/** The steps of a 24 px grid 40 steps out each way, nearest first. */
const AROUND = Array.from({ length: 81 * 81 }, (_, at) => ({
  dx: (Math.floor(at / 81) - 40) * 24,
  dy: ((at % 81) - 40) * 24,
})).sort((a, b) => Math.hypot(a.dx, a.dy) - Math.hypot(b.dx, b.dy));

/** The spot nearest `spot`, on a grid around it and inside `within` if given, where a new note keeps a small gap from every box. */
export function nearestFree(
  spot: { x: number; y: number },
  boxes: Rect[],
  within?: Rect,
): { x: number; y: number } {
  const gap = 12;
  const inside = (at: { x: number; y: number }) =>
    !within ||
    (at.x >= within.x &&
      at.y >= within.y &&
      at.x + NOTE.width <= within.x + within.width &&
      at.y + NOTE.height <= within.y + within.height);
  const clear = (at: { x: number; y: number }) =>
    inside(at) &&
    boxes.every(
      (box) =>
        at.x >= box.x + box.width + gap ||
        at.x + NOTE.width + gap <= box.x ||
        at.y >= box.y + box.height + gap ||
        at.y + NOTE.height + gap <= box.y,
    );
  for (const { dx, dy } of AROUND) {
    const at = { x: spot.x + dx, y: spot.y + dy };
    if (clear(at)) return at;
  }
  return spot;
}

/** The tiles on screen a new window could split, outside canvases: each window's, and each canvas in the tiles, with its box. */
export function shownFrames(root: Tile): { tile: Tile; rect: DOMRect }[] {
  const tiles = new Set<Tile>(
    canvases(root).filter((canvas) => canvas !== root),
  );
  for (const window of windowsIn(root))
    if (!canvasOf(root, window)) tiles.add(frameOf(root, window)!);
  return [...tiles].flatMap((tile) => {
    const rect = tileElement(tile.id)?.getBoundingClientRect();
    return rect?.width ? [{ tile, rect }] : [];
  });
}

/**
 * The side a split of a tile shown at `rect` puts a new window on, `side` or
 * along its longer side, when both halves keep every tile at LEAST; null when
 * they would not. A tile not on screen has room.
 */
export function halving(
  tile: Tile,
  rect: DOMRect | undefined,
  side?: Side,
): Side | null {
  const along = side ?? (rect && rect.height > rect.width ? 'bottom' : 'right');
  if (!rect) return along;
  const axis: Axis = along === 'left' || along === 'right' ? 'row' : 'column';
  const half = ((axis === 'row' ? rect.width : rect.height) - GUTTER) / 2;
  return half >= Math.max(LEAST, leastAlong(tile, axis)) ? along : null;
}

export function overlaps(
  box: Rect,
  spot: { x: number; y: number },
  width: number,
  height: number,
) {
  return (
    spot.x < box.x + box.width + GAP &&
    spot.x + width + GAP > box.x &&
    spot.y < box.y + box.height &&
    spot.y + height > box.y
  );
}

/**
 * The first window on a canvas starts at the top left of its view. After
 * that one goes right of the window it came from (or the selected one, or
 * the newest), top-aligned, stepping right past anything in the way, so
 * windows never land on each other.
 */
export function freeSpotOnCanvas(
  canvas: Canvas,
  id: string,
  width: number,
  height: number | undefined,
  windows: Record<string, Window>,
  shown: Viewport,
  selected: string | null,
  near?: string,
): Omit<Placed, 'tile' | 'z'> {
  const type = windows[id]?.type;
  const pane = paneRect(canvas.id);
  const { x, y, zoom } = shown;
  const tall =
    height ??
    Math.round(
      Math.min(860, Math.max(480, (pane?.height ?? 800) / zoom - 140)),
    );
  const size = { width, height: sizesItself(type) ? undefined : tall };
  const boxes = canvas.children.filter(
    (placed) => !isNotePlaced(placed, windows),
  );
  const holding = (paneId: string | null | undefined) =>
    paneId
      ? boxes.find(
          (placed) =>
            windowsIn(placed.tile).includes(paneId) ||
            find(placed.tile, paneId),
        )
      : undefined;
  const anchor = holding(near) ?? holding(selected) ?? boxes.at(-1);
  if (!anchor)
    return {
      x: Math.round((48 - x) / zoom),
      y: Math.round((88 - y) / zoom),
      ...size,
    };
  const spot = { x: anchor.x + anchor.width + GAP, y: anchor.y };
  let blocker: Placed | undefined;
  while (
    (blocker = boxes.find((placed) =>
      overlaps(placedBox(placed, windows), spot, width, tall),
    ))
  )
    spot.x = blocker.x + blocker.width + GAP;
  return { ...spot, ...size };
}

/** The free spot nearest `spot` on a canvas for a new note, clear of the notes there by a small gap. */
export function clearOfCanvasNotes(
  root: Tile,
  windows: Record<string, Window>,
  canvas: string,
  shown: Viewport,
  spot: { x: number; y: number },
): { x: number; y: number } {
  const tile = find(root, canvas);
  const notes =
    tile?.kind === 'canvas'
      ? tile.children.filter((placed) => isNotePlaced(placed, windows))
      : [];
  const floating = [
    ...document.querySelectorAll<HTMLElement>(
      '.board-view .window-slot[data-place="float"]',
    ),
  ].flatMap(
    (slot) => screenToCanvas(canvas, shown, slot.getBoundingClientRect()) ?? [],
  );
  return nearestFree(spot, [
    ...notes.map((placed) => ({
      ...placedBox(placed, windows),
      height: slotOf((placed.tile as Leaf).window)?.offsetHeight || NOTE.height,
    })),
    ...floating,
  ]);
}

/**
 * Where a new floating note goes: beside the window it is about, right of
 * it where the board has room, else left of it, else just inside its
 * corner; loose, in the middle of the board. Moves to the nearest spot
 * clear of the notes on screen, so they never stack.
 */
export function findFloatSpot(near?: string): { x: number; y: number } {
  const view = document.querySelector('.board-view')?.getBoundingClientRect();
  if (!view) return { x: 40, y: 40 };
  const rect = near ? slotOf(near)?.getBoundingClientRect() : undefined;
  const gap = 12;
  const spot = !rect
    ? { x: view.width / 2 - NOTE.width / 2, y: view.height / 3 }
    : {
        x:
          rect.right + gap + NOTE.width <= view.right
            ? rect.right + gap
            : rect.left - gap - NOTE.width >= view.left
              ? rect.left - gap - NOTE.width
              : rect.right - NOTE.width - gap,
        y: rect.top + 48,
      };
  if (rect) {
    spot.x -= view.left;
    spot.y -= view.top;
  }
  const notes = [
    ...document.querySelectorAll<HTMLElement>(
      '.board-view .window-slot[data-type="note"]',
    ),
  ].map((slot) => {
    const slotRect = slot.getBoundingClientRect();
    return {
      x: slotRect.left - view.left,
      y: slotRect.top - view.top,
      width: slotRect.width,
      height: slotRect.height,
    };
  });
  const free = nearestFree(
    { x: spot.x, y: Math.min(spot.y, view.height - NOTE.height) },
    notes,
    { x: 0, y: 0, width: view.width, height: view.height },
  );
  return { x: Math.round(free.x), y: Math.round(free.y) };
}

/** The lines a canvas draws between windows on it and the views they opened. */
export function canvasEdges(
  canvas: Canvas,
  list: Window[],
  windows: Record<string, Window>,
): Edge[] {
  const nodeOf = new Map<string, Placed>();
  for (const placed of canvas.children)
    for (const window of windowsIn(placed.tile)) nodeOf.set(window, placed);
  return list.flatMap((window): Edge[] => {
    if (window.type === 'note' || !window.data.parent) return [];
    const source = nodeOf.get(window.data.parent);
    const target = nodeOf.get(window.id);
    if (!source || !target || source === target) return [];
    const kind = chipForWindow(window);
    if (kind && windows[`chip:${window.data.parent}:${kind}`]) return [];
    return [
      {
        id: `${window.data.parent}->${window.id}`,
        source: nodeIdOf(source),
        target: nodeIdOf(target),
        ...tetherSides(placedBox(source, windows), placedBox(target, windows)),
        type: 'default',
        selectable: false,
        focusable: false,
        class: 'tether',
      },
    ];
  });
}

export function revealOnViewport(
  box: Rect,
  pane: DOMRect,
  view: Viewport,
): Viewport | null {
  const { x, y, zoom } = view;
  const margin = 24;
  const left = box.x * zoom + x;
  const top = box.y * zoom + y;
  const right = left + box.width * zoom;
  const bottom = top + box.height * zoom;
  let dx = 0;
  let dy = 0;
  if (right > pane.width - margin) dx = pane.width - margin - right;
  if (left + dx < margin) dx = margin - left;
  if (bottom > pane.height - margin) dy = pane.height - margin - bottom;
  if (top + dy < margin + 48) dy = margin + 48 - top;
  if (!dx && !dy) return null;
  return { x: x + dx, y: y + dy, zoom };
}

export function revealTogetherViewport(
  boxes: Rect[],
  pane: DOMRect,
  view: Viewport,
): Viewport | 'fallback' | null {
  const margin = 24;
  const top = margin + 48;
  const left = Math.min(...boxes.map((box) => box.x));
  const right = Math.max(...boxes.map((box) => box.x + box.width));
  const upper = Math.min(...boxes.map((box) => box.y));
  const lower = Math.max(...boxes.map((box) => box.y + box.height));
  const fits = Math.min(
    (pane.width - 2 * margin) / (right - left),
    (pane.height - top - margin) / (lower - upper),
  );
  const zoom = Math.min(view.zoom, fits);
  if (zoom < READABLE) return 'fallback';
  const moved = zoom !== view.zoom;
  let { x, y } = view;
  if (
    moved ||
    left * zoom + x < margin ||
    right * zoom + x > pane.width - margin
  )
    x = (pane.width - (right - left) * zoom) / 2 - left * zoom;
  if (
    moved ||
    upper * zoom + y < top ||
    lower * zoom + y > pane.height - margin
  )
    y = top - upper * zoom;
  if (!moved && x === view.x && y === view.y) return null;
  return { x, y, zoom };
}
