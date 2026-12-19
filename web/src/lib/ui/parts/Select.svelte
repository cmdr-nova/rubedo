<!--
  A native select drawn as a field, with its list as a floating pane where the
  browser allows it. Pass the options (and optgroups) as children. Use it for a
  choice among more than a few; two to four fit a Segmented instead.
-->
<script lang="ts">
  import type { Snippet } from 'svelte';
  import type { HTMLSelectAttributes } from 'svelte/elements';

  type Props = Omit<HTMLSelectAttributes, 'size'> & {
    size?: 'sm' | 'md';
    element?: HTMLSelectElement | null;
    children?: Snippet;
  };
  let {
    value = $bindable(),
    size = 'md',
    element = $bindable(),
    class: className = '',
    children,
    ...rest
  }: Props = $props();
</script>

<select
  {...rest}
  class="select {className}"
  data-size={size}
  bind:value
  bind:this={element}
>
  {@render children?.()}
</select>

<style>
  .select {
    width: 100%;
    min-width: 0;
    height: var(--h-md);
    padding: 0 10px;
    color: var(--text);
    font: inherit;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-md);
    box-shadow: inset 0 0 0 1px var(--edge);
    transition: box-shadow var(--dur-quick) ease;
    display: flex;
    align-items: center;
    padding-inline-end: 30px;
    background: var(--raised) no-repeat right 10px center / 14px
      url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%23888' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='m7 15 5 5 5-5'/%3E%3Cpath d='m7 9 5-5 5 5'/%3E%3C/svg%3E");
    cursor: pointer;
    appearance: none;
  }
  .select:dir(rtl) {
    padding-inline: 10px 30px;
    background-position: left 10px center;
  }
  .select,
  .select::picker(select) {
    appearance: base-select;
  }
  .select::picker-icon {
    display: none;
  }
  .select::picker(select) {
    margin-top: 6px;
    padding: var(--space-2);
    color: var(--text);
    background: var(--raised);
    border: 0;
    border-radius: var(--r-lg);
    box-shadow: var(--float);
  }
  .select :global(option) {
    display: flex;
    gap: 8px;
    padding: 6px 8px;
    border-radius: var(--r-md);
  }
  .select :global(option:hover),
  .select :global(option:focus-visible) {
    background: var(--hover);
    outline: none;
  }
  .select :global(option:checked) {
    color: var(--accent);
    font-weight: var(--weight-medium);
    background: var(--accent-soft);
  }
  .select :global(option::checkmark) {
    display: none;
  }
  .select[data-size='sm'] {
    height: var(--h-sm);
    padding-inline-start: 8px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    border-radius: var(--r-sm);
  }
  @media (hover: hover) {
    .select:hover:not(:focus-visible):not([aria-invalid='true']):not(
        :disabled
      ) {
      box-shadow: inset 0 0 0 1px var(--muted);
    }
  }
  .select:focus-visible {
    box-shadow: inset 0 0 0 1px var(--focus);
    outline-offset: 1px;
  }
  .select[aria-invalid='true'] {
    box-shadow: inset 0 0 0 1px var(--danger);
  }
  .select:disabled {
    opacity: 0.5;
    cursor: not-allowed;
  }
  /* Phones zoom into a field whose text is under 16px. */
  @media (max-width: 760px) {
    .select:is([data-size], [data-mono], *) {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale)));
    }
  }
  @media (forced-colors: active) {
    .select {
      border: 1px solid CanvasText;
    }
  }
</style>
