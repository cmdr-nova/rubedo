<script lang="ts" module>
  export interface Item {
    key: string;
    kind: 'command' | 'session' | 'artifact';
    category: string;
    label: string;
    detail?: string;
    hint?: string;
    run: () => void;
  }

  export function itemLabel(item: Pick<Item, 'category' | 'label'>): string {
    return `${item.category}: ${item.label}`;
  }
</script>

<script lang="ts">
  import { onDestroy, untrack } from 'svelte';
  import FilterChips from './FilterChips.svelte';
  import FilterMenu from './FilterMenu.svelte';
  import { FilterInput } from './filter-input.svelte';
  import FilterSuggest from './FilterSuggest.svelte';
  import { keepFocus } from './popover';
  import type { SessionFilter } from './session-filter';
  import SearchCard from './SearchCard.svelte';

  // Opens and closes without animation: it is used many times a day and
  // should feel like part of the keyboard.
  let {
    placeholder,
    search,
    onclose,
    start = '',
    filterDefaults,
    searching = false,
    closeOnChoose = true,
    onquery,
  }: {
    placeholder: string;
    search: (query: string) => Item[];
    onclose: () => void;
    start?: string;
    /** When given, the palette shows session filter chips and token completions. */
    filterDefaults?: SessionFilter;
    searching?: boolean;
    closeOnChoose?: boolean;
    /** Hears each query and active filter as they change. */
    onquery?: (query: string, filter: SessionFilter) => void;
  } = $props();

  let query = $state(untrack(() => start));
  let active = $state(0);
  let list = $state<HTMLElement>();
  let input = $state<HTMLInputElement>();
  const items = $derived(search(query));

  const filter = new FilterInput({
    query: () => query,
    setQuery: (value) => (query = value),
    input: () => input,
    defaults: () => filterDefaults,
    offset: () => {
      if (!filterDefaults) return null;
      const trimmed = query.trimStart();
      if (trimmed.startsWith('>')) return null;
      return query.length - trimmed.length + (trimmed.startsWith('@') ? 1 : 0);
    },
  });
  onDestroy(keepFocus());

  $effect(() => {
    query;
    active = 0;
  });

  // Deleting the last result can move the end of the list above the selection.
  $effect(() => {
    if (active >= items.length) active = Math.max(0, items.length - 1);
  });

  $effect(() => onquery?.(query, filter.activeTyped));

  $effect(() => {
    list
      ?.querySelector(`[data-index="${active}"]`)
      ?.scrollIntoView({ block: 'nearest' });
  });

  function choose(item: Item | undefined) {
    if (!item) return;
    if (closeOnChoose) onclose();
    else input?.focus();
    item.run();
  }

  function keydown(event: KeyboardEvent) {
    if (filter.handleKey(event, { arrows: true, enter: true, escape: true }))
      return;
    const step =
      { ArrowDown: 1, ArrowUp: -1 }[event.key] ??
      (event.ctrlKey ? { n: 1, p: -1 }[event.key] : undefined);
    if (step) {
      event.preventDefault();
      active = (active + step + items.length) % Math.max(items.length, 1);
    } else if (event.key === 'Enter') {
      event.preventDefault();
      choose(items[active]);
    }
  }

  function dismiss(event: KeyboardEvent) {
    if (
      event.key === 'Escape' &&
      !event.defaultPrevented &&
      !(event.target instanceof Element && event.target.closest('.menu-pane'))
    ) {
      event.preventDefault();
      onclose();
    }
  }
</script>

{#snippet shortcutHelp()}
  <span>type &gt; for commands or @ for sessions</span>
{/snippet}

<div
  class="backdrop"
  role="presentation"
  onpointerdown={(event) => event.target === event.currentTarget && onclose()}
>
  <div
    class="palette-wrap"
    role="dialog"
    aria-label="Command palette"
    aria-modal="true"
    tabindex="-1"
    onkeydown={dismiss}
  >
    <SearchCard
      bind:query
      bind:list
      bind:input
      {placeholder}
      foot={filterDefaults ? shortcutHelp : undefined}
      ariaControls="palette-list"
      ariaActivedescendant={items[active] ? `palette-${active}` : undefined}
      autofocus
      large
      oncursor={filter.syncCursor}
      onkeydown={keydown}
    >
      {#snippet headEnd()}
        {#if filter.slice !== null}
          <FilterMenu {filter} />
        {/if}
      {/snippet}
      {#snippet belowHead()}
        {#if filter.chips.length || filter.suggestions}
          <div class="palette-filters">
            <FilterChips
              chips={filter.chips}
              ontoggle={(chip) => void filter.flip(chip)}
            />
            {#if filter.suggestions}
              <FilterSuggest
                items={filter.suggestions.items}
                active={filter.activeIndex}
                onhover={(index) => filter.setActive(index)}
                onpick={(token) => void filter.pick(token)}
              />
            {/if}
          </div>
        {/if}
      {/snippet}
      {#each items as item, index (item.key)}
        <button
          type="button"
          id="palette-{index}"
          role="option"
          aria-selected={index === active}
          data-index={index}
          class="item"
          class:active={index === active}
          onpointermove={() => (active = index)}
          onclick={() => choose(item)}
        >
          <span class="label"
            ><span class="category">{item.category}:</span> {item.label}</span
          >
          {#if item.detail}<span class="detail">{item.detail}</span>{/if}
          {#if item.hint}<kbd>{item.hint}</kbd>{/if}
        </button>
      {:else}
        <p class="none">{searching ? 'searching…' : 'nothing matches'}</p>
      {/each}
    </SearchCard>
  </div>
</div>

<style>
  .backdrop {
    position: fixed;
    inset: 0;
    z-index: var(--z-palette);
    display: flex;
    align-items: center;
    justify-content: center;
    background: var(--scrim);
  }
  .palette-wrap {
    width: min(560px, calc(100vw - 32px));
  }
  .item {
    display: flex;
    align-items: center;
    gap: 10px;
    width: 100%;
    height: 34px;
    padding: 0 10px;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--ui-scale));
    text-align: left;
    background: none;
    border: 0;
    border-radius: 7px;
    cursor: pointer;
  }
  .item.active {
    background: var(--hover);
  }
  .label {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .category {
    color: var(--accent);
  }
  .detail {
    flex: none;
    max-width: 45%;
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .palette-filters {
    position: relative;
    display: flex;
    flex-direction: column;
    gap: 6px;
    padding: 4px 9px 2px;
  }
  .none {
    margin: 10px;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
</style>
