<script lang="ts">
  import { paired } from '../pairing/mode';
  import type { Snippet } from 'svelte';
  import type { Attachment } from 'svelte/attachments';
  import { WINDOW_ZOOM } from '../board/board.svelte';
  import { windowBoard } from '../board/boards.svelte';
  import { option } from '../ui/keys';
  import { layout } from '../ui/layout.svelte';
  import { popOut, popup } from '../board/popouts.svelte';
  import { prefs } from '../ui/prefs.svelte';
  import Menu from '../Menu.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';

  // The frame every window shares: a title bar to drag it by, a menu for
  // its zoom and pop out (and what `menu` adds for its view), focus and
  // close buttons, and a body that scrolls and selects text instead of
  // moving the canvas. On a canvas, the slot around it (SlotNode) has the
  // edges and corners that resize it. Later views (file, diff, terminal) supply only
  // the parts.
  let {
    id,
    selected,
    title,
    place,
    meta,
    tools,
    menu,
    autoHeight = false,
    canPopOut = true,
    unread = false,
    attention = false,
    children,
  }: {
    id: string;
    selected: boolean;
    title: string;
    place?: string;
    meta?: Snippet;
    /** Buttons of the view's own that join the window's, as small ghost Buttons before its menu. */
    tools?: Snippet;
    /** The view's own entries in the window menu, under its zoom, each a `.item` with `role="menuitem"`. */
    menu?: Snippet;
    autoHeight?: boolean;
    canPopOut?: boolean;
    unread?: boolean;
    attention?: boolean;
    children: Snippet;
  } = $props();

  const getBoard = windowBoard();
  const board = $derived(getBoard());
  const zoom = $derived(board?.windowZoom(id) ?? 1);
  const percent = $derived(Math.round(zoom * 100));
  const expandable = $derived(!!board?.expandable(id));
  const expanded = $derived(board?.expanded === id);

  /** A double-click on the bar itself, not on a control in it, fills the board with the window or puts it back. */
  function dblclick(event: MouseEvent) {
    if (
      expandable &&
      !(event.target as Element).closest('button, input, .nodrag')
    )
      board?.toggleExpanded(id);
  }

  // A bar too narrow for its chips moves them into the menu, keeping room
  // for the title. Their width is measured while they stand in the bar.
  const KEEP = 150;
  let width = $state(0);
  let natural = $state(0);
  let shown = $state(0);
  const folded = $derived(natural > 0 && width > 0 && width < natural + KEEP);
  $effect(() => {
    if (!folded) natural = shown;
  });

  let open = $state(false);
  let button = $state<HTMLElement>();

  // A zoomed body lays its view out at its size over the zoom and scales it
  // up, so lines break as at that zoom without the browser keeping a new set
  // of fonts for every level, as CSS zoom does. A window as tall as its view
  // gives back what the scale adds to the view's height.
  let tall = $state(0);
  const measured: Attachment<HTMLElement> = (view) => {
    // A frame later, so the slot it resizes is not resized inside this
    // observer's delivery.
    let frame = 0;
    const observer = new ResizeObserver(() => {
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(() => (tall = view.offsetHeight));
    });
    observer.observe(view);
    return () => {
      cancelAnimationFrame(frame);
      observer.disconnect();
    };
  };
  // Glyphs are narrower or wider inside the same square button, so each of
  // the bar's buttons records how far its glyph sits from its edges and the
  // bar spaces the glyphs evenly (--bear, read by the header's rules).
  const bearings: Attachment<HTMLElement> = (bar) => {
    const measure = () => {
      for (const button of bar.querySelectorAll<HTMLElement>(
        ':scope > .btn, :scope > .host > .btn',
      )) {
        const glyph = button.querySelector('svg');
        if (!glyph) continue;
        const ink =
          (glyph.getBBox().width / 24) *
          parseFloat(getComputedStyle(glyph).width);
        button.style.setProperty(
          '--bear',
          `${(button.offsetWidth - ink) / 2}px`,
        );
      }
    };
    measure();
    const observer = new MutationObserver(measure);
    observer.observe(bar, { childList: true, subtree: true });
    return () => observer.disconnect();
  };
</script>

<article
  class="window"
  class:selected
  class:auto-height={autoHeight}
  class:slim={prefs.compactBars}
>
  <!-- svelte-ignore a11y_no_static_element_interactions (the focus button in it does the same from the keyboard) -->
  <header
    class="window-handle"
    class:unread-attention={attention}
    bind:clientWidth={width}
    ondblclick={dblclick}
    {@attach bearings}
  >
    {#if unread}<span
        class="unread-dot"
        role="img"
        aria-label="unread"
        title="unread"
      ></span>{/if}
    <h2 title={place ? `${title} in ${place}` : title}>
      {title}{#if place}<span class="in">in {place}</span>{/if}
    </h2>
    {#if meta && !folded}<span class="meta">
        <span class="row" bind:clientWidth={shown}>{@render meta()}</span>
      </span>{/if}
    {#if tools}{@render tools()}{/if}
    {#if percent !== 100}
      <button
        class="level nodrag"
        aria-label={`Window at ${percent}%, back to 100%`}
        title="Back to 100% (⌥0)"
        onclick={() => board?.zoomWindow(id, 1)}
      >
        {percent}%
      </button>
    {/if}
    <span class="host nodrag" bind:this={button}>
      <Button
        variant="ghost"
        size="sm"
        icon="ellipsis"
        label="Window menu"
        title="Window menu"
        aria-haspopup="menu"
        aria-expanded={open}
        onclick={() => (open = !open)}
      />
    </span>
    <Menu
      bind:open
      host={button}
      label="Window menu"
      onclick={(event) =>
        (event.target as Element).closest('[role="menuitem"]') &&
        (open = false)}
    >
      {#if meta && folded}<div class="meta folded">{@render meta()}</div>{/if}
      <div class="zoom" role="group" aria-label="Window zoom">
        <Icon name="search" />
        <span class="label">zoom</span>
        <Button
          variant="ghost"
          size="sm"
          icon="minus"
          label="Zoom window out"
          title="Zoom window out (⌥−)"
          disabled={zoom <= WINDOW_ZOOM.min}
          onclick={() => board?.stepWindowZoom(id, -1)}
        />
        <Button
          variant="ghost"
          size="sm"
          class="percent"
          aria-label={`Window at ${percent}%, back to 100%`}
          title="Back to 100% (⌥0)"
          disabled={percent === 100}
          onclick={() => board?.zoomWindow(id, 1)}
        >
          {percent}%
        </Button>
        <Button
          variant="ghost"
          size="sm"
          icon="plus"
          label="Zoom window in"
          title="Zoom window in (⌥+)"
          disabled={zoom >= WINDOW_ZOOM.max}
          onclick={() => board?.stepWindowZoom(id, 1)}
        />
      </div>
      {#if menu}{@render menu()}{/if}
      {#if canPopOut && !popup && !layout.phone && !paired}
        <button class="item" role="menuitem" onclick={() => popOut(id)}>
          <Icon name="external-link" />pop out into a window
        </button>
      {/if}
    </Menu>
    {#if expandable}
      <Button
        variant="ghost"
        size="sm"
        class="nodrag"
        icon={expanded ? 'minimize-corners' : 'maximize-corners'}
        label={expanded ? 'Unfocus window' : 'Focus window'}
        pressed={expanded}
        title={expanded
          ? 'Back to the board (esc)'
          : `Focus: fill the board with it (${option('⇧F')})`}
        onclick={() => board?.toggleExpanded(id)}
      />
    {/if}
    <!-- A popped-out window's page closes to put the window back on its board. -->
    <Button
      variant="ghost"
      size="sm"
      class="nodrag"
      icon="x"
      label={popup ? 'Back to the board' : 'Close window'}
      title={popup ? 'Back to the board' : 'Close window (W)'}
      onclick={() => (popup ? close() : board?.remove(id))}
    />
  </header>
  <div class="body nodrag" style:--window-zoom={zoom}>
    <div
      class="view"
      class:zoomed={zoom !== 1}
      style:margin-bottom={autoHeight && zoom !== 1
        ? `${tall * (zoom - 1)}px`
        : undefined}
      {@attach autoHeight && measured}
    >
      {@render children()}
    </div>
  </div>
</article>

<style>
  .window {
    display: flex;
    flex-direction: column;
    /* What a window's em sizes (the chat's text) are relative to. */
    font-size: calc(var(--type-md) * var(--canvas-scale));
    width: 100%;
    height: 100%;
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
    transition: box-shadow var(--dur-slow) var(--ease-out);
  }
  .window.selected {
    box-shadow: var(--float);
  }
  /* Alone on a canvas a chip window is as tall as its list; in a tile or a group it fills its place like any other. */
  :global(.window-slot[data-place='canvas']) .window.auto-height {
    height: auto;
  }
  :global(.window-slot[data-place='canvas']) .window.auto-height .body {
    overflow: visible;
  }
  /* the window menu hangs from the bar, not its button, to stay inside a narrow window */
  header {
    --menu-edge: 8px;
    --glyph-gap: 20px;
    --bar-gap: var(--space-4);
    position: relative;
    z-index: 10;
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--bar-gap);
    height: 40px;
    padding: 0 var(--space-6);
    border-radius: var(--r-xl) var(--r-xl) 0 0;
    cursor: grab;
    user-select: none;
  }
  header:active {
    cursor: grabbing;
  }
  /* The bar's buttons are spaced by their glyphs: each sits --glyph-gap from
     the next glyph whatever its shape, and the last glyph ends at the padding. */
  header > :global(.btn),
  .host > :global(.btn) {
    margin-inline: calc(
      (var(--glyph-gap) - var(--bar-gap)) / 2 - var(--bear, 0px)
    );
  }
  header > :global(.btn:last-child) {
    margin-inline-end: calc(-1 * var(--bear, var(--inset)));
  }
  .selected h2 {
    color: var(--accent);
  }
  h2 {
    flex: 1 1 80px;
    min-width: 0;
    margin: 0;
    overflow: hidden;
    color: var(--text);
    transition: color var(--dur-base) ease;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-weight: var(--weight-strong);
    letter-spacing: -0.01em;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .in {
    margin-left: 0.35em;
    color: var(--muted);
    font-weight: var(--weight-regular);
  }
  .host {
    display: contents;
  }
  /* A compact bar: the title, the menu and close, the chips under the composer. */
  .slim header {
    --glyph-gap: 16px;
    --bar-gap: var(--space-3);
    height: var(--h-sm);
    padding: 0 var(--space-5);
  }
  .slim h2 {
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .slim .level,
  .slim header :global(.btn) {
    --h: var(--h-xs);
  }
  .slim .level {
    height: var(--h-xs);
  }
  /* Below the bar's width the title, then this, give way: the window's own
     buttons always stay inside it. The clip lifts while a chip's menu is
     open, since that menu hangs below the bar and the clip would hide it. */
  .meta {
    display: flex;
    flex: 0 1 auto;
    min-width: 0;
    overflow: hidden;
    align-items: center;
    gap: var(--space-3);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  /* The view's chips are one group and the window's own buttons another: a wider gap between them. */
  header > .meta {
    margin-inline-end: var(--space-6);
  }
  /* folding measures this row, which has to keep the chips' full width while the bar clips them */
  .meta .row {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-3);
  }
  .meta:has(:global([aria-haspopup][aria-expanded='true'])) {
    overflow: visible;
  }
  /* The window's zoom when it is not 100%, as an accent badge that puts it back. */
  .level {
    flex: none;
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--accent);
    font: inherit;
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    font-variant-numeric: tabular-nums;
    background: var(--accent-soft);
    border: 0;
    border-radius: var(--r-full);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  .level:hover {
    background: color-mix(in oklab, var(--accent-soft), var(--accent) 10%);
  }
  .level:active {
    transform: var(--press);
  }
  .meta.folded {
    flex-wrap: wrap;
    justify-content: flex-end;
    padding: var(--space-2) var(--space-2) var(--space-3);
  }
  /* A menu row of its own: the zoom's icon and name, then its steps and level. */
  .zoom {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    min-height: var(--h-md);
    padding: var(--space-1) var(--space-2) var(--space-1) var(--space-4);
    color: var(--text);
  }
  .zoom > :global(.icon) {
    margin-inline-end: var(--space-4);
    color: var(--muted);
  }
  .zoom .label {
    flex: 1;
    margin-inline-end: var(--space-4);
  }
  .zoom :global(.percent) {
    min-width: 44px;
    font-variant-numeric: tabular-nums;
  }
  .zoom :global(.percent:disabled) {
    opacity: 1;
    cursor: default;
  }
  .body {
    /* Its own stacking context, so z-indexes inside a view never reach the title bar or its menus. */
    isolation: isolate;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    /* Clipped, not scrollable: focusing something sticking out (a popover's field) cannot slide the window's content. */
    overflow: clip;
    border-radius: 0 0 var(--r-xl) var(--r-xl);
    cursor: auto;
    user-select: text;
  }
  .view {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
  }
  .view.zoomed {
    flex: none;
    width: calc(100% / var(--window-zoom));
    height: calc(100% / var(--window-zoom));
    transform: scale(var(--window-zoom));
    transform-origin: 0 0;
  }
</style>
