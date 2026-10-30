<script lang="ts">
  import { Handle, NodeResizer, Position } from '@xyflow/svelte';
  import type { Snippet } from 'svelte';
  import { SIZE, WINDOW_ZOOM } from '../board.svelte';
  import { boards } from '../boards.svelte';

  // The frame every window shares: a title bar to drag it by, a close
  // button, edges and corners that resize it, and a body that scrolls and
  // selects text instead of moving the canvas. Later views (file, diff,
  // terminal) supply only the parts.
  let {
    id,
    selected,
    title,
    meta,
    autoHeight = false,
    minWidth = SIZE.minWidth,
    minHeight = SIZE.minHeight,
    children,
  }: {
    id: string;
    selected: boolean;
    title: string;
    meta?: Snippet;
    autoHeight?: boolean;
    minWidth?: number;
    minHeight?: number;
    children: Snippet;
  } = $props();

  let resizing = $state(false);

  const zoom = $derived(boards.board?.windowZoom(id) ?? 1);
  const percent = $derived(Math.round(zoom * 100));
</script>

<NodeResizer
  {minWidth}
  {minHeight}
  lineClass="window-edge"
  handleClass="window-corner"
  onResizeStart={() => (resizing = true)}
  onResizeEnd={() => (resizing = false)}
/>
<!-- Where the lines between a window and the views it opened meet it; nothing to grab. -->
{#each [Position.Left, Position.Right, Position.Top, Position.Bottom] as position}
  <Handle id={position} type="target" {position} isConnectable={false} class="tether-end" />
  <Handle id={position} type="source" {position} isConnectable={false} class="tether-end" />
{/each}

<article class="window" class:selected class:resizing class:auto-height={autoHeight}>
  <header class="window-handle">
    <h2 {title}>{title}</h2>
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
          <svg viewBox="0 0 16 16" width="10" height="10" aria-hidden="true"><path d="M4 8h8" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" /></svg>
        </button>
        <button class="step" aria-label="Zoom window in" title="Zoom window in (⌥+)" disabled={zoom >= WINDOW_ZOOM.max} onclick={() => boards.board?.stepWindowZoom(id, 1)}>
          <svg viewBox="0 0 16 16" width="10" height="10" aria-hidden="true"><path d="M4 8h8M8 4v8" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" /></svg>
        </button>
      </span>
    </div>
    <button class="close nodrag" aria-label="Close window" title="Close window (W)" onclick={() => boards.board?.remove(id)}>
      <svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"><path d="M4.5 4.5l7 7M11.5 4.5l-7 7" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" /></svg>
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
  .window.auto-height {
    height: auto;
  }
  .window.auto-height .body {
    overflow: visible;
  }
  header {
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
  .meta {
    display: flex;
    flex: 0 1 auto;
    min-width: 0;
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
    overflow: hidden;
    border-radius: 0 0 14px 14px;
    cursor: auto;
    user-select: text;
  }
</style>
