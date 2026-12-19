<script lang="ts">
  import type { Board } from '../board/board.svelte';
  import Gesture, { drawn } from '../Gesture.svelte';
  import { canvasKeys } from '../ui/keys';
  import Button from '../ui/parts/Button.svelte';
  import { canvasOf, type Canvas } from './tree';

  // A canvas's view bar: the keys it answers that nothing on screen shows,
  // as the terminal's footer lists them (the key and the gesture with it,
  // drawn to keep the card short; the board's own canvas only, since one
  // inside the layout answers the same keys), and its zoom, fit and overview
  // map. A
  // canvas inside the layout can fill the board from here, and in the tiles
  // be closed (its windows stay) or carried by its grip beside another tile
  // (dock.svelte.ts); one on a canvas has its header for those.
  let {
    board,
    canvas,
    shown,
    width = $bindable(188),
    onenter,
    onleave,
  }: {
    board: Board;
    canvas: Canvas;
    shown: boolean;
    width?: number;
    onenter: () => void;
    onleave: () => void;
  } = $props();

  const hints = canvasKeys.filter(({ where }) => where !== 'pane');
  // What a finger does here, for a touch screen with no keyboard (keyboard.ts).
  const touches = [
    { does: 'pan', with: 'drag' },
    { does: 'zoom', with: 'pinch' },
    { does: 'note', with: 'double-tap' },
  ];

  const nested = $derived(board.root.id !== canvas.id);
  const tiled = $derived(nested && !canvasOf(board.root, canvas.id));
  const zoom = $derived(Math.round(board.viewOf(canvas.id).zoom * 100));
</script>

<div
  class="view"
  class:shown
  onpointerenter={onenter}
  onpointerleave={onleave}
  role="presentation"
>
  {#if !nested}
    <p class="hints touch" aria-hidden="true">
      {#each touches as touch (touch.does)}
        <span class="hint"><kbd>{touch.with}</kbd> {touch.does}</span>
      {/each}
    </p>
    <p class="hints keys" aria-hidden="true">
      {#each hints as { keys, does } (does)}
        <span class="hint">
          <kbd>
            {#each keys as key, at (at)}
              {#if drawn(key)}<Gesture kind={key} />{:else}{key}{/if}
            {/each}
          </kbd>
          {does}
        </span>
      {/each}
    </p>
  {/if}
  <div
    class="controls"
    role="toolbar"
    aria-label="canvas controls"
    tabindex="-1"
    bind:offsetWidth={width}
  >
    <Button
      variant="ghost"
      class="step"
      icon="minus"
      label="Zoom out"
      title="Zoom out (−)"
      onclick={() => board.stepZoom(-1, canvas.id)}
    />
    <Button
      variant="ghost"
      class="level"
      title="Zoom to 100% (⇧0)"
      onclick={() => board.zoomTo(1, canvas.id)}
    >
      {zoom}%
    </Button>
    <Button
      variant="ghost"
      class="step"
      icon="plus"
      label="Zoom in"
      title="Zoom in (+)"
      onclick={() => board.stepZoom(1, canvas.id)}
    />
    <Button
      variant="ghost"
      class="fit"
      icon="maximize-corners"
      label="Fit all windows"
      title="Fit all windows (⇧1)"
      onclick={() => board.fit(canvas.id)}
    />
    <Button
      variant="ghost"
      class="map"
      icon="panels-top-left"
      label="Overview map"
      pressed={!!canvas.map}
      title="Overview map (M)"
      onclick={() => board.toggleMap(canvas.id)}
    />
    {#if nested}
      {@const expanded = board.expanded === canvas.id}
      <Button
        variant="ghost"
        icon={expanded ? 'minimize-corners' : 'maximize-corners'}
        label={expanded ? 'Unfocus canvas' : 'Focus canvas'}
        pressed={expanded}
        title={expanded
          ? 'Back to the board (esc)'
          : 'Focus: fill the board with this canvas'}
        onclick={() => board.toggleExpanded(canvas.id)}
      />
    {/if}
    {#if tiled}
      <Button
        variant="ghost"
        class="grip"
        icon="grip"
        label="Move canvas"
        title="Drag to move this canvas beside another tile"
        data-dock-tile={canvas.id}
      />
      <Button
        variant="ghost"
        icon="layers"
        label="Ungroup"
        title="Ungroup: its windows are tiled in its place"
        onclick={() => board.ungroup(canvas.id)}
      />
      <Button
        variant="ghost"
        icon="x"
        label="Close canvas"
        title="Close canvas and the windows in it"
        onclick={() => board.closeTile(canvas.id)}
      />
    {/if}
  </div>
</div>

<style>
  /* Hidden, it lets clicks through to whatever window sits under it. */
  .view {
    visibility: hidden;
    opacity: 0;
    transition:
      opacity 600ms ease,
      visibility 0s linear 600ms;
    position: absolute;
    right: 14px;
    bottom: 14px;
    left: 14px;
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    /* The stretch between the hints and the controls is still canvas. */
    pointer-events: none;
  }
  .view.shown,
  .view:focus-within {
    visibility: visible;
    opacity: 1;
    transition:
      opacity var(--dur-base) ease,
      visibility 0s;
  }
  @media (prefers-reduced-motion: reduce) {
    .view {
      transition: none;
    }
  }
  .controls > :global(.grip) {
    cursor: grab;
    touch-action: none;
  }
  /* The zoom level is a reading, so it stays regular. */
  .controls > :global(.level) {
    min-width: 52px;
    padding: 0 var(--space-3);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-regular);
    font-variant-numeric: tabular-nums;
  }
  /* A small canvas tile, or one on a canvas zoomed out, keeps its grip,
     close and zoom level, the level still a reset to 100%: fit and the map
     go first, then the zoom steps. */
  @container canvas (max-width: 300px) or (max-height: 200px) {
    .controls > :global(:is(.fit, .map)) {
      display: none;
    }
  }
  @container canvas (max-width: 220px) or (max-height: 140px) {
    .view {
      right: 6px;
      left: 6px;
    }
    .controls > :global(.step) {
      display: none;
    }
  }
  .controls {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-1);
    margin-left: auto;
    pointer-events: auto;
    padding: var(--space-2);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
  }
  /* As the terminal's footer, the key standing out from what it does, each
     pair on a surface of its own beside the controls. One row of them: on a
     narrow canvas the ones that do not fit wrap out of sight, never cut in
     half; the padding is room for their shadows. */
  .hints {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 16px 6px;
    min-width: 0;
    height: 46px;
    margin: -8px;
    padding: 8px;
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    pointer-events: none;
  }
  /* Centred rather than on a baseline: a key that is all drawing has none. */
  .hints.touch {
    display: none;
  }
  /* With no keyboard or trackpad (keyboard.ts), the gestures instead. */
  :global(html[data-touch]) .hints.keys {
    display: none;
  }
  :global(html[data-touch]) .hints.touch {
    display: flex;
  }
  .hints .hint {
    display: flex;
    align-items: center;
    gap: 5px;
    height: var(--h-md);
    padding: 0 10px;
    background: var(--raised);
    border-radius: var(--r-md);
    box-shadow: var(--rise);
  }
  .hints kbd {
    display: inline-flex;
    align-items: center;
    gap: 3px;
    min-width: 0;
    height: auto;
    padding: 0;
    color: var(--text);
    font: inherit;
    background: none;
    box-shadow: none;
  }
</style>
