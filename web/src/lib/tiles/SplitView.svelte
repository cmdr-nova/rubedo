<script lang="ts">
  import type { Board } from '../board/board.svelte';
  import TileView from './TileView.svelte';
  import { measureGutter, trackResize } from '../board/resize-grab';
  import { planGutter } from './resize';
  import type { Split } from './tree';

  // Tiles side by side (a row) or stacked (a column). The gap between two is
  // the handle that resizes them, drawn as zen's desk gap is: nothing until
  // pointed at, then a hairline of the accent. BoardView grabs tiled gutters;
  // canvas and expanded splits preview their sizes locally.
  let { board, split }: { board: Board; split: Split } = $props();

  const STEP = 0.04;
  let element = $state<HTMLElement>();
  let live = $state.raw<number[] | null>(null);
  const sizes = $derived(live ?? split.sizes);
  const row = $derived(split.axis === 'row');

  let cancelGrab: (() => void) | null = null;
  $effect(() => () => cancelGrab?.());

  function grab(event: PointerEvent, at: number) {
    if (event.button !== 0 || event.buttons !== 1 || !element || cancelGrab)
      return;
    const gutter = event.currentTarget as HTMLElement;
    if (gutter.closest('.sizing, [inert], [hidden]')) return;
    const { length: measured, scale } = measureGutter(split, element, gutter);
    const length = measured / scale;
    if (!(length > 0 && Number.isFinite(length))) return;
    const base = board.root;
    const expanded = board.expanded;
    const start = split;
    const plan = planGutter(start, at, length);
    const horizontal = start.axis === 'row';
    cancelGrab = trackResize(
      event,
      gutter,
      () =>
        gutter.isConnected &&
        board.root === base &&
        board.expanded === expanded,
      (dx, dy) => (live = plan((horizontal ? dx : dy) / scale).sizes),
      (apply) => {
        const next = live;
        live = null;
        cancelGrab = null;
        if (apply && next && next !== start.sizes) board.resize(start.id, next);
      },
    );
    if (cancelGrab) {
      live = start.sizes;
      gutter.focus({ preventScroll: true });
    }
  }

  function nudge(event: KeyboardEvent, at: number) {
    const keys = row ? ['ArrowLeft', 'ArrowRight'] : ['ArrowUp', 'ArrowDown'];
    const by = keys.indexOf(event.key);
    if (by < 0 || !element) return;
    event.preventDefault();
    const gutter = event.currentTarget as HTMLElement;
    if (cancelGrab || gutter.closest('.sizing')) return;
    const { length: measured, scale } = measureGutter(split, element, gutter);
    const length = measured / scale;
    if (!(length > 0 && Number.isFinite(length))) return;
    const { sizes } = planGutter(
      split,
      at,
      length,
    )((by ? STEP : -STEP) * length);
    if (sizes !== split.sizes) board.resize(split.id, sizes);
  }

  function even() {
    const share = 1 / split.children.length;
    if (split.sizes.some((size) => size !== share))
      board.resize(
        split.id,
        split.children.map(() => share),
      );
  }
</script>

<div
  class="split"
  class:row
  class:column={!row}
  class:resizing={live !== null}
  data-tile={split.id}
  bind:this={element}
>
  {#each split.children as child, at (child.id)}
    {#if at > 0}
      {@const share = sizes[at - 1] / (sizes[at - 1] + sizes[at])}
      <!-- svelte-ignore a11y_no_noninteractive_tabindex, a11y_no_noninteractive_element_interactions (a focusable separator is the ARIA window splitter) -->
      <div
        class="gutter"
        data-index={at - 1}
        role="separator"
        aria-orientation={row ? 'vertical' : 'horizontal'}
        aria-label="resize panes"
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={Math.round(share * 100)}
        tabindex="0"
        onpointerdown={(event) => grab(event, at - 1)}
        onkeydown={(event) => nudge(event, at - 1)}
        ondblclick={even}
      ></div>
    {/if}
    <div class="part" style:flex-grow={sizes[at]}>
      <TileView {board} tile={child} />
    </div>
  {/each}
</div>

<style>
  .split {
    display: flex;
    flex: 1;
    width: 100%;
    height: 100%;
    min-width: 0;
    min-height: 0;
  }
  .column {
    flex-direction: column;
  }
  .resizing {
    user-select: none;
  }
  .resizing.row,
  .resizing.row :global(*) {
    cursor: col-resize !important;
  }
  .resizing.column,
  .resizing.column :global(*) {
    cursor: row-resize !important;
  }
  .resizing :global(iframe) {
    pointer-events: none;
  }
  .part {
    display: flex;
    flex-basis: 0;
    flex-shrink: 1;
    min-width: 0;
    min-height: 0;
  }
  .gutter {
    position: relative;
    flex: none;
    touch-action: none;
  }
  .row > .gutter {
    width: 6px;
    cursor: col-resize;
  }
  .column > .gutter {
    height: 6px;
    cursor: row-resize;
  }
  /* The design system's resize grip: hidden until pointed at or focused. */
  .gutter::after {
    position: absolute;
    inset: 0;
    margin: auto;
    background: var(--accent);
    border-radius: 2px;
    opacity: 0;
    content: '';
    transition: opacity var(--dur-quick) ease;
  }
  .row > .gutter::after {
    width: 4px;
    height: 24px;
  }
  .column > .gutter::after {
    width: 24px;
    height: 4px;
  }
  .gutter:hover::after,
  .resizing > .gutter:active::after {
    opacity: 1;
  }
  .gutter:focus-visible {
    outline: none;
  }
  .gutter:focus-visible::after {
    background: var(--focus);
    opacity: 1;
  }
</style>
