<script lang="ts">
  import { type Snippet } from 'svelte';
  import Icon from './ui/foundation/Icon.svelte';

  // Filterable picker card shared by the command palette (⌘K), the model
  // selector, and the new-session folder picker: a raised card with a search
  // row over a line, a scrollable list body, and an optional footer slot.
  let {
    query = $bindable(''),
    list = $bindable(),
    input = $bindable(),
    placeholder = '',
    ariaLabel,
    ariaControls,
    ariaActivedescendant,
    autofocus = false,
    large = false,
    onkeydown,
    oncursor,
    head,
    headEnd,
    belowHead,
    children,
    foot,
  }: {
    query?: string;
    list?: HTMLElement;
    input?: HTMLInputElement;
    placeholder?: string;
    ariaLabel?: string;
    ariaControls?: string;
    ariaActivedescendant?: string;
    autofocus?: boolean;
    /** The command palette's taller search row, larger text and overlay shadow. */
    large?: boolean;
    onkeydown?: (event: KeyboardEvent) => void;
    oncursor?: () => void;
    /** Custom header content (e.g. NewSession's directory breadcrumb bar) instead of the search input. */
    head?: Snippet;
    headEnd?: Snippet;
    belowHead?: Snippet;
    children: Snippet;
    foot?: Snippet;
  } = $props();

  function focusOnMount(field: HTMLInputElement) {
    if (autofocus) {
      field.focus();
      queueMicrotask(() => field.isConnected && field.focus());
    }
  }
</script>

<div class="search-card" class:large>
  {#if head}
    <div class="head custom">
      {@render head()}
    </div>
  {:else}
    <div class="head">
      <label class="search-field">
        <Icon name="search" />
        <input
          {@attach focusOnMount}
          bind:this={input}
          bind:value={query}
          {onkeydown}
          oninput={oncursor}
          onclick={oncursor}
          onkeyup={oncursor}
          type="text"
          {placeholder}
          spellcheck="false"
          autocomplete="off"
          role="combobox"
          aria-expanded="true"
          aria-autocomplete="list"
          aria-label={ariaLabel || placeholder}
          aria-controls={ariaControls}
          aria-activedescendant={ariaActivedescendant}
        />
      </label>
      {@render headEnd?.()}
    </div>
  {/if}

  {@render belowHead?.()}

  <div
    class="list nowheel holds-wheel"
    id={ariaControls}
    role="listbox"
    aria-label={ariaLabel || placeholder}
    bind:this={list}
  >
    {@render children()}
  </div>

  {#if foot}
    <div class="foot">
      {@render foot()}
    </div>
  {/if}
</div>

<style>
  .search-card {
    position: relative;
    display: flex;
    flex-direction: column;
    height: var(--selector-height, 320px);
    overflow: hidden;
    color: var(--text);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .search-card.large {
    height: auto;
    overflow: visible;
    border-radius: var(--r-xl);
    box-shadow: var(--overlay);
  }
  .head {
    position: relative;
    z-index: 2;
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-5);
    height: var(--h-lg);
    padding: 0 var(--space-5);
    color: var(--muted);
    border-bottom: 1px solid var(--line);
  }
  .large .head {
    z-index: 7;
    height: 48px;
    padding: 0 var(--space-6);
  }
  /* a quiet button ending the row hangs into the padding by its own inset,
     so its ink sits as far from the edge as the search icon's */
  .head > :global(:last-child .btn[data-variant='ghost']:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .search-field {
    display: flex;
    flex: 1;
    align-items: center;
    gap: inherit;
    min-width: 0;
    height: 100%;
  }
  .head input {
    flex: 1;
    min-width: 0;
    height: 100%;
    padding: 0;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: none;
    border: 0;
    outline: none;
  }
  .large .head input {
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  .head input::placeholder {
    color: var(--muted);
  }
  @media (max-width: 760px) {
    .head input {
      font-size: max(16px, calc(var(--type-lg) * var(--ui-scale)));
    }
  }
  .list {
    flex: 1;
    min-height: 0;
    padding: var(--space-2);
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
    scrollbar-color: var(--edge) transparent;
  }
  .large .list {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    align-content: start;
    gap: 1px;
    max-height: 360px;
  }
  .foot {
    display: flex;
    flex: none;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-6);
    padding: var(--space-4) var(--space-5);
    border-top: 1px solid var(--line);
  }
  .large .foot {
    padding-inline: var(--space-6);
  }
</style>
