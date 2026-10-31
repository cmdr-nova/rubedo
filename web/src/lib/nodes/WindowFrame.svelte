<script lang="ts">
  import type { Snippet } from 'svelte';
  import { WINDOW_ZOOM } from '../board.svelte';
  import { boards } from '../boards.svelte';
  import Fold from '../Fold.svelte';
  import { option } from '../keys';
  import { layout } from '../layout.svelte';
  import { popOut, popup } from '../popouts.svelte';
  import { prefs } from '../prefs.svelte';
  import ExpandIcon from '../tiles/ExpandIcon.svelte';

  // The frame every window shares: a title bar to drag it by, a close
  // button, and a body that scrolls and selects text instead of moving the
  // canvas. On a canvas, the slot around it (SlotNode) has the edges and
  // corners that resize it. Later views (file, diff, terminal) supply only
  // the parts.
  let {
    id,
    selected,
    title,
    place,
    meta,
    autoHeight = false,
    children,
  }: {
    id: string;
    selected: boolean;
    title: string;
    place?: string;
    meta?: Snippet;
    autoHeight?: boolean;
    children: Snippet;
  } = $props();

  const zoom = $derived(boards.board?.windowZoom(id) ?? 1);
  const percent = $derived(Math.round(zoom * 100));
  const expandable = $derived(!!boards.board?.expandable(id));
  const expanded = $derived(boards.board?.expanded === id);

  /** A double-click on the bar itself, not on a control in it, fills the board with the window or puts it back. */
  function dblclick(event: MouseEvent) {
    if (expandable && !(event.target as Element).closest('button, input, .nodrag')) boards.board?.toggleExpanded(id);
  }

  // A bar too narrow for its chips and zoom folds them behind one button,
  // keeping room for the title.
  const KEEP = 150;
  let width = $state(0);
</script>

{#snippet controls()}
  {#if meta}<span class="meta">{@render meta()}</span>{/if}
  <!-- The level shows beside the steps: while they are pointed at, or for good once the window is zoomed. -->
  <div class="zoom nodrag" class:scaled={percent !== 100} role="group" aria-label="Window zoom">
    <button
      class="level"
      aria-label={percent === 100 ? 'Window at 100%' : `Window at ${percent}%, back to 100%`}
      title={percent === 100 ? 'Window zoom' : 'Back to 100% (⌥0)'}
      tabindex={percent === 100 ? -1 : 0}
      onclick={() => boards.board?.zoomWindow(id, 1)}
    >{percent}%</button>
    <span class="steps">
      <button class="step" aria-label="Zoom window out" title="Zoom window out (⌥−)" disabled={zoom <= WINDOW_ZOOM.min} onclick={() => boards.board?.stepWindowZoom(id, -1)}>
        <svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true"><path d="M4 8h8" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" /></svg>
      </button>
      <button class="step" aria-label="Zoom window in" title="Zoom window in (⌥+)" disabled={zoom >= WINDOW_ZOOM.max} onclick={() => boards.board?.stepWindowZoom(id, 1)}>
        <svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true"><path d="M4 8h8M8 4v8" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" /></svg>
      </button>
    </span>
  </div>
{/snippet}

<article class="window" class:selected class:auto-height={autoHeight} class:slim={prefs.compactBars}>
  <!-- svelte-ignore a11y_no_static_element_interactions (the focus button in it does the same from the keyboard) -->
  <header class="window-handle" bind:clientWidth={width} ondblclick={dblclick}>
    <h2 title={place ? `${title} in ${place}` : title}>{title}{#if place}<span class="in">in {place}</span>{/if}</h2>
    <Fold room={width} keep={KEEP} label="Window controls">{@render controls()}</Fold>
    {#if !popup && !layout.phone}
      <button class="pop-out nodrag" aria-label="Pop out window" title="Pop out into a window of its own" onclick={() => popOut(id)}>
        <svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true"><path d="M9.5 2.5h4v4M13.5 2.5 8 8M11.5 9.5v3a1 1 0 0 1-1 1h-7a1 1 0 0 1-1-1v-7a1 1 0 0 1 1-1h3" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" /></svg>
      </button>
    {/if}
    {#if expandable}
      <button class="expand nodrag" aria-label={expanded ? 'Unfocus window' : 'Focus window'} aria-pressed={expanded} title={expanded ? 'Back to the board (esc)' : `Focus: fill the board with it (${option('F')})`} onclick={() => boards.board?.toggleExpanded(id)}>
        <ExpandIcon {expanded} />
      </button>
    {/if}
    <!-- A popped-out window's page closes to put the window back on its board. -->
    <button class="close nodrag" aria-label={popup ? 'Back to the board' : 'Close window'} title={popup ? 'Back to the board' : 'Close window (W)'} onclick={() => (popup ? close() : boards.board?.remove(id))}>
      <svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true"><path d="M4 4l8 8M12 4l-8 8" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" /></svg>
    </button>
  </header>
  <div class="body nodrag" style:zoom={zoom !== 1 ? zoom : undefined} style:--window-zoom={zoom}>
    {@render children()}
  </div>
</article>

<style>
  .window {
    display: flex;
    flex-direction: column;
    /* What a window's em sizes (the chat's text) are relative to. */
    font-size: calc(13px * var(--canvas-scale));
    width: 100%;
    height: 100%;
    background: var(--surface);
    border-radius: 14px;
    box-shadow: var(--shadow);
    transition: box-shadow 200ms cubic-bezier(0.23, 1, 0.32, 1);
  }
  .window.selected {
    box-shadow: var(--shadow-raised);
  }
  /* Alone on a canvas a chip window is as tall as its list; in a tile or a group it fills its place like any other. */
  :global(.window-slot[data-place='canvas']) .window.auto-height {
    height: auto;
  }
  :global(.window-slot[data-place='canvas']) .window.auto-height .body {
    overflow: visible;
  }
  header {
    --fold-gap: 10px;
    position: relative;
    z-index: 10;
    display: flex;
    flex: none;
    align-items: center;
    gap: 10px;
    height: 42px;
    padding: 0 8px 0 16px;
    background: var(--title-bar);
    border-radius: 14px 14px 0 0;
    cursor: grab;
    user-select: none;
  }
  header:active {
    cursor: grabbing;
  }
  .selected h2 {
    color: var(--text);
  }
  h2 {
    flex: 1 1 80px;
    min-width: 48px;
    margin: 0;
    overflow: hidden;
    color: var(--muted);
    transition: color 160ms ease;
    font-size: calc(13px * var(--canvas-scale));
    font-weight: 600;
    letter-spacing: -0.01em;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .in {
    margin-left: 0.35em;
    color: var(--faint);
    font-weight: 400;
  }
  /* A compact bar: the title, the zoom steps and close, the chips under the composer. */
  .slim header {
    --fold-button: 20px;
    gap: 6px;
    height: 24px;
    padding: 0 4px 0 12px;
  }
  .slim h2 {
    font-size: calc(12px * var(--canvas-scale));
  }
  .slim .level {
    height: 20px;
  }
  .slim .close {
    width: 20px;
    height: 20px;
    border-radius: 6px;
  }
  .meta {
    display: flex;
    flex: none;
    align-items: center;
    gap: 6px;
    color: var(--muted);
    font-size: calc(12px * var(--canvas-scale));
  }
  .zoom {
    position: relative;
    display: flex;
    flex: none;
    align-items: center;
    gap: 4px;
  }
  /* Bare, as the close button beside it is: one box fewer in the bar. */
  .steps {
    display: flex;
    align-items: center;
    height: 24px;
    color: var(--muted);
  }
  .step {
    display: grid;
    place-items: center;
    width: 20px;
    height: 20px;
    padding: 0;
    color: inherit;
    background: none;
    border: 0;
    border-radius: 5px;
    cursor: pointer;
    transition: background-color 120ms ease, color 120ms ease;
  }
  .step:hover:not(:disabled) {
    color: var(--text);
    background: var(--hover);
  }
  .step:active:not(:disabled) {
    transform: scale(0.92);
  }
  .step:disabled {
    opacity: 0.35;
    cursor: default;
  }
  .level {
    height: 24px;
    min-width: 40px;
    padding: 0 7px;
    color: var(--muted);
    font: inherit;
    font-size: calc(11px * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
    background: var(--well);
    border: 0;
    border-radius: 7px;
    cursor: default;
  }
  /* Zoomed: the level stays, in the accent, and takes the window back to 100%. */
  .scaled .level {
    color: var(--accent);
    font-weight: 600;
    background: color-mix(in oklab, var(--accent) 14%, var(--well));
    cursor: pointer;
    transition: background-color 120ms ease;
  }
  .scaled .level:hover {
    background: color-mix(in oklab, var(--accent) 22%, var(--well));
  }
  :global([data-theme='dark']) .scaled .level {
    background: color-mix(in oklab, var(--accent) 20%, var(--well));
  }
  :global([data-theme='dark']) .scaled .level:hover {
    background: color-mix(in oklab, var(--accent) 28%, var(--well));
  }
  /* At 100% it floats beside the steps, over the chips, so pointing at it moves nothing.
     A ring of the title bar's tone keeps it clear of what it covers; the short delay
     keeps it from flashing as the pointer crosses the bar. */
  :global(.fold-pane) .zoom:not(.scaled) .level {
    position: static;
    opacity: 1;
    box-shadow: none;
    transform: none;
  }
  :global(.fold-pane) .zoom:not(.scaled) .level::before {
    display: none;
  }
  .zoom:not(.scaled) .level {
    position: absolute;
    right: calc(100% + 4px);
    opacity: 0;
    box-shadow: 0 0 0 4px var(--title-bar);
    transform: translateX(4px);
    pointer-events: none;
    transition: opacity 100ms ease, transform 100ms ease;
  }
  /* What it covers fades out under it rather than ending mid-letter. */
  .zoom:not(.scaled) .level::before {
    position: absolute;
    top: -4px;
    right: calc(100% + 4px);
    bottom: -4px;
    width: 16px;
    background: linear-gradient(to right, transparent, var(--title-bar));
    content: '';
  }
  .zoom:not(.scaled):is(:hover, :focus-within) .level {
    opacity: 1;
    transform: none;
    transition: opacity 160ms cubic-bezier(0.23, 1, 0.32, 1) 60ms, transform 160ms cubic-bezier(0.23, 1, 0.32, 1) 60ms;
  }
  @media (prefers-reduced-motion: reduce) {
    .zoom .level,
    .zoom:not(.scaled):is(:hover, :focus-within) .level {
      transform: none;
    }
  }
  /* The fold's pane hangs from the bar, not its button, so it stays inside the window however narrow it is. */
  :global(.fold-pane) .meta {
    flex: 1 1 auto;
    min-width: 0;
    flex-wrap: wrap;
    justify-content: flex-end;
  }
  .expand,
  .pop-out {
    display: grid;
    flex: none;
    place-items: center;
    width: 24px;
    height: 24px;
    margin-right: -6px;
    padding: 0;
    color: var(--muted);
    background: none;
    border: 0;
    border-radius: 7px;
    cursor: pointer;
    transition: background-color 120ms ease, color 120ms ease;
  }
  .expand:hover,
  .expand[aria-pressed='true'],
  .pop-out:hover {
    color: var(--text);
  }
  .expand:hover,
  .pop-out:hover {
    background: var(--hover);
  }
  .expand:active,
  .pop-out:active {
    transform: scale(0.94);
  }
  .slim .expand,
  .slim .pop-out {
    width: 20px;
    height: 20px;
    margin-right: -4px;
    border-radius: 6px;
  }
  .close {
    display: grid;
    flex: none;
    place-items: center;
    width: 28px;
    height: 28px;
    padding: 0;
    color: var(--muted);
    background: none;
    border: 0;
    border-radius: 8px;
    cursor: pointer;
    transition: background-color 120ms ease, color 120ms ease;
  }
  .close:hover {
    color: var(--text);
    background: var(--hover);
  }
  .close:active {
    transform: scale(0.94);
  }
  .body {
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    /* Clipped, not scrollable: focusing something sticking out (a popover's field) cannot slide the window's content. */
    overflow: clip;
    border-radius: 0 0 14px 14px;
    cursor: auto;
    user-select: text;
  }
</style>
