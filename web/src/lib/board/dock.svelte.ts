import { flushSync } from 'svelte';
import { CHIP, GRAB, slotOf, type Board, type ChipKind } from './board.svelte';
import { windowOfHost } from '../tiles/hosts';
import { tileTitle, windowName, windowTitle } from '../tiles/title';
import {
  addTab,
  canvasOf,
  childrenOf,
  columnRow,
  directColumnIndex,
  extendBeside,
  find,
  frameOf,
  LEAST,
  leaf,
  pathTo,
  remove,
  shape,
  splitBeside,
  swap,
  trail,
  update,
  valid,
  windows,
  type ColumnExtent,
  type Side,
  type Tile,
} from '../tiles/tree';

export type Where = Side | 'tab';
type Box = { left: number; top: number; width: number; height: number };
type Size = { width: number; height: number };

/**
 * Where a carried window or tile would land if let go now, and what of the
 * target it would take (none drawn when it is the carried window itself
 * that shows where). `index` is a tab's place, `swap` the window it would
 * trade places with, and a `refused` drop would squeeze a tile under LEAST.
 * `caret` marks a tab's place, and `strips` are the edges that reach beside
 * an ancestor.
 */
export type Drop = {
  target: string;
  where: Where;
  preview: Box | null;
  index?: number;
  swap?: string;
  refused?: boolean;
  caret?: Box;
  strips?: { box: Box; lit: boolean }[];
  extend?: ColumnExtent;
};

/** Wrappers may flatten on landing, but windows and canvases must survive. */
function keepsCarried(next: Tile, carried: Tile): boolean {
  if (carried.kind === 'leaf') return !!pathTo(next, carried.window);
  if (carried.kind === 'canvas' && !find(next, carried.id)) return false;
  return childrenOf(carried).every((child) => keepsCarried(next, child));
}

const GUIDE = 34;
const GAP = 6;
const START = 8;
/** How far in from a tiled window's edge splits beside it; further in joins it as a tab. */
const BAND = 0.25;
/** Each ancestor sharing an edge takes this much of it, the outermost at the very edge. */
const STRIP = 12;
/** How far past where a target was chosen the pointer goes before another takes over. */
const SLACK = 8;
/** How far off a tile, as in the gap between two, still aims at it. */
const NEAR = 9;
/** How far a section's frame (its header, its padding) sets its edge off the tiles in it. */
const FRAME = 40;

/** The guide boxes around `box`'s centre, the middle one the tab. */
export function guideBoxes(box: Box): Record<Where, Box> {
  const x = box.left + box.width / 2 - GUIDE / 2;
  const y = box.top + box.height / 2 - GUIDE / 2;
  const step = GUIDE + GAP;
  const at = (dx: number, dy: number) => ({
    left: x + dx * step,
    top: y + dy * step,
    width: GUIDE,
    height: GUIDE,
  });
  return {
    tab: at(0, 0),
    left: at(-1, 0),
    right: at(1, 0),
    top: at(0, -1),
    bottom: at(0, 1),
  };
}

function inside(box: Box, x: number, y: number) {
  return (
    x >= box.left &&
    x < box.left + box.width &&
    y >= box.top &&
    y < box.top + box.height
  );
}

/** What `where` would take of `box`: a half for a side, all of it for a tab. */
export function half(box: Box, where: Where): Box {
  const { left, top, width, height } = box;
  if (where === 'left') return { left, top, width: width / 2, height };
  if (where === 'right')
    return { left: left + width / 2, top, width: width / 2, height };
  if (where === 'top') return { left, top, width, height: height / 2 };
  if (where === 'bottom')
    return { left, top: top + height / 2, width, height: height / 2 };
  return box;
}

/** The `STRIP` wide band `step` strips in from `side` of `box`. */
function strip(box: Box, side: Side, step: number): Box {
  const { left, top, width, height } = box;
  const by = step * STRIP;
  if (side === 'left') return { left: left + by, top, width: STRIP, height };
  if (side === 'right')
    return { left: left + width - by - STRIP, top, width: STRIP, height };
  if (side === 'top') return { left, top: top + by, width, height: STRIP };
  return { left, top: top + height - by - STRIP, width, height: STRIP };
}

function edgeOf(box: Box, side: Side) {
  return side === 'left'
    ? box.left
    : side === 'right'
      ? box.left + box.width
      : side === 'top'
        ? box.top
        : box.top + box.height;
}

/** The side of `box` nearest the point, how far in that is as a share of the box, and in pixels. */
function nearest(
  box: Box,
  x: number,
  y: number,
): { side: Side; share: number; px: number } {
  const px: Record<Side, number> = {
    left: x - box.left,
    right: box.left + box.width - x,
    top: y - box.top,
    bottom: box.top + box.height - y,
  };
  const share = (side: Side) =>
    px[side] / (side === 'left' || side === 'right' ? box.width : box.height);
  const side = (Object.keys(px) as Side[]).reduce((near, side) =>
    share(side) < share(near) ? side : near,
  );
  return { side, share: share(side), px: Math.max(0, px[side]) };
}

/**
 * The tiles laid out side by side: leaves and tabs, and canvases when
 * `canvases`; never what sits on a canvas. A tabs tile showing more than a
 * window comes after what it shows, which is laid out too.
 */
function frames(tile: Tile, canvases: boolean): Tile[] {
  if (tile.kind === 'split')
    return tile.children.flatMap((child) => frames(child, canvases));
  if (tile.kind === 'tabs') {
    const shown = tile.children.find((child) => child.id === tile.active);
    return [
      ...(shown && shown.kind !== 'leaf' ? frames(shown, canvases) : []),
      tile,
    ];
  }
  return tile.kind !== 'canvas' || canvases ? [tile] : [];
}

/** The window a tile shows, when it shows one. */
function shown(tile: Tile | undefined): string | null {
  if (tile?.kind === 'tabs')
    return shown(tile.children.find((child) => child.id === tile.active));
  return tile?.kind === 'leaf' ? tile.window : null;
}

const sides: Record<Side, string> = {
  left: 'left of',
  right: 'right of',
  top: 'above',
  bottom: 'below',
};

/**
 * `guides` is the box of a window on a canvas under the pointer: there it docks
 * only when let go on one of the five small guides drawn over it. `hint` says
 * in words what letting go would do, and `home` is where the carried thing
 * goes back to if let go now, outlined as a drop would be. `slot` is the
 * place it was carried from while the pointer is still in it: nothing is
 * lifted yet, and the board stays as it was.
 */
export type Carry = {
  title: string;
  x: number;
  y: number;
  flow: boolean;
  drop: Drop | null;
  guides: Box | null;
  hint: string | null;
  home: Box | null;
  slot: Box | null;
};

type Aim = Pick<Carry, 'drop' | 'guides' | 'hint'> & { sticky?: boolean };

/** What a press carries: how it starts, aims, lands, and goes back. */
type Grip = {
  title: string;
  flow: boolean;
  home: Box | null;
  width?: number;
  start: () => void;
  aim: (x: number, y: number, shift: boolean) => Aim;
  land: (drop: Drop, at: { x: number; y: number }) => void;
  back: () => void;
};

function keyOf(drop: Drop | null) {
  return drop
    ? [
        drop.target,
        drop.where,
        drop.index,
        drop.swap,
        drop.refused,
        drop.extend === undefined ? '' : 'extend',
      ].join(' ')
    : '';
}

/**
 * A window carried by its header (or its tab) over the board, a canvas by
 * its grip, or a chat's chip torn off into a window. A window on a canvas is still moved by Svelte Flow as it is
 * carried; this only watches where the pointer goes, and docks it if it ends
 * somewhere else. A tiled window is lifted out of the layout, and aimed at
 * the layout without it.
 */
export class Dock {
  carry = $state.raw<Carry | null>(null);
  #board: () => Board;
  #root: () => HTMLElement | undefined;
  #end: (() => void) | null = null;
  /** What this carry has looked up, by selector, and what lies under the point it last looked at; the layout holds still while it lasts. */
  #extent: ColumnExtent | null = null;
  #found = new Map<string, HTMLElement>();
  #point: { x: number; y: number; under: Element[] } | null = null;

  constructor(board: () => Board, root: () => HTMLElement | undefined) {
    this.#board = board;
    this.#root = root;
  }

  /** From a pointerdown on the board, in the capture phase. */
  press(event: PointerEvent) {
    // What fills the board stays put until it goes back.
    if (
      event.button !== 0 ||
      event.ctrlKey ||
      event.metaKey ||
      this.#end ||
      this.#board().expanded
    )
      return;
    const under = event.target as Element;
    // ⌥ carries a tiled window from anywhere in it, as it moves a window on a canvas.
    if (event.altKey)
      return this.#pressWindow(
        event,
        under.closest<HTMLElement>('.window-host'),
        null,
        true,
      );
    const chip = under.closest<HTMLElement>('[data-chip]');
    if (chip && !under.closest('.pane, .list, .tip'))
      return this.#pressChip(event, chip);
    const grip = under.closest<HTMLElement>('[data-dock-tile]');
    if (grip?.dataset.dockTile && !under.closest('input, .nodrag'))
      return this.#pressTile(event, grip.dataset.dockTile);
    const tab = under.closest<HTMLElement>('[data-dock-window]');
    const handle = tab ?? under.closest<HTMLElement>('.window-handle');
    if (
      !handle ||
      (!tab && under.closest('button, input, select, textarea, a, .nodrag'))
    )
      return;
    this.#pressWindow(event, handle, tab, false);
  }

  /** Carries the window `handle` is in, or `tab` names; a press `anywhere` in a window carries only a tiled one. */
  #pressWindow(
    event: PointerEvent,
    handle: HTMLElement | null,
    tab: HTMLElement | null,
    anywhere: boolean,
  ) {
    if (!handle) return;
    const board = this.#board();
    const window = tab?.dataset.dockWindow ?? windowOfHost(board.id, handle);
    if (!window) return;
    const tile = pathTo(board.root, window)?.at(-1);
    if (!tile) return;
    const place = board.placeOf(window);
    if (anywhere && place !== 'tile' && place !== 'tab') return;
    // Only a window alone on a canvas is dragged by the canvas itself; one in a group is carried out of it.
    const flow = !tab && place === 'canvas';
    const tiled = place === 'tile' || place === 'tab' || place === 'group';
    const isColumn =
      columnRow(board.root) && directColumnIndex(board.root, tile) >= 0;
    // Keep a whole column in place until release so its neighbours don't resize under the pointer.
    const lifts = tiled && !isColumn && windows(board.root).length > 1;
    let before = board.root;
    let slots = new Map<string, Box>();
    // Its own size, not as zoomed on a canvas: what `board.move` gives it on the canvas it lands on.
    const host = this.#host(window);
    const size = host
      ? { width: host.offsetWidth, height: host.offsetHeight }
      : null;
    this.#carry(event, {
      title: windowTitle(board.windows[window]),
      flow,
      home: tiled ? this.#slot(board.root, window) : null,
      width: size?.width,
      start: () => {
        before = board.root;
        if (tiled) slots = this.#slots(before);
        if (!lifts) return;
        board.lift(window);
        flushSync();
      },
      aim: (x, y, shift) =>
        this.#overCanvas(x, y, window) && !this.#groupAt(x, y, window)
          ? this.#onCanvas(window, flow, before, size, x, y)
          : this.#aimWindow(window, before, slots, x, y, shift),
      land: (drop, at) => {
        if (drop.swap) {
          board.unlift();
          board.swap(window, drop.swap);
        } else if (flow) {
          // Svelte Flow ends its own drag on this release; docking after it keeps that from landing on a window gone elsewhere.
          setTimeout(() =>
            this.#board().move(window, drop.target, drop.where, {
              at,
              index: drop.index,
              extend: drop.extend,
            }),
          );
        } else
          board.move(window, drop.target, drop.where, {
            at,
            index: drop.index,
            extend: drop.extend,
          });
      },
      back: () => board.unlift(),
    });
    if (!flow) event.preventDefault();
  }

  /**
   * Tears a chat's chip (`slot`) off into a window of its own, carried as a
   * window is and made only where it lands; over the chip it stays one. Its
   * press selects nothing and still clicks, so a click opens the chip's menu.
   */
  #pressChip(event: PointerEvent, slot: HTMLElement) {
    const board = this.#board();
    const parent = windowOfHost(board.id, slot);
    const record = parent ? board.windows[parent] : undefined;
    const home = slot.firstElementChild?.getBoundingClientRect();
    if (!parent || record?.type !== 'session' || !home) return;
    const chip = slot.dataset.chip as ChipKind;
    const window = `chip:${parent}:${chip}`;
    this.#carry(event, {
      title: windowTitle({ type: 'chip', data: { chip } }),
      flow: false,
      home,
      width: CHIP.width,
      start: () => {},
      aim: (x, y) => {
        if (inside(home, x, y))
          return { drop: null, guides: null, hint: 'stays put' };
        const before = board.root;
        return this.#overCanvas(x, y, window) && !this.#groupAt(x, y, window)
          ? this.#onCanvas(window, false, before, CHIP, x, y)
          : this.#aimWindow(window, before, new Map(), x, y, false);
      },
      land: (drop, at) =>
        board.undockChip(
          record.data.sessionId,
          chip,
          parent,
          drop.target,
          drop.where,
          { at, index: drop.index, extend: drop.extend },
        ),
      back: () => {},
    });
    event.preventDefault();
  }

  /** Stops a carry in progress, as when the board goes; a lifted window goes back. */
  cancel() {
    this.#end?.();
  }

  /** Carries a whole tile (a canvas by its grip, a section by its header, a tab holding more than a window), lifted out of the layout as a window is. */
  #pressTile(event: PointerEvent, id: string) {
    const board = this.#board();
    const tile = find(board.root, id);
    if (!tile || tile === board.root) return;
    event.preventDefault();
    event.stopPropagation();
    let before = board.root;
    let rest = before;
    this.#carry(event, {
      title: tileTitle(tile, board.windows),
      flow: false,
      home: this.#box(id),
      start: () => {
        before = board.root;
        if (columnRow(before) && directColumnIndex(before, tile) >= 0)
          rest = update(before, id, () => null);
        else {
          board.lift(id);
          flushSync();
          rest = board.root;
        }
      },
      aim: (x, y) => this.#aimTile(tile, before, rest, x, y),
      land: (drop) =>
        board.moveTile(id, drop.target, drop.where, drop.index, drop.extend),
      back: () => board.unlift(),
    });
  }

  #carry(event: PointerEvent, grip: Grip) {
    const root = this.#board().root;
    if (root.kind !== 'canvas') {
      const viewport =
        this.#root()?.querySelector<HTMLElement>(
          ':scope > .layout',
        )?.clientWidth;
      const width = grip.width || grip.home?.width;
      if (viewport && width) this.#extent = { width, viewport };
    }
    const start = { x: event.clientX, y: event.clientY };
    const pointer = event.pointerId;
    let carried = false;
    // Start planning once the pointer leaves the slot it was carried from.
    let started = false;
    let last = start;
    let anchor = start;
    let sticky = false;

    const aim = (x: number, y: number, shift: boolean) => {
      last = { x, y };
      if (!started && grip.home && inside(grip.home, x, y)) {
        this.carry = {
          title: grip.title,
          x,
          y,
          flow: grip.flow,
          drop: null,
          guides: null,
          hint: 'stays put',
          home: null,
          slot: grip.home,
        };
        return;
      }
      if (!started) {
        started = true;
        grip.start();
        this.#forget();
      }
      const view = this.#root()?.getBoundingClientRect();
      const next: Aim =
        view && inside(view, x, y)
          ? grip.aim(x, y, shift)
          : { drop: null, guides: null, hint: 'stays put' };
      const held = this.carry;
      // A sticky target holds until the pointer is SLACK past where it was last chosen.
      if (
        held?.drop &&
        sticky &&
        keyOf(next.drop) !== keyOf(held.drop) &&
        Math.hypot(x - anchor.x, y - anchor.y) < SLACK
      ) {
        this.carry = { ...held, x, y };
        return;
      }
      anchor = { x, y };
      sticky = !!next.sticky;
      this.carry = {
        title: grip.title,
        x,
        y,
        flow: grip.flow,
        drop: next.drop,
        guides: next.guides,
        hint: next.hint,
        home: next.drop ? null : grip.home,
        slot: null,
      };
    };
    const move = (moved: PointerEvent) => {
      if (moved.pointerId !== pointer) return;
      if (carried && moved.buttons & 2) return back();
      if (
        !carried &&
        Math.hypot(moved.clientX - start.x, moved.clientY - start.y) < START
      )
        return;
      carried = true;
      aim(moved.clientX, moved.clientY, moved.shiftKey);
    };
    const up = (lifted: PointerEvent) => {
      if (lifted.pointerId !== pointer) return;
      const drop = carried ? this.carry?.drop : null;
      done();
      if (!carried) return;
      // A carried window's click is not a click on its header.
      addEventListener('click', swallow, { capture: true, once: true });
      setTimeout(() =>
        removeEventListener('click', swallow, { capture: true }),
      );
      if (!drop || drop.refused) return grip.back();
      grip.land(drop, { x: lifted.clientX, y: lifted.clientY });
    };
    const back = () => {
      done();
      if (carried) grip.back();
    };
    const key = (pressed: KeyboardEvent) => {
      if (!carried) return;
      if (pressed.key === 'Shift')
        return aim(last.x, last.y, pressed.type === 'keydown');
      if (pressed.key !== 'Escape' || pressed.type !== 'keydown') return;
      pressed.preventDefault();
      pressed.stopPropagation();
      back();
    };
    const menu = (opened: MouseEvent) => {
      if (carried) opened.preventDefault();
      back();
    };
    const done = () => {
      this.carry = null;
      this.#end = null;
      this.#extent = null;
      this.#forget();
      removeEventListener('pointermove', move);
      removeEventListener('pointerup', up);
      removeEventListener('pointercancel', back);
      removeEventListener('keydown', key, { capture: true });
      removeEventListener('keyup', key, { capture: true });
      removeEventListener('contextmenu', menu, { capture: true });
    };
    addEventListener('pointermove', move);
    addEventListener('pointerup', up);
    addEventListener('pointercancel', back);
    addEventListener('keydown', key, { capture: true });
    addEventListener('keyup', key, { capture: true });
    addEventListener('contextmenu', menu, { capture: true });
    this.#end = back;
  }

  /**
   * What is under the point, top first, through `window` when it is the one
   * carried: on a canvas it rides under the pointer, its own node with it,
   * edges and ends included (not a group's, whose other windows stay targets).
   */
  #stack(x: number, y: number, window: string | null): Element[] {
    const host = window ? this.#host(window) : null;
    const node = host?.closest('.svelte-flow__node');
    const carried = node && !node.querySelector('.group') ? node : host;
    const riding = (element: Element) => !!carried && carried.contains(element);
    if (this.#point?.x !== x || this.#point.y !== y)
      this.#point = { x, y, under: document.elementsFromPoint(x, y) };
    return this.#point.under.filter((element) => !riding(element));
  }

  /** What is on top at the point, when that is on the board. */
  #under(x: number, y: number, window: string | null): Element | null {
    const under = this.#stack(x, y, window)[0];
    return under && this.#root()?.contains(under) ? under : null;
  }

  /** The group of windows on a canvas under the point. */
  #groupAt(x: number, y: number, window: string | null): Tile | null {
    const group = this.#under(x, y, window)?.closest<HTMLElement>(
      '.group[data-section]',
    );
    return group ? find(this.#board().root, group.dataset.section!) : null;
  }

  #overCanvas(x: number, y: number, window: string) {
    return !!this.#under(x, y, window)?.closest('.canvas-tile');
  }

  /**
   * Over a canvas: onto a guide of a window there, or onto the canvas itself.
   * A tiled window near the edge of a canvas inside the layout splits beside
   * it instead, as beside any tile. `size` is the carried window's own size,
   * for where it would land on the canvas.
   */
  #onCanvas(
    window: string,
    flow: boolean,
    before: Tile,
    size: Size | null,
    x: number,
    y: number,
  ): Aim {
    const root = this.#board().root;
    const rest = remove(before, window);
    const carried = leaf(window);
    const extension = this.#extendAt(carried, before, rest, x, y);
    if (extension) return extension;
    const { drop, guides } = this.#dropAt(window, flow, size, x, y);
    const onto = drop && find(rest, drop.target);
    const box =
      onto?.kind === 'canvas' &&
      onto.id !== root.id &&
      !guides &&
      !flow &&
      !canvasOf(root, onto.id)
        ? this.#box(onto.id)
        : null;
    if (box && onto) {
      const { side, share, px } = nearest(box, x, y);
      if (share < BAND)
        return this.#beside(
          carried,
          before,
          rest,
          { tile: onto, box },
          side,
          px,
        );
    }
    if (!drop || !onto)
      return {
        drop: null,
        guides,
        hint: flow ? null : guides ? 'drop on a guide to dock' : 'stays put',
      };
    // A canvas tab drop places the window freely, even on its own canvas.
    // Side guides there can grow their group in Board.move; don't squeeze
    // against the unexpanded preview tree.
    if (onto.kind !== 'canvas' || drop.where !== 'tab') {
      const next =
        drop.where === 'tab'
          ? addTab(rest, onto.id, carried, drop.index)
          : splitBeside(rest, onto.id, carried, drop.where);
      if (!valid(next) || !keepsCarried(next, carried))
        return { drop: null, guides, hint: "can't drop here" };
    }
    return { drop, guides, hint: this.#saying(drop) };
  }

  /**
   * Aiming a window at the tiles: near an edge (BAND) it splits beside that
   * tile, or beside an ancestor sharing the edge in its last STRIPs; in the
   * middle it joins the tile as a tab, on the title bar or the tab strip at
   * that place; with Shift it trades places with the window there. `before`
   * is the layout as it was before the window was lifted out of it, and
   * `slots` where each window showed in it.
   */
  #aimWindow(
    window: string,
    before: Tile,
    slots: Map<string, Box>,
    x: number,
    y: number,
    shift: boolean,
  ): Aim {
    const board = this.#board();
    const rest = remove(before, window);
    const extension =
      !shift && this.#extendAt(leaf(window), before, rest, x, y);
    if (extension) return extension;
    const section = this.#sectionAt(leaf(window), before, rest, x, y);
    if (section) return section;
    // Over a group on a canvas, its own tiles come first.
    const frame = this.#frameAt(
      frames(this.#groupAt(x, y, window) ?? board.root, false),
      x,
      y,
    );
    if (!frame) return { drop: null, guides: null, hint: 'stays put' };
    const { tile, box } = frame;
    const other = shown(tile);
    // A swap puts the window where the other one was before the lift, not where it shows now.
    if (shift && other && pathTo(rest, other) && pathTo(before, other))
      return this.#judge(
        leaf(window),
        before,
        {
          target: tile.id,
          where: 'tab',
          swap: other,
          preview: slots.get(other) ?? box,
        },
        swap(before, window, other),
        `swap with ${windowName(other, this.#board().windows)}`,
      );
    return this.#aimAt(leaf(window), before, rest, frame, x, y);
  }

  /** Aiming a whole tile at the tiles laid out around it, as a window is aimed; `before` is the layout before it was lifted. */
  #aimTile(tile: Tile, before: Tile, rest: Tile, x: number, y: number): Aim {
    const board = this.#board();
    const extension = this.#extendAt(tile, before, rest, x, y);
    if (extension) return extension;
    const section = this.#sectionAt(tile, before, rest, x, y);
    if (section) return section;
    const frame = this.#frameAt(frames(board.root, true), x, y);
    if (!frame) return { drop: null, guides: null, hint: 'stays put' };
    return this.#aimAt(tile, before, rest, frame, x, y);
  }

  /**
   * In the outer left or right edge of a top-level tiled column, adds another
   * scrolling column beside it. Nested edges keep their ordinary split strips.
   */
  #extendAt(
    carried: Tile,
    before: Tile,
    rest: Tile,
    x: number,
    y: number,
  ): Aim | null {
    const root = this.#board().root;
    const extent = this.#extent;
    if (root.kind === 'canvas' || !extent) return null;
    const columns = columnRow(root) ? root.children : [root];
    let nearest:
      | { tile: Tile; box: Box; side: 'left' | 'right'; distance: number }
      | undefined;
    for (const tile of columns) {
      const box = this.#box(tile.id);
      if (!box || y < box.top - NEAR || y > box.top + box.height + NEAR)
        continue;
      const edges = [
        { side: 'left' as const, distance: x - box.left },
        { side: 'right' as const, distance: box.left + box.width - x },
      ];
      for (const edge of edges)
        if (
          edge.distance >= -NEAR &&
          edge.distance <= STRIP &&
          (!nearest || Math.abs(edge.distance) < Math.abs(nearest.distance))
        )
          nearest = { tile, box, ...edge };
    }
    if (!nearest || !find(rest, nearest.tile.id)) return null;
    const edge =
      nearest.side === 'left'
        ? nearest.box.left
        : nearest.box.left + nearest.box.width;
    const drop: Drop = {
      target: nearest.tile.id,
      where: nearest.side,
      preview: null,
      caret: {
        left: edge - 1.5,
        top: nearest.box.top,
        width: 3,
        height: nearest.box.height,
      },
      extend: extent,
    };
    return this.#judge(
      carried,
      before,
      drop,
      extendBeside(
        before,
        rest,
        nearest.tile.id,
        carried,
        nearest.side,
        extent,
      ),
      columnRow(before) && directColumnIndex(before, carried) >= 0
        ? `move column ${sides[nearest.side]} ${this.#describe(nearest.tile)}`
        : `add scrolling column to the ${nearest.side}`,
    );
  }

  /**
   * Aiming `carried` at `frame`, `rest` being the layout without it: near an
   * edge it splits beside the frame or an ancestor, in the middle or on the
   * title bar or tab strip it joins the frame as a tab.
   */
  #aimAt(
    carried: Tile,
    before: Tile,
    rest: Tile,
    frame: { tile: Tile; box: Box },
    x: number,
    y: number,
  ): Aim {
    const { tile, box } = frame;
    // A direct column can still be drawn even though it is out of the drop tree.
    if (!find(rest, tile.id))
      return { drop: null, guides: null, hint: 'stays put' };
    x = Math.min(Math.max(x, box.left), box.left + box.width);
    y = Math.min(Math.max(y, box.top), box.top + box.height);
    const tabbed = (index: number) => addTab(rest, tile.id, carried, index);
    const head = this.#head(tile);
    if (head && y <= head.top + head.height) {
      const { index, caret } = this.#caret(tile, head, x);
      const drop: Drop = {
        target: tile.id,
        where: 'tab',
        index,
        preview: box,
        caret,
      };
      return this.#judge(
        carried,
        before,
        drop,
        tabbed(index),
        this.#saying(drop),
      );
    }
    const { side, share, px } = nearest(box, x, y);
    if (share >= BAND) return this.#asTab(carried, before, rest, tile, box);
    return this.#beside(carried, before, rest, frame, side, px);
  }

  /** Over a section's header in the tiles, `carried` joins the section as a tab. */
  #sectionAt(
    carried: Tile,
    before: Tile,
    rest: Tile,
    x: number,
    y: number,
  ): Aim | null {
    const head = this.#under(
      x,
      y,
      carried.kind === 'leaf' ? carried.window : null,
    )?.closest<HTMLElement>('[data-section] > .section-head');
    const id = head?.parentElement?.dataset.section;
    const section = id ? find(rest, id) : null;
    const box = id && this.#box(id);
    return section && box
      ? this.#asTab(carried, before, rest, section, box)
      : null;
  }

  /** `carried` joining `tile` as its last tab. */
  #asTab(carried: Tile, before: Tile, rest: Tile, tile: Tile, box: Box): Aim {
    const index = tile.kind === 'tabs' ? tile.children.length : 1;
    return this.#judge(
      carried,
      before,
      { target: tile.id, where: 'tab', index, preview: box },
      addTab(rest, tile.id, carried, index),
      `tab beside ${this.#describe(tile)}`,
    );
  }

  /** Splitting beside the frame, or beside a surviving ancestor whose strip `px` is in. */
  #beside(
    carried: Tile,
    before: Tile,
    rest: Tile,
    frame: { tile: Tile; box: Box },
    side: Side,
    px: number,
  ): Aim {
    const make = (target: string) =>
      find(rest, target) ? splitBeside(rest, target, carried, side) : null;
    const root = this.#board().root;
    const path = trail(root, frame.tile.id);
    const edge = edgeOf(frame.box, side);
    const own = make(frame.tile.id);
    const seen = new Set(own ? [shape(own)] : []);
    const chain: Tile[] = [];
    for (let at = path.length - 2; at >= 0; at--) {
      const box = this.#box(path[at].id);
      if (!box || Math.abs(edgeOf(box, side) - edge) > FRAME) break;
      const next = make(path[at].id);
      const made = next && shape(next);
      if (!made || seen.has(made)) continue;
      seen.add(made);
      chain.push(path[at]);
    }
    // At a column boundary its insertion strip comes before the ancestor strips.
    const column = columnRow(root) ? path[1] : root;
    const columnBox = chain.length && column && this.#box(column.id);
    const inset =
      columnBox && (side === 'left' || side === 'right')
        ? Math.max(0, STRIP - Math.abs(edgeOf(columnBox, side) - edge))
        : 0;
    // With no insertion target in the inset, fall back to the frame split.
    const depth = px - inset;
    const level =
      depth >= 0 && depth < STRIP * chain.length
        ? chain.length - 1 - Math.floor(depth / STRIP)
        : -1;
    const target = level >= 0 ? chain[level] : frame.tile;
    const preview = half(this.#box(target.id) ?? frame.box, side);
    const strips = chain.map((_, step) => ({
      box: strip(frame.box, side, step + inset / STRIP),
      lit: level === chain.length - 1 - step,
    }));
    const drop: Drop = {
      target: target.id,
      where: side,
      preview,
      strips: strips.length ? strips : undefined,
    };
    return this.#judge(
      carried,
      before,
      drop,
      make(target.id),
      this.#saying(drop),
    );
  }

  /**
   * A drop as it stands: the hint for it, no drop where it would change
   * nothing, or refused where it would squeeze a tile under LEAST. Joining
   * tabs takes no room, so it is never refused for it.
   */
  #judge(
    carried: Tile,
    before: Tile,
    drop: Drop,
    next: Tile | null,
    hint: string,
  ): Aim {
    if (!next || !valid(next) || !keepsCarried(next, carried))
      return {
        drop: null,
        guides: null,
        hint: "can't drop here",
        sticky: true,
      };
    if (shape(next) === shape(before))
      return { drop: null, guides: null, hint: 'stays put', sticky: true };
    const squeezed =
      drop.where !== 'tab' ? this.#board().squeeze(next, before) : null;
    if (squeezed)
      return {
        drop: { ...drop, refused: true },
        guides: null,
        hint: `no room: ${this.#describe(squeezed.tile)} would get ${squeezed.way} than ${LEAST}px`,
        sticky: true,
      };
    return { drop, guides: null, hint, sticky: true };
  }

  /** In words, where `drop` puts what is carried, as the tiles stand now. */
  #saying(drop: Drop): string {
    const root = this.#board().root;
    const tile = find(root, drop.target);
    if (drop.where !== 'tab')
      return `${sides[drop.where]} ${tile === root ? 'the whole board' : this.#describe(tile)}`;
    if (tile?.kind === 'canvas') return `onto ${this.#describe(tile)}`;
    if (drop.index === undefined || !tile)
      return `tab beside ${this.#describe(tile)}`;
    const tabs = tile.kind === 'tabs' ? tile.children : [tile];
    return drop.index === 0
      ? `tab before ${this.#describe(tabs[0])}`
      : `tab after ${this.#describe(tabs[drop.index - 1])}`;
  }

  /** A tile by name: a window by its title, tabs by the one showing, an unnamed split as the whole of it. */
  #describe(tile: Tile | null | undefined): string {
    if (!tile) return 'it';
    if (tile.name) return tile.name;
    if (tile.kind === 'leaf')
      return windowName(tile.window, this.#board().windows);
    if (tile.kind === 'canvas') return 'the canvas';
    if (tile.kind === 'tabs')
      return this.#describe(
        tile.children.find((child) => child.id === tile.active) ??
          tile.children[0],
      );
    return `the whole ${tile.axis}`;
  }

  /** The frame under the point, or one within NEAR of it, as in the gap between two. */
  #frameAt(
    tiles: Tile[],
    x: number,
    y: number,
  ): { tile: Tile; box: Box } | null {
    let best: { tile: Tile; box: Box } | null = null;
    let distance = NEAR;
    for (const tile of tiles) {
      const box = this.#box(tile.id);
      if (!box) continue;
      if (inside(box, x, y)) return { tile, box };
      const off = Math.hypot(
        Math.max(box.left - x, 0, x - box.left - box.width),
        Math.max(box.top - y, 0, y - box.top - box.height),
      );
      if (off < distance) [best, distance] = [{ tile, box }, off];
    }
    return best;
  }

  /** A window's title bar, or a tabs tile's strip. */
  #head(tile: Tile): Box | null {
    const element = this.#tile(tile.id);
    const head =
      tile.kind === 'tabs'
        ? element?.querySelector(':scope > [role=tablist]')
        : tile.kind === 'leaf'
          ? element?.querySelector('.window-handle')
          : null;
    return head?.getBoundingClientRect() ?? null;
  }

  /** Which tab a point on a title bar or tab strip makes, and the caret marking it. */
  #caret(tile: Tile, head: Box, x: number): { index: number; caret: Box } {
    const element = this.#tile(tile.id);
    const at = (left: number) => ({
      left: left - 1,
      top: head.top + 6,
      width: 3,
      height: head.height - 12,
    });
    if (tile.kind !== 'tabs') {
      const title = element
        ?.querySelector('.window-handle h2')
        ?.getBoundingClientRect() ?? {
        left: head.left + 12,
        right: head.left + 52,
      };
      const index = x < head.left + head.width / 2 ? 0 : 1;
      return {
        index,
        caret: at(index === 0 ? title.left - 6 : title.right + 6),
      };
    }
    const chips = [
      ...(element?.querySelectorAll(':scope > [role=tablist] > .tab') ?? []),
    ].map((chip) => chip.getBoundingClientRect());
    const index = chips.filter((chip) => chip.left + chip.width / 2 < x).length;
    const left =
      index < chips.length
        ? chips[index].left - 1
        : (chips.at(-1)?.right ?? head.left + 6) + 1;
    return { index, caret: at(left) };
  }

  #dropAt(
    window: string,
    flow: boolean,
    size: Size | null,
    x: number,
    y: number,
  ): { drop: Drop | null; guides: Box | null } {
    const board = this.#board();
    let guides: Box | null = null;
    const home = canvasOf(board.root, window);
    for (const under of this.#stack(x, y, window)) {
      if (!this.#root()?.contains(under)) continue;
      const onto = windowOfHost(board.id, under);
      if (onto) {
        const aim = this.#ontoWindow(window, onto, x, y);
        if (aim === 'through') continue;
        guides ??= aim.guides;
        if (aim.drop) return { drop: aim.drop, guides };
        // Off the guides, the canvas beneath the window decides.
        continue;
      }
      const tileId = under.closest<HTMLElement>('[data-tile]')?.dataset.tile;
      const tile = tileId ? find(board.root, tileId) : null;
      const preview = tile && this.#box(tile.id);
      if (!tile || !preview) break;
      // Carried about its own canvas, a window is only being moved.
      if (tile.kind === 'canvas' && !(flow && home?.id === tile.id))
        return {
          drop: {
            target: tile.id,
            where: 'tab',
            preview: this.#landing(tile, window, size, x, y),
          },
          guides,
        };
      if (tile.kind === 'tabs' && !windows(tile).includes(window))
        return { drop: { target: tile.id, where: 'tab', preview }, guides };
      break;
    }
    return { drop: null, guides };
  }

  /** Docking onto window `onto` on a canvas: its guides and the one aimed at, or 'through' when it is no target and what lies under it decides. */
  #ontoWindow(
    window: string,
    onto: string,
    x: number,
    y: number,
  ): { guides: Box; drop: Drop | null } | 'through' {
    const board = this.#board();
    // A tab docks onto its tabs block, beside it or as a tab of it.
    const target = frameOf(board.root, onto);
    if (!target) return 'through';
    const own = windows(target);
    if (own.length === 1 && own[0] === window) return 'through';
    const box =
      this.#box(target.id) ?? this.#host(onto)?.getBoundingClientRect();
    if (!box || !canvasOf(board.root, onto)) return 'through';
    const guides = guideBoxes(box);
    const where = (Object.keys(guides) as Where[]).find(
      (at) =>
        inside(guides[at], x, y) && !(at === 'tab' && own.includes(window)),
    );
    return {
      guides: box,
      drop: where
        ? { target: target.id, where, preview: half(box, where) }
        : null,
    };
  }

  /** Where on `canvas` a window `size` big let go at the point lands: held by its title bar, as `board.move` places it, and cut to what is in view. */
  #landing(
    canvas: Tile,
    window: string,
    size: Size | null,
    x: number,
    y: number,
  ): Box | null {
    const board = this.#board();
    const view = this.#box(canvas.id);
    const placed = board.placedOf(window);
    const width = placed?.width ?? size?.width;
    const height = placed?.height ?? size?.height;
    if (!view || !width || !height) return null;
    const { zoom } = board.shownOf(canvas.id);
    const left = Math.max(x - GRAB.x * zoom, view.left);
    const top = Math.max(y - GRAB.y * zoom, view.top);
    const right = Math.min(x + (width - GRAB.x) * zoom, view.left + view.width);
    const bottom = Math.min(
      y + (height - GRAB.y) * zoom,
      view.top + view.height,
    );
    return right > left && bottom > top
      ? { left, top, width: right - left, height: bottom - top }
      : null;
  }

  /** Where `window` shows in `root` now, a tab by its whole tabs tile. */
  #slot(root: Tile, window: string): Box | null {
    const frame = frameOf(root, window);
    return frame ? this.#box(frame.id) : null;
  }

  /** Where each window of `root` shows now. */
  #slots(root: Tile): Map<string, Box> {
    return new Map(
      windows(root).flatMap((window) => {
        const box = this.#slot(root, window);
        return box ? [[window, box] as const] : [];
      }),
    );
  }

  /** Where tile `id` shows on screen: on a canvas, only what of it is in view there, and in every canvas round that. */
  #box(tile: string): Box | null {
    const id = CSS.escape(tile);
    const element = this.#find(`[data-section="${id}"], [data-tile="${id}"]`);
    if (!element) return null;
    let { left, top, right, bottom } = element.getBoundingClientRect();
    for (
      let canvas = element.parentElement?.closest('.canvas-tile');
      canvas;
      canvas = canvas.parentElement?.closest('.canvas-tile')
    ) {
      const view = canvas.getBoundingClientRect();
      [left, top, right, bottom] = [
        Math.max(left, view.left),
        Math.max(top, view.top),
        Math.min(right, view.right),
        Math.min(bottom, view.bottom),
      ];
    }
    return right > left && bottom > top
      ? { left, top, width: right - left, height: bottom - top }
      : null;
  }

  #tile(id: string): HTMLElement | null {
    return this.#find(`[data-tile="${CSS.escape(id)}"]`);
  }

  /** The element `selector` finds on the board, kept for the rest of the carry once found. */
  #find(selector: string): HTMLElement | null {
    const kept = this.#found.get(selector);
    if (kept?.isConnected) return kept;
    const found = this.#root()?.querySelector<HTMLElement>(selector) ?? null;
    if (found) this.#found.set(selector, found);
    return found;
  }

  #forget() {
    this.#found.clear();
    this.#point = null;
  }

  #host(window: string): HTMLElement | null {
    return (
      slotOf(window)?.querySelector<HTMLElement>(':scope > .window-host') ??
      null
    );
  }
}

function swallow(event: MouseEvent) {
  event.stopPropagation();
  event.preventDefault();
}
