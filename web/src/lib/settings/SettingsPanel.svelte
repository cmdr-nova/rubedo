<script lang="ts">
  import type { Snippet } from 'svelte';
  let {
    label,
    summary,
    open = false,
    plain = false,
    children,
  }: {
    label?: string;
    summary?: string;
    open?: boolean;
    plain?: boolean;
    children: Snippet;
  } = $props();
</script>

{#if summary}
  <details {open}>
    <summary>{summary}</summary>
    <div class="body">{@render children()}</div>
  </details>
{:else}
  <section class="body" class:plain aria-label={label}>
    {@render children()}
  </section>
{/if}

<style>
  .body {
    display: grid;
    gap: 10px;
    min-width: 0;
  }
  section,
  details {
    padding: clamp(14px, 2.2cqi, 20px);
    border: 1px solid var(--selected);
    border-radius: 12px;
    background: color-mix(in oklab, var(--well) 35%, var(--surface));
  }
  section.plain {
    padding: 0;
    border: 0;
    background: none;
  }
  details {
    padding: 0;
  }
  summary {
    padding: 12px clamp(14px, 2.2cqi, 20px);
    cursor: pointer;
    font-weight: var(--weight-strong);
  }
  summary::marker {
    color: var(--muted);
  }
  summary:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: -2px;
    border-radius: 12px;
  }
  details .body {
    padding: 0 clamp(14px, 2.2cqi, 20px) 16px;
  }
</style>
