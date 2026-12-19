<!--
  One setting ticked on or off, saved with its form (a setting that applies at
  once is a Switch). The whole label is the target; `desc` adds a muted line.
-->
<script lang="ts">
  import type { Snippet } from 'svelte';
  import type { HTMLInputAttributes } from 'svelte/elements';

  let {
    checked = $bindable(false),
    indeterminate = false,
    desc = '',
    children,
    ...rest
  }: HTMLInputAttributes & {
    checked?: boolean;
    indeterminate?: boolean;
    desc?: string;
    children?: Snippet;
  } = $props();
</script>

<label class="choice">
  <input type="checkbox" class="check" bind:checked {indeterminate} {...rest} />
  {#if desc}
    <span>{@render children?.()}<span class="desc">{desc}</span></span>
  {:else}
    {@render children?.()}
  {/if}
</label>

<style>
  .choice {
    display: flex;
    align-items: flex-start;
    gap: var(--space-4);
    color: var(--text);
    cursor: pointer;
  }
  .check {
    appearance: none;
    flex: none;
    display: inline-grid;
    place-items: center;
    width: 16px;
    height: 16px;
    margin: 1.5px 0 0;
    background: var(--raised);
    border-radius: var(--r-xs);
    box-shadow: inset 0 0 0 1.5px var(--edge);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      box-shadow var(--dur-quick) ease;
  }
  .check:checked,
  .check:indeterminate {
    background: var(--accent);
    box-shadow: none;
  }
  .check:checked::before {
    content: '';
    width: 10px;
    height: 10px;
    background: var(--on-accent);
    mask: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='black' stroke-width='4' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M20 6 9 17l-5-5'/%3E%3C/svg%3E")
      center / contain no-repeat;
  }
  .check:indeterminate::before {
    content: '';
    width: 8px;
    height: 2px;
    background: var(--on-accent);
    border-radius: 1px;
  }
  .desc {
    display: block;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .choice:has(:disabled) {
    opacity: 0.5;
    cursor: not-allowed;
  }
  .choice:has(:disabled) :disabled {
    opacity: 1;
  }
  @media (forced-colors: active) {
    .check {
      forced-color-adjust: none;
      background: Canvas;
      box-shadow: inset 0 0 0 1px CanvasText;
    }
    .check:is(:checked, :indeterminate) {
      background: Highlight;
      box-shadow: none;
    }
    .check:is(:checked, :indeterminate)::before {
      background: HighlightText;
    }
  }
</style>
