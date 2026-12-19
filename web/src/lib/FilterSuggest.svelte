<script lang="ts">
  import { fitted } from './ui/popover';
  import type { FilterSuggestion } from './api/session-filter';

  let {
    items,
    active = 0,
    up = false,
    onpick,
    onhover,
  }: {
    items: FilterSuggestion[];
    active?: number;
    up?: boolean;
    onpick: (token: string) => void;
    onhover?: (index: number) => void;
  } = $props();
</script>

{#if items.length}
  <div
    class="suggest"
    class:up
    role="listbox"
    aria-label="filter suggestions"
    {@attach fitted(up)}
  >
    {#each items as item, index (item.token)}
      <button
        type="button"
        class="option"
        class:active={index === active}
        role="option"
        aria-selected={index === active}
        onmousedown={(event) => event.preventDefault()}
        onpointermove={() => onhover?.(index)}
        onclick={() => onpick(item.token)}
      >
        <span class="token">{item.token}</span>
        <span class="desc">{item.description}</span>
      </button>
    {/each}
  </div>
{/if}

<style>
  .suggest {
    position: absolute;
    right: 10px;
    left: 10px;
    top: calc(100% + 4px);
    z-index: 6;
    display: flex;
    flex-direction: column;
    gap: 1px;
    padding: var(--space-2);
    color: var(--text);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
  }
  .suggest.up {
    top: auto;
    right: 12px;
    bottom: calc(100% + 4px);
    left: 12px;
  }
  .option {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-5);
    width: 100%;
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--text);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
  }
  .option.active {
    background: var(--hover);
  }
  @media (hover: hover) {
    .option:hover {
      background: var(--hover);
    }
  }
  .token {
    flex: none;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .desc {
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
</style>
