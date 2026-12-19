<script lang="ts">
  import type { FilterChip } from './api/session-filter';
  import Icon from './ui/foundation/Icon.svelte';
  import Button from './ui/parts/Button.svelte';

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
      <!-- a typed filter is a pressed toggle; a default one is raised -->
      <Button
        size="sm"
        class="chip"
        pressed={chip.typed}
        title={chip.typed
          ? `${chip.description} · click to clear`
          : `default (${chip.description}) · click for ${chip.opposite}`}
        onmousedown={(event) => event.preventDefault()}
        onclick={() => ontoggle(chip)}
      >
        <span class="token">{chip.token}</span>
        {#if chip.typed}<Icon name="x" size={12} />{/if}
      </Button>
    {/each}
  </div>
{/if}

<style>
  .chips {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-3);
  }
  .token {
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-regular);
  }
  .chips :global(.chip[aria-pressed='false']) {
    color: var(--muted);
  }
</style>
