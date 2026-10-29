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

  const zoom = $derived(boards.board?.windowZoom(id) ?? 1);
  const percent = $derived(Math.round(zoom * 100));
</script>

<NodeResizer {minWidth} {minHeight} lineClass="window-edge" handleClass="window-corner" />
<!-- Where the lines between a window and the views it opened meet it; nothing to grab. -->
<Handle type="target" position={Position.Left} isConnectable={false} class="tether-end" />
<Handle type="source" position={Position.Right} isConnectable={false} class="tether-end" />

<article class="window" class:selected class:auto-height={autoHeight}>
  <header class="window-handle">
    <h2 {title}>{title}</h2>
    {#if meta}<span class="meta">{@render meta()}</span>{/if}
    <div class="zoom nodrag" class:scaled={percent !== 100} role="group" aria-label="Window zoom">
      <button
        class="step"
        aria-label="Zoom window out"
        title="Zoom window out (⌥−)"
        disabled={zoom <= WINDOW_ZOOM.min}
        onclick={() => boards.board?.stepWindowZoom(id, -1)}
      >
        <svg viewBox="0 0 16 16" width="11" height="11" aria-hidden="true"><path d="M4 8h8" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" /></svg>
      </button>
      <button
        class="level"
        aria-label="Window zoom {percent}%, reset to 100%"
        title="Window zoom (click or ⌥0 for 100%)"
        onclick={() => boards.board?.zoomWindow(id, 1)}
      >{percent}%</button>
      <button
        class="step"
        aria-label="Zoom window in"
        title="Zoom window in (⌥+)"
        disabled={zoom >= WINDOW_ZOOM.max}
        onclick={() => boards.board?.stepWindowZoom(id, 1)}
      >
        <svg viewBox="0 0 16 16" width="11" height="11" aria-hidden="true"><path d="M4 8h8M8 4v8" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" /></svg>
      </button>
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
    display: flex;
    flex: none;
    align-items: center;
    height: 24px;
    padding: 0 2px;
    color: var(--muted);
    background: var(--well);
    border-radius: 7px;
  }
  .zoom button {
    display: grid;
    place-items: center;
    height: 20px;
    padding: 0;
    color: inherit;
    font: inherit;
    background: none;
    border: 0;
    border-radius: 5px;
    cursor: pointer;
    transition: background-color 120ms ease, color 120ms ease;
  }
  .zoom .step {
    width: 18px;
  }
  .zoom .level {
    min-width: 32px;
    padding: 0 3px;
    font-size: calc(11px * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .zoom.scaled .level {
    color: var(--accent);
    font-weight: 600;
  }
  .zoom button:hover:not(:disabled) {
    color: var(--text);
    background: var(--hover);
  }
  .zoom button:disabled {
    opacity: 0.35;
    cursor: default;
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
