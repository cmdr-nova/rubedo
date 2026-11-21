import type { Board } from '../board.svelte';
import {
  planGutter,
  planResize,
  type ResizeEdges,
  type ResizePreview,
} from './resize';
import { GUTTER, splitPreview, trail, type Split, type Tile } from './tree';

function third(share: number): -1 | 0 | 1 {
  return share < 1 / 3 ? -1 : share > 2 / 3 ? 1 : 0;
}

const unavailable =
  '.canvas-tile, [inert], [hidden], .menu-pane, [popover], dialog, [role="dialog"]';

function resizeSlot(target: EventTarget | null): HTMLElement | null {
  if (!(target instanceof Element) || target.closest(unavailable)) return null;
  return target.closest<HTMLElement>(
    '.window-slot:is([data-place="tile"], [data-place="tab"])',
  );
}

/** Snapshot pane space in viewport pixels and the scale back to layout pixels. */
export function measureGutter(
  split: Split,
  element: HTMLElement,
  gutter: HTMLElement,
) {
  const row = split.axis === 'row';
  const box = element.getBoundingClientRect();
  const gap = gutter.getBoundingClientRect();
  const gutterLength = row ? gap.width : gap.height;
  const scale = gutterLength / GUTTER;
  const length =
    (row ? box.width : box.height) - gutterLength * (split.children.length - 1);
  return { box, gap, length, scale };
}

/** Tracks one captured pointer through its final sample, or cancels without applying it. */
export function trackResize(
  event: PointerEvent,
  capture: HTMLElement,
  current: () => boolean,
  sample: (dx: number, dy: number) => void,
  done: (apply: boolean) => void,
): (() => void) | null {
  const view = capture.ownerDocument.defaultView;
  const pointer = event.pointerId;
  const button = event.button;
  const buttons = event.buttons;
  if (!view || event.defaultPrevented) return null;
  try {
    capture.setPointerCapture(pointer);
  } catch {
    return null;
  }
  event.preventDefault();
  event.stopPropagation();
  const startX = event.clientX;
  const startY = event.clientY;
  let x = startX;
  let y = startY;
  const aim = (event: PointerEvent) => {
    if (x === event.clientX && y === event.clientY) return;
    x = event.clientX;
    y = event.clientY;
    sample(x - startX, y - startY);
  };

  const listeners = new AbortController();
  const options = { capture: true, signal: listeners.signal };
  const finish = (apply = false) => {
    if (listeners.signal.aborted) return;
    listeners.abort();
    if (capture.hasPointerCapture(pointer))
      capture.releasePointerCapture(pointer);
    done(apply && current());
  };
  const cancel = (event: PointerEvent) => {
    if (event.pointerId === pointer) finish();
  };
  view.addEventListener(
    'pointermove',
    (event) => {
      if (event.pointerId !== pointer) return;
      if (event.buttons !== buttons || !current()) return finish();
      aim(event);
    },
    options,
  );
  view.addEventListener(
    'pointerup',
    (event) => {
      if (event.pointerId !== pointer) return;
      if (event.button !== button || !current()) return finish();
      aim(event);
      finish(true);
    },
    options,
  );
  view.addEventListener('pointercancel', cancel, options);
  capture.addEventListener('lostpointercapture', cancel, options);
  view.addEventListener(
    'blur',
    (event) => {
      if (event.target === view) finish();
    },
    options,
  );
  view.addEventListener(
    'keydown',
    (event) => {
      if (event.key !== 'Escape') return;
      event.preventDefault();
      event.stopImmediatePropagation();
      finish();
    },
    options,
  );
  return () => finish();
}

/** Horizontal divider centres in the tiled branches immediately beside this stack. */
function dividerStops(
  stack: HTMLElement,
  here: DOMRect,
  clip: DOMRect,
): number[] {
  const stops: number[] = [];
  let left = true,
    right = true;
  for (
    let part = stack.closest('.split.row > .part');
    part && (left || right);
    part = part.parentElement?.closest('.split.row > .part') ?? null
  ) {
    for (const side of ['left', 'right'] as const) {
      if (!(side === 'left' ? left : right)) continue;
      // A gutter is between the two parts. Stop on this side at the first neighbour.
      const neighbor =
        side === 'left'
          ? part.previousElementSibling?.previousElementSibling
          : part.nextElementSibling?.nextElementSibling;
      if (!neighbor?.classList.contains('part')) continue;
      if (side === 'left') left = false;
      else right = false;
      for (const gutter of neighbor.querySelectorAll(
        '.split.column > .gutter',
      )) {
        if (gutter.closest(unavailable)) continue;
        const box = gutter.getBoundingClientRect();
        const y = box.top + box.height / 2;
        if (
          box.width &&
          box.right > clip.left &&
          box.left < clip.right &&
          y > Math.max(here.top, clip.top) &&
          y < Math.min(here.bottom, clip.bottom) &&
          getComputedStyle(gutter).visibility === 'visible'
        )
          stops.push(y - here.top);
      }
    }
  }
  return stops;
}

type Grab = {
  base: Tile;
  cursor: string;
  capture: HTMLElement;
  select?: string;
  plan: (dx: number, dy: number) => ResizePreview;
};

function gutterGrab(
  event: PointerEvent,
  base: Tile,
  viewport: HTMLElement,
  layout: DOMRect,
): Grab | null {
  const target = event.target;
  if (!(target instanceof Element) || target.closest(unavailable)) return null;
  const gutter = target.closest<HTMLElement>('.split > .gutter');
  const element = gutter?.parentElement;
  const before = gutter?.previousElementSibling;
  if (
    !gutter ||
    !element?.dataset.tile ||
    !before ||
    !viewport.contains(gutter)
  )
    return null;

  const path = trail(base, element.dataset.tile);
  const split = path.at(-1);
  const at = Number(gutter.dataset.index);
  if (
    split?.kind !== 'split' ||
    path.some((tile) => tile.kind === 'canvas') ||
    !Number.isInteger(at) ||
    at < 0 ||
    at + 1 >= split.children.length
  )
    return null;

  const { box, gap, length } = measureGutter(split, element, gutter);
  if (
    !(length > 0 && Number.isFinite(length)) ||
    !gap.width ||
    !gap.height ||
    gap.right <= layout.left ||
    gap.left >= layout.right ||
    gap.bottom <= layout.top ||
    gap.top >= layout.bottom ||
    getComputedStyle(gutter).visibility !== 'visible'
  )
    return null;

  const row = split.axis === 'row';
  const part = before.getBoundingClientRect();
  const plan = planGutter(split, at, length, {
    viewport: layout.width,
    start: row ? part.left - layout.left : part.top - box.top,
    dividerStops: row ? undefined : dividerStops(element, box, layout),
  });
  const previewSizes = splitPreview(path.slice(0, -1), split);
  return {
    base,
    cursor: row ? 'ew-resize' : 'ns-resize',
    capture: gutter,
    plan: (dx, dy) => {
      const delta = row ? dx : dy;
      const { sizes, snapX, snapY } = plan(delta);
      return {
        root: previewSizes(sizes),
        shift: 0,
        snapX,
        snapY: snapY === undefined ? undefined : box.top - layout.top + snapY,
      };
    },
  };
}

function edgeGrab(
  event: PointerEvent,
  board: Board,
  handle: HTMLElement,
  viewport: HTMLElement,
  layout: DOMRect,
  viewOffset: number,
): Grab | null {
  const slot = resizeSlot(event.target);
  const id = slot?.dataset.id;
  if (!slot || !id || !board.windows[id] || !viewport.contains(slot))
    return null;

  const startX = event.clientX;
  const startY = event.clientY;
  const box = slot.getBoundingClientRect();
  if (!box.width || !box.height) return null;
  const edges: ResizeEdges = {
    x: third((startX - box.left) / box.width),
    y: third((startY - box.top) / box.height),
  };
  if (!edges.x && !edges.y) return null;
  const { width } = layout;
  if (!(width > 0)) return null;

  const stacks = new Map<string, HTMLElement>();
  if (edges.y) {
    for (
      let node = slot.parentElement;
      node && node !== viewport;
      node = node.parentElement
    ) {
      if (node.matches('.split.column[data-tile]'))
        stacks.set(node.dataset.tile!, node);
    }
  }
  let stackBox: DOMRect | undefined;
  const base = board.root;
  let stackTop = 0;
  const plan = planResize(
    base,
    id,
    edges,
    width,
    (id) => {
      stackBox = stacks.get(id)?.getBoundingClientRect();
      return stackBox?.height ?? 0;
    },
    {
      viewOffset,
      dividerStops: (id) => {
        const stack = stacks.get(id);
        if (!stack || !stackBox) return [];
        stackTop = stackBox.top - layout.top;
        return dividerStops(stack, stackBox, layout);
      },
    },
  );
  if (!plan) return null;
  const { x, y } = plan.edges;
  const cursor = x
    ? y
      ? x === y
        ? 'nwse-resize'
        : 'nesw-resize'
      : 'ew-resize'
    : 'ns-resize';

  return {
    base,
    cursor,
    capture: handle,
    select: id,
    plan: (dx, dy) => {
      const next = plan.sample(dx, dy);
      if (next.snapY !== undefined) next.snapY += stackTop;
      return next;
    },
  };
}

/** From BoardView's pointerdown capture. Preview shift is relative to its starting camera offset. */
export function resizeGrab(
  event: PointerEvent,
  board: Board,
  viewport: HTMLElement,
  viewOffset: number,
  preview: (state: ResizePreview | null) => void,
  commit: (base: Tile, next: Tile) => void,
): (() => void) | null {
  const handle = event.currentTarget;
  if (
    event.defaultPrevented ||
    event.altKey ||
    event.shiftKey ||
    event.metaKey ||
    board.root.kind === 'canvas' ||
    board.expanded ||
    board.lifted ||
    !(handle instanceof HTMLElement)
  )
    return null;
  const gutter = event.button === 0 && event.buttons === 1 && !event.ctrlKey;
  const edge = event.button === 2 && event.buttons === 2 && event.ctrlKey;
  if (!gutter && !edge) return null;

  const layout = viewport.getBoundingClientRect();
  const grab = gutter
    ? gutterGrab(event, board.root, viewport, layout)
    : edgeGrab(event, board, handle, viewport, layout, viewOffset);
  if (!grab) return null;
  const { base, capture, cursor, plan } = grab;
  const current = () =>
    capture.isConnected &&
    board.root === base &&
    !board.expanded &&
    !board.lifted;
  let state: ResizePreview = { root: base, shift: 0 };
  const cancel = trackResize(
    event,
    capture,
    current,
    (dx, dy) => {
      const next = plan(dx, dy);
      if (
        next.root === state.root &&
        next.shift === state.shift &&
        next.snapX?.kind === state.snapX?.kind &&
        next.snapX?.at === state.snapX?.at &&
        next.snapY === state.snapY
      )
        return;
      preview((state = next));
    },
    (apply) => {
      delete handle.dataset.resizeGrab;
      handle.style.removeProperty('--resize-grab-cursor');
      try {
        if (apply && state.root !== base) commit(base, state.root);
      } finally {
        preview(null);
      }
    },
  );
  if (!cancel) return null;
  if (grab.select) board.select(grab.select);
  handle.dataset.resizeGrab = cursor;
  handle.style.setProperty('--resize-grab-cursor', cursor);
  preview(state);
  if (gutter) capture.focus({ preventScroll: true });
  return cancel;
}
