<script lang="ts">
  import {
    Handle,
    NodeResizer,
    Position,
    type NodeProps,
  } from '@xyflow/svelte';
  import { limits, type SlotNode } from '../board/board.svelte';
  import SectionHead from '../tiles/SectionHead.svelte';
  import { getContext, setContext } from 'svelte';
  import TileView, { DEPTH } from '../tiles/TileView.svelte';
  import WindowSlot from '../tiles/WindowSlot.svelte';

  // Whatever sits on a canvas, a window or a tile of them: edges and corners
  // that resize it, the ends the lines between windows meet, and the slot
  // the window itself is carried into. Notes size and tie themselves. Tiled
  // windows sit in a group with a header of its own: it moves them together,
  // carries their name and lets them go again. A canvas sits in one the same
  // way, its header closing it instead. Filling the board, either is drawn
  // there (tiles/BoardView.svelte) and its place here stays empty.
  let { id, data }: NodeProps<SlotNode> = $props();
  const type = $derived(
    data.tile.kind === 'leaf'
      ? data.board.windows[data.tile.window]?.type
      : undefined,
  );
  const limit = $derived(limits(type));
  const away = $derived(
    data.board.expandedOver && data.board.expanded === data.tile.id,
  );
  const selected = $derived(data.board.selected === data.tile.id);
  const picked = $derived(data.board.picked.has(data.tile.id));
  const naming = {
    get: () => data.board.naming === data.tile.id,
    set: (on: boolean) => (data.board.naming = on ? data.tile.id : null),
  };
  // A group or a canvas is a section: the ones inside it sit a step deeper.
  const outer = getContext<(() => number) | undefined>(DEPTH) ?? (() => 0);
  setContext(DEPTH, () => outer() + 1);
</script>

{#if type !== 'note'}
  <NodeResizer
    minWidth={limit.minWidth}
    minHeight={limit.minHeight}
    lineClass="window-edge"
    handleClass="window-corner"
    onResizeStart={() => (data.board.resizing = true)}
    onResizeEnd={() => (data.board.resizing = false)}
  />
  <!-- Where the lines between a window and the views it opened meet it, on whichever side faces the other (board.edgesOf); nothing to grab. -->
  {#each [Position.Left, Position.Right, Position.Top, Position.Bottom] as position (position)}
    <Handle
      id={position}
      type="target"
      {position}
      isConnectable={false}
      class="tether-end"
    />
    <Handle
      id={position}
      type="source"
      {position}
      isConnectable={false}
      class="tether-end"
    />
  {/each}
{/if}
{#if data.tile.kind === 'leaf'}
  <WindowSlot
    board={data.board}
    window={data.tile.window}
    tile={data.tile.id}
  />
{:else}
  {@const canvas = data.tile.kind === 'canvas'}
  <div
    class="group tray"
    class:nested={outer() > 0}
    class:picked
    class:selected
    data-tile={canvas ? data.tile.id : undefined}
    data-section={canvas ? undefined : data.tile.id}
    style:--depth={outer()}
  >
    <SectionHead
      class={canvas ? 'canvas-handle' : 'group-handle'}
      pane={data.tile.id}
      name={data.tile.name ?? ''}
      placeholder={canvas ? 'canvas' : 'group'}
      bind:renaming={naming.get, naming.set}
      onrename={(name) => data.board.rename(data.tile.id, name)}
      onungroup={() => data.board.ungroup(data.tile.id)}
      onclose={canvas ? () => data.board.closeTile(data.tile.id) : undefined}
      expanded={away}
      onexpand={() => data.board.toggleExpanded(data.tile.id)}
    />
    <div class="tiled">
      {#if !away}<TileView
          board={data.board}
          tile={data.tile}
          headed={false}
        />{/if}
    </div>
  </div>
{/if}

<style>
  .group {
    position: relative;
    display: flex;
    flex-direction: column;
    width: 100%;
    height: 100%;
  }
  /* A flex parent, as the board view is: a split or tabs grows to fill it. */
  .tiled {
    position: relative;
    display: flex;
    flex: 1;
    min-height: 0;
    padding: 0 var(--space-3) var(--space-3);
  }
</style>
