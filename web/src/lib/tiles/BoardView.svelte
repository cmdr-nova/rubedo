<script lang="ts">
  import { untrack } from 'svelte';
  import { tileElement, type Board, type Float } from '../board/board.svelte';
  import { mac, shortcut } from '../ui/keys';
  import Tethers from '../Tethers.svelte';
  import TraceTie from '../TraceTie.svelte';
  import { Dock, guideBoxes, type Where } from '../board/dock.svelte';
  import { reflow } from './reflow';
  import TileView from './TileView.svelte';
  import { hosts, windowOfHost } from './hosts';
  import { columnRow, find, paneTrail, shape, windows } from './tree';
  import type { ResizePreview } from './resize';
  import { resizeGrab } from '../board/resize-grab';
  import { focusColumn } from '../board/focus';
  import { prefs } from '../ui/prefs.svelte';
  import WindowSlot from './WindowSlot.svelte';

  // A board as its layout tree lays it out: a canvas, tiles, tabs, or any of
  // them inside another. Tethers and the trace's tie are drawn once over the
  // whole of it, so they reach between windows wherever each one sits.
  let {
    board,
    onpalette,
    onnew,
    onstepboard,
  }: {
    board: Board;
    onpalette?: () => void;
    onnew?: () => void;
    onstepboard?: (by: 1 | -1) => void;
  } = $props();

  let element = $state<HTMLElement>();
  const dock = new Dock(
    () => board,
    () => element,
  );
  const carry = $derived(dock.carry);
  const tiled = $derived(board.root.kind !== 'canvas');
  const empty = $derived(windows(board.root).length === 0);
  let alt = $state(false);
  let viewport = $state<HTMLDivElement>();
  let sizing = $state.raw<ResizePreview | null>(null);
  let cancelResize: (() => void) | null = null;
  let origin = $state(0);
  const shownRoot = $derived(sizing?.root ?? board.root);
  const span = $derived(
    shownRoot.kind === 'split' ? shownRoot.span : undefined,
  );
  // A resize only rebuilds slots when it wraps the root. Other samples change sizes alone.
  const shownId = $derived(shownRoot.id);
  const arrangement = $derived(
    shape(
      shownId === board.root.id ? board.root : untrack(() => shownRoot),
      false,
    ),
  );
  let track = $state<HTMLDivElement>();
  let viewWidth = $state(0);
  const positioned = $derived(span !== undefined || sizing !== null);

  function press(event: PointerEvent) {
    if (sizing) return;
    const gutter =
      event.button === 0 &&
      (event.target as Element).matches('.split > .gutter');
    if (
      (gutter || (event.button === 2 && event.ctrlKey)) &&
      viewport &&
      !carry
    ) {
      const at =
        positioned && track
          ? viewport.getBoundingClientRect().left -
            track.getBoundingClientRect().left
          : 0;
      const cancel = resizeGrab(
        event,
        board,
        viewport,
        at,
        (preview) => {
          sizing = preview;
          if (!preview) cancelResize = null;
        },
        (base, next) => {
          if (board.finishResize(base, next))
            board.stripOffset = at + (sizing?.shift ?? 0);
        },
      );
      if (cancel) {
        origin = at;
        cancelResize = cancel;
        return;
      }
    }
    if (!pick(event)) dock.press(event);
  }

  function boardWheel(node: HTMLElement) {
    const wheel = (event: WheelEvent) => {
      // Some browsers report Shift + vertical wheel on the horizontal axis.
      const delta = event.deltaY || event.deltaX;
      if (
        !event.shiftKey ||
        event.metaKey ||
        event.altKey ||
        !delta ||
        carry ||
        sizing ||
        board.lifted ||
        (event.target as Element).closest('[role="dialog"], [popover]')
      )
        return;
      const by = delta > 0 ? 1 : -1;
      if (event.ctrlKey) {
        if (!onstepboard) return;
        onstepboard(by);
      } else {
        if (
          !columnRow(board.root) ||
          board.expanded ||
          !(event.target as Element).closest('.layout') ||
          (event.target as Element).closest('.canvas-tile')
        )
          return;
        focusColumn(board, by);
      }
      event.preventDefault();
      event.stopPropagation();
    };
    node.addEventListener('wheel', wheel, { capture: true, passive: false });
    return () => node.removeEventListener('wheel', wheel, true);
  }

  let underMouse: string | undefined;
  function point(event: PointerEvent) {
    alt = event.altKey;
    if (
      !prefs.focusOnHover ||
      event.pointerType !== 'mouse' ||
      event.buttons ||
      carry ||
      board.expanded
    )
      return;
    const target = event.target as Element;
    const slot = target.closest<HTMLElement>(
      '.window-slot[data-place="tile"], .window-slot[data-place="tab"]',
    );
    const id = slot?.dataset.id;
    if (id === underMouse) return;
    underMouse = id;
    if (
      !id ||
      board.selected === id ||
      target.closest('[popover], [role="dialog"], .canvas-tile')
    )
      return;
    const focused = document.activeElement;
    if (
      focused instanceof HTMLElement &&
      (focused.isContentEditable ||
        focused.matches('input, textarea, select, iframe'))
    )
      return;
    board.select(id, 'hover');
  }

  // Use the destination offset, not an intermediate frame of the CSS transition.
  $effect(() => {
    if (sizing || board.lifted || board.expanded) return;
    if (span === undefined) {
      board.stripOffset = 0;
      return;
    }
    if (!track || !viewport || !viewWidth) return;
    const strip = track.getBoundingClientRect();
    const width = viewport.getBoundingClientRect().width;
    const id = board.revealPane;
    const col =
      id && columnRow(board.root) ? paneTrail(board.root, id)?.[1] : null;
    const pane = col ? tileElement(col.id, track) : id && tileElement(id);
    // Closing a trailing column must not strand columns offscreen. A negative
    // offset, on the other hand, can be deliberate after a left-edge shrink.
    let offset = Math.min(
      untrack(() => board.stripOffset),
      Math.max(0, strip.width - width),
    );
    if (pane && track.contains(pane)) {
      const box = pane.getBoundingClientRect();
      const left = box.left - strip.left;
      const right = box.right - strip.left;
      if (box.width >= width || left < offset - 0.5) offset = left;
      else if (right > offset + width + 0.5) offset = right - width;
    }
    board.stripOffset = offset;
  });

  $effect(() => () => {
    cancelResize?.();
    dock.cancel();
  });

  // A tile lifted to fill the board is fixed over it, by where the board is on screen.
  let box = $state<DOMRect | null>(null);
  $effect(() => {
    if (!board.expanded || !element) return;
    const watched = element;
    const measure = () => (box = watched.getBoundingClientRect());
    const sizes = new ResizeObserver(measure);
    sizes.observe(watched);
    return () => sizes.disconnect();
  });

  // Filling the board and back slides as a layout change does; a window
  // going back to its canvas is sheltered from the slot it leaves.
  let filled = untrack(() => board.expanded);
  let over = untrack(() => board.expandedOver);
  $effect.pre(() => {
    const next = board.expanded;
    const above = board.expandedOver;
    if (next === filled) return;
    untrack(() => {
      reflow(board.id);
      if (over) hosts.shelter(board.id);
    });
    filled = next;
    over = above;
  });

  // Before the DOM shows a new arrangement (not a resize or a move on a
  // canvas): its windows are sheltered from their slots being rebuilt, and
  // what moves slides to where it goes.
  let arranged = untrack(() => arrangement);
  $effect.pre(() => {
    const next = arrangement;
    if (next === arranged) return;
    arranged = next;
    untrack(() => {
      if (!sizing) reflow(board.id, board.glide || undefined);
      hosts.shelter(board.id);
    });
  });

  // What was just closed, said where its title bar was (following its canvas
  // as the view moves) until it times out or is taken back. Once the board
  // changes again, ⌘Z would take that back instead.
  let closed = $state<{
    text: string;
    x: number;
    y: number;
    canvas?: string;
    cx: number;
    cy: number;
    shape: string;
  } | null>(null);
  let fading: ReturnType<typeof setTimeout> | undefined;
  let leaving = $state(false);
  const hold = () => {
    clearTimeout(fading);
    leaving = false;
  };
  // Fades out over its last LEAVE ms, the length of `.leaving`'s transition.
  const LEAVE = 240;
  const fade = (after: number) => {
    hold();
    fading = setTimeout(() => {
      leaving = true;
      fading = setTimeout(() => (closed = null), LEAVE);
    }, after);
  };
  $effect(() => {
    const told = board.told;
    if (!told) return;
    untrack(() => {
      board.told = null;
      const view = element?.getBoundingClientRect();
      if (!view) return;
      const at = told.at;
      const from = told.canvas ? board.shownOf(told.canvas) : null;
      const left = at ? Math.max(at.left, view.left) : view.left;
      const right = at ? Math.min(at.right, view.right) : view.right;
      const top = at ? Math.max(at.top, view.top) : view.top;
      const rawX =
        left < right ? (left + right) / 2 : view.left + view.width / 2;
      const rawY = at
        ? top + Math.min(21 * (from?.zoom ?? 1), at.height / 2)
        : view.top + 32;
      const pad = Math.min(140, view.width / 2);
      const x = Math.max(pad, Math.min(view.width - pad, rawX - view.left));
      const y = Math.max(28, Math.min(view.height - 28, rawY - view.top));
      const pane = told.canvas
        ? element
            ?.querySelector(`.canvas[data-canvas="${CSS.escape(told.canvas)}"]`)
            ?.getBoundingClientRect()
        : null;
      const ox = pane ? pane.left - view.left : 0;
      const oy = pane ? pane.top - view.top : 0;
      closed = {
        text: told.text,
        x: from ? ox : x,
        y: from ? oy : y,
        canvas: told.canvas,
        cx: from ? (x - ox - from.x) / from.zoom : 0,
        cy: from ? (y - oy - from.y) / from.zoom : 0,
        shape: `${shape(board.root)}/${board.floats.length}`,
      };
      fade(3500);
    });
  });
  $effect(() => {
    if (
      closed &&
      `${shape(board.root)}/${board.floats.length}` !== closed.shape
    )
      closed = null;
  });
  $effect(() => () => clearTimeout(fading));

  /**
   * ⌘-click (Ctrl-click off a Mac) on a window's title bar, tab or empty
   * ground, a section's header or a canvas's empty ground picks it to make a
   * section of; a plain press anywhere lets the picks go, and one on a
   * header or a canvas tile's empty ground selects that pane (a window
   * selects itself, WindowSlot.svelte).
   */
  function pick(event: PointerEvent): boolean {
    if (event.button !== 0) return false;
    if (!(mac ? event.metaKey : event.ctrlKey)) {
      board.unpick();
      const pane = paneAt(event.target as Element);
      if (pane) {
        board.select(pane);
        // A field or shell left focused in a window would keep the keys, and take the selection back when focus returns to it.
        if (
          document.activeElement instanceof HTMLElement &&
          document.activeElement.closest('.window-slot')
        )
          document.activeElement.blur();
      }
      return false;
    }
    const under = event.target as Element;
    const tab = under.closest<HTMLElement>('[data-dock-window]');
    const window =
      tab?.dataset.dockWindow ??
      windowOfHost(board.id, under.closest('.window-handle')) ??
      (bare(event) ? windowOfHost(board.id, under) : null);
    const id = window ?? paneAt(under);
    if (!id) return false;
    event.stopPropagation();
    board.togglePick(id);
    return true;
  }

  /** The section, group or canvas whose header is under a press, or the canvas tile whose empty ground is. */
  function paneAt(under: Element): string | undefined {
    if (under.closest('button, input')) return undefined;
    const head = under.closest<HTMLElement>('.section-head[data-pane]')?.dataset
      .pane;
    const ground = under
      .closest('.svelte-flow__pane, .svelte-flow__node')
      ?.classList.contains('svelte-flow__pane');
    return (
      head ??
      (ground
        ? under.closest<HTMLElement>('.canvas-tile.nested')?.dataset.tile
        : undefined)
    );
  }

  /** Whether a press lands on nothing: off any text, field or control. */
  function bare(event: PointerEvent): boolean {
    if (
      (event.target as Element).closest(
        'a, button, input, textarea, select, [contenteditable], iframe, img, .xterm',
      )
    )
      return false;
    const caret = document.caretPositionFromPoint(event.clientX, event.clientY);
    const text = caret?.offsetNode;
    if (!caret || !(text instanceof Text)) return true;
    const glyph = document.createRange();
    for (const at of [caret.offset - 1, caret.offset]) {
      if (at < 0 || at >= text.length) continue;
      glyph.setStart(text, at);
      glyph.setEnd(text, at + 1);
      for (const box of glyph.getClientRects())
        if (
          event.clientX >= box.left &&
          event.clientX <= box.right &&
          event.clientY >= box.top &&
          event.clientY <= box.bottom
        )
          return false;
    }
    return true;
  }

  /** Carries a floating note by its header, kept on the board. */
  function carryFloat(event: PointerEvent, float: Float) {
    const handle = (event.target as Element).closest<HTMLElement>(
      '.note-handle',
    );
    if (
      event.button !== 0 ||
      !handle ||
      (event.target as Element).closest(
        'button:not(.about), input, textarea, .nodrag',
      ) ||
      !element
    )
      return;
    // A press on the label is still its click until it moves: capturing sooner would take the click from it.
    const label = (event.target as Element).closest('.about');
    let carrying = !label;
    if (carrying) {
      event.preventDefault();
      handle.setPointerCapture(event.pointerId);
    }
    const start = { x: event.clientX - float.x, y: event.clientY - float.y };
    const bounds = element.getBoundingClientRect();
    const move = (moved: PointerEvent) => {
      if (!carrying) {
        if (
          Math.hypot(
            moved.clientX - event.clientX,
            moved.clientY - event.clientY,
          ) < 4
        )
          return;
        carrying = true;
        handle.setPointerCapture(event.pointerId);
      }
      board.moveFloat(float.tile.window, {
        x: Math.round(
          Math.max(
            0,
            Math.min(bounds.width - float.width, moved.clientX - start.x),
          ),
        ),
        y: Math.round(
          Math.max(0, Math.min(bounds.height - 48, moved.clientY - start.y)),
        ),
      });
    };
    const done = (ended: PointerEvent) => {
      handle.removeEventListener('pointermove', move);
      handle.removeEventListener('pointerup', done);
      handle.removeEventListener('pointercancel', done);
      if (!carrying || ended.type !== 'pointerup') return;
      // Let go over a canvas, it joins the canvas there.
      const under = document
        .elementsFromPoint(ended.clientX, ended.clientY)
        .find((element) => !element.closest('.float'));
      const canvas = under?.closest<HTMLElement>('.canvas[data-canvas]')
        ?.dataset.canvas;
      if (canvas) board.dockFloat(float.tile.window, canvas);
    };
    handle.addEventListener('pointermove', move);
    handle.addEventListener('pointerup', done);
    handle.addEventListener('pointercancel', done);
  }

  let labelWidth = $state(0);
  let labelHeight = $state(0);
  let innerWidth = $state(0);
  let innerHeight = $state(0);

  const arrows: Record<Where, string> = {
    left: 'M10 4 6 8l4 4',
    right: 'm6 4 4 4-4 4',
    top: 'm4 10 4-4 4 4',
    bottom: 'm4 6 4 4 4-4',
    tab: 'M3.5 5.5h9v7h-9zM3.5 5.5V3.5h4v2',
  };
</script>

<!-- A keyup can be lost (a focused shell keeps it), so every move reads ⌥ itself. -->
<div
  class="board-view"
  class:tiled
  class:expanding={!!board.expanded}
  class:alt
  class:sizing={!!sizing}
  class:carrying={carry !== null && !carry.flow}
  bind:this={element}
  {@attach boardWheel}
  style:--board-top={box && `${box.top + 6}px`}
  style:--board-left={box && `${box.left + 6}px`}
  style:--board-width={box && `${box.width - 12}px`}
  style:--board-height={box && `${box.height - 12}px`}
  onpointerdowncapture={press}
  onpointermovecapture={point}
  onpointerleave={() => (underMouse = undefined)}
  role="presentation"
>
  {#if !(empty && tiled)}
    <div
      class="layout"
      class:scrolling={positioned}
      bind:this={viewport}
      bind:clientWidth={viewWidth}
    >
      <div
        class="strip-content"
        bind:this={track}
        style:left={positioned
          ? `${-(sizing ? origin + sizing.shift : board.stripOffset)}px`
          : undefined}
        style:width={span && `${span * 100}%`}
        style:--glide={board.glide ? `${board.glide}ms` : undefined}
      >
        <TileView {board} tile={shownRoot} />
      </div>
      {#if sizing?.snapX || sizing?.snapY !== undefined}
        <div class="snap-guides" aria-hidden="true">
          {#if sizing?.snapX}
            <div
              class="snap-x"
              class:flip={sizing.snapX.at > viewWidth / 2}
              style:left="clamp(0px, {sizing.snapX.at - 1}px, calc(100% - 2px))"
            >
              <span>
                {sizing.snapX.kind === 'half' ? '½ width' : 'board edge'}
              </span>
            </div>
          {/if}
          {#if sizing?.snapY !== undefined}
            <div class="snap-y" style:top="{sizing.snapY - 1}px">
              <span>aligned</span>
            </div>
          {/if}
        </div>
      {/if}
    </div>
  {/if}
  {#if board.expanded && board.expandedOver}
    {@const canvas = board.windows[board.expanded]
      ? null
      : find(board.root, board.expanded)}
    {#key board.expanded}
      <div class="over">
        {#if canvas}<TileView {board} tile={canvas} over />{:else}<WindowSlot
            {board}
            window={board.expanded}
            over
          />{/if}
      </div>
    {/key}
  {/if}
  {#if empty}
    <!-- Over an empty canvas only the buttons take the pointer: a double-click still leaves a note. -->
    <div class="empty">
      <p class="face kaomoji" aria-hidden="true">(・ω・)ﾉ</p>
      {#if tiled}
        <p class="lead">nothing tiled yet</p>
        <p>open a session and it takes the space; each one after splits it.</p>
      {:else}
        <p class="lead">an empty board</p>
        <p>
          open a session to start. windows can sit anywhere; pinch to zoom out
          and see them all. <span class="mouse">double-click</span><span
            class="touch"
          >
            double-tap
          </span> to leave a note.
        </p>
      {/if}
      {#if onpalette && onnew}
        <div class="empty-actions">
          <button onclick={onpalette}>
            open a session <kbd>{shortcut('K')}</kbd>
          </button>
          <button onclick={onnew}>new session <kbd>S</kbd></button>
        </div>
      {/if}
    </div>
  {/if}
  {#if board.floats.length}
    <div class="floats">
      {#each board.floats as float (float.tile.window)}
        <div
          class="float"
          style:left="{float.x}px"
          style:top="{float.y}px"
          style:width="{float.width}px"
          style:z-index={float.z}
          role="presentation"
          onpointerdown={(event) => carryFloat(event, float)}
        >
          <WindowSlot {board} window={float.tile.window} />
        </div>
      {/each}
    </div>
  {/if}
  <Tethers {board} />
  <TraceTie />
  {#if closed}
    {@const shown = closed.canvas ? board.shownOf(closed.canvas) : null}
    <div
      class="close-note"
      class:leaving
      role="status"
      style:left="{shown
        ? closed.x + shown.x + closed.cx * shown.zoom
        : closed.x}px"
      style:top="{shown
        ? closed.y + shown.y + closed.cy * shown.zoom
        : closed.y}px"
    >
      <span class="close-text">{closed.text}</span><kbd>
        {shortcut('Z')}
      </kbd><button
        onpointerenter={hold}
        onpointermove={hold}
        onpointerleave={() => fade(1200)}
        onclick={() => (board.undo(), (closed = null))}
      >
        undo
      </button>
    </div>
  {/if}
</div>

{#if carry}
  {@const drop = carry.drop}
  {@const box = drop ? drop.preview : carry.home}
  <div class="docking" aria-hidden="true">
    {#if carry.slot}
      <div
        class="slot"
        style:left="{carry.slot.left}px"
        style:top="{carry.slot.top}px"
        style:width="{carry.slot.width}px"
        style:height="{carry.slot.height}px"
      ></div>
    {/if}
    {#each drop?.strips ?? [] as strip, at (at)}
      <div
        class="strip"
        class:lit={strip.lit}
        style:left="{strip.box.left}px"
        style:top="{strip.box.top}px"
        style:width="{strip.box.width}px"
        style:height="{strip.box.height}px"
      ></div>
    {/each}
    {#if box}
      <div
        class="preview"
        class:refused={drop?.refused}
        style:left="{box.left}px"
        style:top="{box.top}px"
        style:width="{box.width}px"
        style:height="{box.height}px"
      >
        {#if drop?.swap}<span class="swap">⇄</span>{/if}
      </div>
    {/if}
    {#if drop?.caret && !drop.refused}
      <div
        class="caret"
        style:left="{drop.caret.left}px"
        style:top="{drop.caret.top}px"
        style:width="{drop.caret.width}px"
        style:height="{drop.caret.height}px"
      ></div>
    {/if}
    {#if carry.guides}
      {@const guides = guideBoxes(carry.guides)}
      {#each Object.entries(guides) as [where, rect] (where)}
        <div
          class="guide"
          class:lit={drop?.where === where}
          style:left="{rect.left}px"
          style:top="{rect.top}px"
          style:width="{rect.width}px"
          style:height="{rect.height}px"
        >
          <svg viewBox="0 0 16 16" width="14" height="14">
            <path
              d={arrows[where as Where]}
              fill="none"
              stroke="currentColor"
              stroke-width="1.5"
              stroke-linecap="round"
              stroke-linejoin="round"
            />
          </svg>
        </div>
      {/each}
    {/if}
    {#if !carry.flow || carry.hint}
      <!-- Below and right of the pointer, flipped to its other side near the window's edge. -->
      <div
        class="label"
        bind:offsetWidth={labelWidth}
        bind:offsetHeight={labelHeight}
        style:left="{carry.x + 18 + labelWidth < innerWidth - 6
          ? carry.x + 18
          : Math.max(6, carry.x - 18 - labelWidth)}px"
        style:top="{carry.y + 22 + labelHeight < innerHeight - 6
          ? carry.y + 22
          : Math.max(6, carry.y - 14 - labelHeight)}px"
      >
        {#if !carry.flow}<div class="ghost">{carry.title}</div>{/if}
        {#if carry.hint}<div
            class="hint"
            class:muted={!drop}
            class:refused={drop?.refused}
          >
            {carry.hint}
          </div>{/if}
      </div>
    {/if}
  </div>
{/if}

<svelte:window
  bind:innerWidth
  bind:innerHeight
  onkeydown={(event) => event.key === 'Alt' && (alt = true)}
  onkeyup={(event) => event.key === 'Alt' && (alt = false)}
  onblur={() => (alt = false)}
/>

<style>
  .board-view {
    position: absolute;
    inset: 0;
    isolation: isolate;
    display: flex;
  }
  /* Tiles sit in the ground with zen's gap around them, as the desk does. */
  .tiled {
    padding: 6px;
    background: var(--bg);
  }
  .layout,
  .strip-content {
    display: contents;
  }
  .tiled > .layout {
    position: relative;
    display: block;
    flex: 1;
    min-width: 0;
    overflow: clip;
  }
  .tiled > .layout > .strip-content {
    position: relative;
    display: flex;
    height: 100%;
  }
  @media (prefers-reduced-motion: no-preference) {
    .board-view:not(.sizing) .scrolling > .strip-content {
      transition: left var(--glide, 220ms) cubic-bezier(0.22, 1, 0.36, 1);
    }
  }
  .sizing,
  .sizing :global(*) {
    cursor: var(--resize-grab-cursor, ew-resize) !important;
    user-select: none;
  }
  .sizing :global(iframe) {
    pointer-events: none;
  }
  .snap-guides {
    position: absolute;
    inset: 0;
    z-index: var(--z-docking);
    overflow: clip;
    pointer-events: none;
  }
  .snap-x,
  .snap-y {
    position: absolute;
    background: var(--accent);
    box-shadow: 0 0 0 1px color-mix(in oklab, var(--surface) 65%, transparent);
  }
  .snap-x {
    inset-block: 0;
    width: 2px;
  }
  .snap-y {
    inset-inline: 0;
    height: 2px;
  }
  .snap-guides span {
    position: absolute;
    padding: 2px 8px;
    border-radius: 999px;
    color: var(--surface);
    background: var(--accent);
    box-shadow: var(--shadow);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-strong);
    white-space: nowrap;
  }
  .snap-x span {
    top: 7px;
    left: 5px;
  }
  .snap-x.flip span {
    right: 5px;
    left: auto;
  }
  .snap-y span {
    bottom: 5px;
    left: 7px;
  }
  /* Behind what fills the board everything stays laid out as it was, unseen and out of reach. */
  .expanding {
    background: var(--bg);
  }
  .expanding > .layout :global(:not(.expanded, .expanded *)) {
    visibility: hidden;
  }
  .over {
    position: absolute;
    inset: 6px;
    z-index: 1;
    display: flex;
  }
  /* Floating notes ride over the tiles; only the notes themselves take the pointer. */
  .floats {
    position: absolute;
    inset: 0;
    z-index: var(--z-floats);
    pointer-events: none;
  }
  .float {
    position: absolute;
    pointer-events: auto;
  }
  /* ⌥ carries a window from anywhere in it: a tiled one by the dock, one on a canvas by the canvas. */
  .alt :global(.window-slot:is([data-place='tile'], [data-place='tab']) *),
  .alt :global(.svelte-flow__node),
  .alt :global(.svelte-flow__node *) {
    cursor: move !important;
    user-select: none;
  }
  .carrying,
  .carrying :global(*) {
    cursor: grabbing !important;
    user-select: none;
  }
  .carrying :global(iframe) {
    pointer-events: none;
  }
  /* Where the closed window's title bar was, riding with its canvas and letting clicks through except on undo. */
  .close-note {
    position: absolute;
    z-index: var(--z-board-controls);
    display: flex;
    align-items: center;
    gap: 10px;
    max-width: calc(100% - 24px);
    padding: 6px 6px 6px 16px;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
    white-space: nowrap;
    /* A step toward the accent, so it stands off the window it lands over. */
    background: color-mix(in oklab, var(--surface), var(--accent) 14%);
    border-radius: 999px;
    box-shadow:
      0 0 0 1px color-mix(in oklab, var(--accent) 45%, transparent),
      var(--shadow-lg);
    translate: -50% -50%;
    pointer-events: none;
    animation: close-note-in 160ms ease-out;
    transition:
      opacity 240ms ease-in,
      scale 240ms ease-in;
  }
  .close-text {
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .close-note kbd {
    flex-shrink: 0;
  }
  .close-note.leaving {
    opacity: 0;
    scale: 0.96;
  }
  .close-note button {
    flex-shrink: 0;
    padding: 3px 11px;
    color: var(--surface);
    font: inherit;
    font-weight: var(--weight-strong);
    background: var(--accent);
    border: 0;
    border-radius: 999px;
    cursor: pointer;
    pointer-events: auto;
    transition: background-color 120ms ease;
  }
  .close-note button:hover {
    background: color-mix(in oklab, var(--accent), var(--text) 15%);
  }
  @keyframes close-note-in {
    from {
      opacity: 0;
      scale: 0.94;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .close-note {
      animation: none;
      transition: none;
    }
  }
  .docking {
    position: fixed;
    inset: 0;
    z-index: var(--z-docking);
    pointer-events: none;
  }
  .preview {
    position: fixed;
    background: color-mix(in oklab, var(--accent) 14%, transparent);
    border-radius: 14px;
    box-shadow: inset 0 0 0 2px
      color-mix(in oklab, var(--accent) 55%, transparent);
    transition:
      left 120ms ease,
      top 120ms ease,
      width 120ms ease,
      height 120ms ease;
  }
  .preview.refused {
    background: color-mix(in oklab, var(--danger) 14%, transparent);
    box-shadow: inset 0 0 0 2px
      color-mix(in oklab, var(--danger) 60%, transparent);
  }
  .swap {
    position: absolute;
    inset: 0;
    display: grid;
    place-items: center;
    color: var(--accent);
    font-size: calc(var(--type-3xl) * var(--ui-scale));
  }
  .caret {
    position: fixed;
    background: var(--accent);
    border-radius: 2px;
    transition:
      left 120ms ease,
      top 120ms ease,
      width 120ms ease,
      height 120ms ease;
  }
  .strip {
    position: fixed;
    background: color-mix(in oklab, var(--accent) 8%, transparent);
    box-shadow: inset 0 0 0 1px
      color-mix(in oklab, var(--accent) 35%, transparent);
  }
  .strip.lit {
    background: color-mix(in oklab, var(--accent) 30%, transparent);
  }
  .guide {
    position: fixed;
    display: grid;
    place-items: center;
    color: var(--muted);
    background: var(--surface);
    border-radius: 9px;
    box-shadow: var(--shadow);
  }
  .guide.lit {
    color: var(--text);
    background: color-mix(in oklab, var(--accent) 22%, var(--surface));
  }
  .label {
    position: fixed;
    display: grid;
    justify-items: start;
    gap: 4px;
  }
  /* The place a carry began, while the pointer is still in it and nothing has moved. */
  .slot {
    position: fixed;
    background: repeating-linear-gradient(
      45deg,
      color-mix(in oklab, var(--accent) 10%, transparent) 0 6px,
      transparent 6px 12px
    );
    border: 2px dashed color-mix(in oklab, var(--accent) 45%, transparent);
    border-radius: 14px;
  }
  .ghost {
    max-width: 240px;
    padding: 5px 10px;
    overflow: hidden;
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
    background: var(--surface);
    border-radius: 8px;
    box-shadow: var(--shadow-raised);
  }
  .empty {
    position: absolute;
    inset: 0;
    display: grid;
    place-content: center;
    justify-items: center;
    gap: 6px;
    text-align: center;
    pointer-events: none;
  }
  .empty p {
    max-width: 34ch;
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
    text-wrap: balance;
  }
  .empty .face {
    margin-bottom: 4px;
    color: var(--agent);
    font-size: calc(var(--type-3xl) * var(--ui-scale));
  }
  .empty .lead {
    color: var(--text);
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .empty-actions {
    display: flex;
    flex-wrap: wrap;
    justify-content: center;
    gap: 8px;
    margin-top: 12px;
  }
  .empty button {
    display: flex;
    align-items: center;
    gap: 10px;
    height: 34px;
    padding: 0 8px 0 14px;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: var(--surface);
    border: 0;
    border-radius: 10px;
    box-shadow: var(--shadow);
    cursor: pointer;
    pointer-events: auto;
    transition:
      transform 120ms ease-out,
      box-shadow 160ms ease;
  }
  .empty button:hover {
    box-shadow: var(--shadow-raised);
  }
  .empty button:active {
    transform: scale(0.97);
  }
  .touch {
    display: none;
  }
  /* Keys show only when there are keys to press (keyboard.ts). The gesture
     follows the pointer: a tablet with only a keyboard still double-taps.
     On any touch screen: buttons a finger hits. */
  :global(html[data-touch]) .empty kbd {
    display: none;
  }
  @media not ((any-hover: hover) or (any-pointer: fine)) {
    .mouse {
      display: none;
    }
    .touch {
      display: inline;
    }
  }
  @media (pointer: coarse) {
    .empty button {
      height: 44px;
      padding: 0 14px 0 18px;
    }
  }
  .hint {
    max-width: 420px;
    padding: 5px 10px;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: var(--surface);
    border-radius: 8px;
    box-shadow: var(--shadow);
  }
  .hint.muted {
    color: var(--muted);
  }
  .hint.refused {
    color: var(--danger);
  }
  @media (prefers-reduced-motion: reduce) {
    .preview,
    .caret {
      transition: none;
    }
  }
</style>
