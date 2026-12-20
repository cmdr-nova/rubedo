<!--
  One number and what it counts: a lifted card with the figure large, its
  label under it and an optional second line. `title` carries the exact
  figure when the shown one is short.
-->
<script lang="ts">
  import type { Snippet } from 'svelte';

  let {
    value,
    label,
    sub,
    tone,
    title,
    children,
  }: {
    value: string;
    label: string;
    sub?: string;
    /** Colours the second line when it is news: a failure share, say. */
    tone?: 'danger' | 'success';
    title?: string;
    /** Drawn in place of `value`, such as a number that counts up. */
    children?: Snippet;
  } = $props();
</script>

<div class="stat-tile" {title}>
  <b>
    {#if children}{@render children()}{:else}{value}{/if}
  </b>
  <span>{label}</span>
  {#if sub}<span class="sub" data-tone={tone}>{sub}</span>{/if}
</div>

<style>
  .stat-tile {
    display: grid;
    align-content: start;
    gap: var(--space-1);
    min-width: 0;
    padding: var(--space-5) var(--space-6);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  b {
    overflow: hidden;
    font-size: calc(var(--type-2xl) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
    font-weight: var(--weight-strong);
    letter-spacing: -0.02em;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.35;
  }
  .sub[data-tone='danger'] {
    color: var(--danger);
  }
  .sub[data-tone='success'] {
    color: var(--success);
  }
</style>
