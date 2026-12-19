<!--
  A field with things inside it: a leading icon, a prefix or suffix
  (`<span class="addon">`), a key or a small Button at the end. Put a bare
  `<input>` in it; the group draws the field and its focus ring. size="sm"
  is 24 high, for toolbars and the composer, with a 20px button inside.
-->
<script lang="ts">
  import type { Snippet } from 'svelte';
  import type { HTMLAttributes } from 'svelte/elements';

  let {
    invalid = false,
    size = 'md',
    children,
    class: className = '',
    ...rest
  }: HTMLAttributes<HTMLDivElement> & {
    invalid?: boolean;
    size?: 'sm' | 'md';
    children: Snippet;
  } = $props();
</script>

<div
  {...rest}
  class="input-group {className}"
  data-size={size}
  data-invalid={invalid || undefined}
>
  {@render children()}
</div>

<style>
  .input-group {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    min-width: 0;
    height: var(--h-md);
    padding: 0 var(--space-2) 0 10px;
    color: var(--muted);
    background: var(--raised);
    border-radius: var(--r-md);
    box-shadow: inset 0 0 0 1px var(--edge);
    transition: box-shadow var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .input-group:hover:not(:focus-within):not([data-invalid]) {
      box-shadow: inset 0 0 0 1px var(--muted);
    }
  }
  .input-group:focus-within {
    box-shadow: inset 0 0 0 1px var(--focus);
    outline: var(--ring);
    outline-offset: 1px;
  }
  .input-group[data-invalid] {
    box-shadow: inset 0 0 0 1px var(--danger);
  }
  .input-group > :global(input) {
    flex: 1;
    min-width: 0;
    height: 100%;
    padding: 0;
    color: var(--text);
    font: inherit;
    background: none;
    border: 0;
    outline: none;
  }
  .input-group > :global(input::placeholder) {
    color: var(--muted);
  }
  .input-group > :global(.addon) {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
  }
  .input-group:has(> :global(.btn:last-child)) {
    padding-inline-end: 4px;
  }
  .input-group:has(> :global(kbd:last-child)) {
    padding-inline-end: 6px;
  }
  .input-group[data-size='sm'] {
    gap: var(--space-3);
    height: var(--h-sm);
    padding: 0 4px 0 8px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    border-radius: var(--r-sm);
  }
  .input-group[data-size='sm'] > :global(.btn) {
    --h: var(--h-xs);
    --r: var(--r-xs);
    --px: 6px;
  }
  .input-group[data-size='sm']:has(> :global(.btn:last-child)) {
    padding-inline-end: 2px;
  }
  /* Phones zoom into a field whose text is under 16px. */
  @media (max-width: 760px) {
    .input-group > :global(input) {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale)));
    }
  }
  @media (forced-colors: active) {
    .input-group {
      border: 1px solid CanvasText;
    }
  }
</style>
