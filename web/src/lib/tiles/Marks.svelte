<script lang="ts">
  import { tileElement, type Board } from '../board/board.svelte';
  import { followFrames } from '../ui/popover';
  import type { Mark } from '../board/moves';
  import { half } from '../board/dock.svelte';
  import { frameOf } from './tree';

  // What the layout keys show over the board: a letter on every window to
  // pick from, the half of a window the next one will land in, and a line
  // saying what the keys do now.
  let {
    board,
    picks,
    hint,
  }: { board: Board; picks: Mark[]; hint: string | null } = $props();

  let area = $state<{
    left: number;
    top: number;
    width: number;
    height: number;
  } | null>(null);

  // Measured on mount and when the board resizes, pans, zooms or moves,
  // settling after a few unchanged frames instead of spinning at 60 fps.
  $effect(() => {
    const presel = board.presel;
    if (!presel) return void (area = null);
    let lastKey = '';
    const tile = frameOf(board.root, presel.pane);
    const target = tileElement(tile?.id ?? presel.pane);
    return followFrames(target, () => {
      const current = frameOf(board.root, presel.pane);
      const element = tileElement(current?.id ?? presel.pane);
      const next = element
        ? half(element.getBoundingClientRect(), presel.side)
        : null;
      const key = next
        ? `${next.left},${next.top},${next.width},${next.height}`
        : '';
      if (key === lastKey) return false;
      lastKey = key;
      area = next;
      return true;
    });
  });
</script>

<div class="marks" aria-hidden="true">
  {#if area}
    <div
      class="presel"
      style:left="{area.left}px"
      style:top="{area.top}px"
      style:width="{area.width}px"
      style:height="{area.height}px"
    ></div>
  {/if}
  {#each picks as mark (mark.window)}
    <span
      class="pick"
      class:tab={mark.tab}
      class:own={mark.window === board.selected}
      style:left="{mark.tab
        ? mark.rect.right - 22
        : mark.rect.left + mark.rect.width / 2 - 17}px"
      style:top="{mark.tab
        ? mark.rect.top + mark.rect.height / 2 - 10
        : mark.rect.top + mark.rect.height / 2 - 17}px"
    >
      {mark.letter}
    </span>
  {/each}
</div>
{#if hint}
  <p class="say" role="status">{hint}</p>
{/if}

<style>
  .marks {
    position: fixed;
    inset: 0;
    z-index: var(--z-docking);
    pointer-events: none;
  }
  .presel {
    position: fixed;
    background: repeating-linear-gradient(
      45deg,
      color-mix(in oklab, var(--accent) 18%, transparent) 0 6px,
      transparent 6px 12px
    );
    border: 2px dashed color-mix(in oklab, var(--accent) 70%, transparent);
    border-radius: var(--r-xl);
  }
  .pick {
    position: fixed;
    width: 34px;
    height: 34px;
    color: var(--on-accent);
    font: var(--weight-strong) var(--type-xl)/34px var(--mono);
    text-align: center;
    background: var(--accent);
    border-radius: var(--r-md);
    box-shadow: var(--float);
  }
  .pick.tab {
    width: 20px;
    height: 20px;
    font-size: var(--type-sm);
    line-height: 20px;
    border-radius: var(--r-xs);
  }
  .pick.own {
    opacity: 0.45;
  }
  .say {
    position: absolute;
    bottom: 60px;
    left: 50%;
    z-index: var(--z-docking);
    margin: 0;
    padding: 6px 12px;
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
    transform: translateX(-50%);
    pointer-events: none;
  }
</style>
