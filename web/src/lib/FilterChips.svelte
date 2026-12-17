<script lang="ts">
  import type { FilterChip } from './api/session-filter';

  let {
    chips,
    ontoggle,
  }: {
    chips: FilterChip[];
    ontoggle: (chip: FilterChip) => void;
  } = $props();
</script>

{#if chips.length}
  <div class="chips" role="group" aria-label="session filters">
    {#each chips as chip (chip.key)}
      <button
        type="button"
        class="chip"
        class:typed={chip.typed}
        title={chip.typed
          ? `${chip.description} · click to clear`
          : `default (${chip.description}) · click for ${chip.opposite}`}
        onmousedown={(event) => event.preventDefault()}
        onclick={() => ontoggle(chip)}
      >
        <span class="token">{chip.token}</span>
        {#if chip.typed}<span class="clear" aria-hidden="true">×</span>{/if}
      </button>
    {/each}
  </div>
{/if}

<style>
  .chips {
    display: flex;
    flex-wrap: wrap;
    gap: 5px;
  }
  .chip {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    height: calc(22px * var(--ui-scale));
    padding: 0 9px;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: none;
    border: 1px solid color-mix(in oklab, var(--text) 13%, transparent);
    border-radius: 999px;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      color 120ms ease,
      border-color 120ms ease;
  }
  .chip:hover {
    color: var(--text);
    border-color: color-mix(in oklab, var(--text) 24%, transparent);
  }
  .chip.typed {
    color: var(--text);
    background: color-mix(in oklab, var(--accent) 12%, var(--field));
    border-color: color-mix(in oklab, var(--accent) 34%, transparent);
  }
  .chip.typed:hover {
    background: color-mix(in oklab, var(--accent) 18%, var(--field));
    border-color: color-mix(in oklab, var(--accent) 48%, transparent);
  }
  .clear {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1;
  }
</style>
