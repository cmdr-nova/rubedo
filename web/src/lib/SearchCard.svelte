<script lang="ts">
  import { type Snippet } from 'svelte';

  // Filterable picker card shared by the command palette (⌘K), the model
  // selector, and the new-session folder picker: a solid `--well` card with a
  // `--surface` search pill (search icon and inset focus ring) at the top, a
  // scrollable list body, and an optional footer slot.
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
    /** Slightly taller header & 14px radius for the standalone command palette. */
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
      <label class="search-field" class:leadingIcon={headEnd}>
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
          aria-label={ariaLabel || placeholder}
          aria-controls={ariaControls}
          aria-activedescendant={ariaActivedescendant}
        />
        <svg
          class="prompt"
          viewBox="0 0 16 16"
          width="13.5"
          height="13.5"
          aria-hidden="true"
        >
          <circle
            cx="7"
            cy="7"
            r="4.5"
            fill="none"
            stroke="currentColor"
            stroke-width="1.5"
          />
          <path
            d="M10.5 10.5L14 14"
            stroke="currentColor"
            stroke-width="1.5"
            stroke-linecap="round"
          />
        </svg>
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
    padding-top: 6px;
    overflow: hidden;
    background: var(--well);
    border-radius: 12px;
  }
  .search-card.large {
    height: auto;
    max-height: 420px;
    padding-top: 7px;
    overflow: visible;
    border-radius: 14px;
    box-shadow: var(--shadow-lg);
  }
  .head {
    position: relative;
    z-index: 2;
    display: flex;
    flex: none;
    align-items: center;
    gap: 8px;
    margin: 0 6px 2px;
    padding: 7px 11px;
    background: var(--surface);
    border-radius: 8px;
    transition: box-shadow 120ms ease;
  }
  .large .head {
    z-index: 7;
    margin: 0 7px 3px;
    padding: 9px 13px;
    border-radius: 9px;
  }
  .head:focus-within {
    box-shadow: inset 0 0 0 1.5px
      color-mix(in oklab, var(--surface) 45%, var(--accent) 55%);
  }
  .search-field {
    display: flex;
    flex: 1;
    align-items: center;
    gap: inherit;
    min-width: 0;
  }
  .leadingIcon .prompt {
    order: -1;
  }
  .prompt {
    flex: none;
    color: var(--accent);
  }
  .head input {
    flex: 1;
    min-width: 0;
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
    color: var(--faint);
  }
  @media (max-width: 760px) {
    .head input {
      font-size: max(16px, calc(var(--type-lg) * var(--ui-scale)));
    }
  }
  .list {
    flex: 1;
    min-height: 0;
    padding: 5px 6px;
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  .foot {
    display: flex;
    flex: none;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 6px 10px 7px;
    border-top: 1px solid color-mix(in oklab, var(--text) 6%, transparent);
  }
</style>
