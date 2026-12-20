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
  import { FilterInput } from './sessions/filter-input.svelte';
  import FilterSuggest from './FilterSuggest.svelte';
  import { keepFocus } from './ui/popover';
  import type { SessionFilter } from './api/session-filter';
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

  let dialog = $state<HTMLDialogElement>();
  let menuOpen = $state(false);
  let query = $state(untrack(() => start));
  let active = $state(0);
  let list = $state<HTMLElement>();
  let input = $state<HTMLInputElement>();
  const items = $derived(search(query));
  let closed = false;
  let escapeConsumed = false;
  let clearEscapeTimer: ReturnType<typeof setTimeout> | undefined;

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
  onDestroy(() => clearTimeout(clearEscapeTimer));
  onDestroy(keepFocus());

  $effect(() => {
    if (dialog && !dialog.open) dialog.showModal();
  });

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

  function close() {
    if (closed) return;
    closed = true;
    if (dialog?.open) dialog.close();
    onclose();
  }

  function markEscapeConsumed() {
    escapeConsumed = true;
    clearTimeout(clearEscapeTimer);
    clearEscapeTimer = undefined;
  }

  function choose(item: Item | undefined) {
    if (!item) return;
    if (closeOnChoose) close();
    else input?.focus();
    item.run();
  }

  function keydown(event: KeyboardEvent) {
    if (filter.handleKey(event, { arrows: true, enter: true, escape: true })) {
      if (event.key === 'Escape') markEscapeConsumed();
      return;
    }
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

  function keydownCapture(event: KeyboardEvent) {
    if (event.key !== 'Escape') return;
    if (!event.repeat) {
      escapeConsumed = false;
      clearTimeout(clearEscapeTimer);
      clearEscapeTimer = undefined;
    }
    if (
      menuOpen ||
      (event.target instanceof Element && event.target.closest('.menu-pane'))
    ) {
      markEscapeConsumed();
    }
  }

  function keyup(event: KeyboardEvent) {
    if (event.key !== 'Escape' || !escapeConsumed) return;
    clearTimeout(clearEscapeTimer);
    clearEscapeTimer = setTimeout(() => {
      escapeConsumed = false;
      clearEscapeTimer = undefined;
    }, 0);
  }

  // Nested popovers (FilterMenu) and typeahead suggestions consume the first
  // Escape whether the browser dispatches cancel before or after keydown.
  function cancel(event: Event) {
    const inMenu =
      menuOpen ||
      (event.target instanceof Element &&
        Boolean(event.target.closest('.menu-pane')));
    if (escapeConsumed || inMenu || filter.suggestions) {
      event.preventDefault();
      if (inMenu) menuOpen = false;
      else if (filter.suggestions) filter.dismiss();
      escapeConsumed = false;
      clearTimeout(clearEscapeTimer);
      clearEscapeTimer = undefined;
    }
  }
</script>

{#snippet shortcutHelp()}
  <span class="hint">
    type <kbd>&gt;</kbd> for commands or <kbd>@</kbd> for sessions
  </span>
{/snippet}

<dialog
  bind:this={dialog}
  aria-label="Command palette"
  onpointerdown={(event) => event.target === dialog && close()}
  oncancel={cancel}
  onclose={close}
  onkeydowncapture={keydownCapture}
  onkeyup={keyup}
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
        <FilterMenu {filter} bind:open={menuOpen} />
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
        <span class="label">
          <span class="category">{item.category}:</span>
          {item.label}
        </span>
        {#if item.detail}<span class="detail">{item.detail}</span>{/if}
        {#if item.hint}<kbd>{item.hint}</kbd>{/if}
      </button>
    {:else}
      <p class="none">{searching ? 'searching…' : 'nothing matches'}</p>
    {/each}
  </SearchCard>
</dialog>

<style>
  /* the command part: opened from the keyboard many times a day, so it never animates */
  dialog {
    width: min(560px, calc(100vw - 24px));
    max-width: none;
    max-height: none;
    margin: 12vh auto auto;
    padding: 0;
    overflow: visible;
    color: var(--text);
    background: transparent;
    border: 0;
  }
  dialog::backdrop {
    background: var(--scrim);
  }
  .item {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    width: 100%;
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--ui-scale));
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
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
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .item kbd {
    flex: none;
  }
  .palette-filters {
    position: relative;
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
    padding: var(--space-4) var(--space-5) var(--space-2);
  }
  /* the card is raised. the default chip needs the field tone to stand off it. */
  .palette-filters :global(.btn.chip[aria-pressed='false']) {
    background: var(--field);
  }
  @media (hover: hover) {
    .palette-filters
      :global(.btn.chip[aria-pressed='false']:hover:not(:disabled)) {
      background: color-mix(in oklab, var(--field), var(--text) 5%);
    }
  }
  .none {
    margin: 0;
    padding: var(--space-8);
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
    text-align: center;
  }
  .hint {
    display: inline-flex;
    align-items: center;
    gap: var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
</style>
