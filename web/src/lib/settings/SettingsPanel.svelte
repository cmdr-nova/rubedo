<!--
  A group of fields on a settings page. Groups are not cards: each one after
  the first starts at a --line rule. With `summary` the group folds, as an
  accordion row.
-->
<script lang="ts">
  import type { Snippet } from 'svelte';
  import Icon from '../ui/foundation/Icon.svelte';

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
  <details class="fold" {open}>
    <summary>{summary}<Icon name="chevron-right" class="chev" /></summary>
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
    gap: 22px;
    min-width: 0;
  }
  section:not(:first-child, .plain) {
    padding-top: 22px;
    border-top: 1px solid var(--line);
  }
  details {
    max-width: 520px;
    border-top: 1px solid var(--line);
  }
  /* Folded groups in a row read as one accordion. */
  details:first-child {
    border-top: 0;
  }
  :global(details.fold) + details.fold {
    margin-top: -22px;
  }
  summary {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    min-height: 44px;
    font-weight: var(--weight-medium);
    list-style: none;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  summary::-webkit-details-marker {
    display: none;
  }
  summary :global(.chev) {
    margin-inline-start: auto;
    color: var(--muted);
    transition: transform var(--dur-base) var(--ease-out);
  }
  details[open] > summary :global(.chev) {
    transform: rotate(90deg);
  }
  summary:dir(rtl) :global(.chev) {
    transform: scaleX(-1);
  }
  details .body {
    padding: var(--space-2) 0 var(--space-7);
  }
  @media (prefers-reduced-motion: reduce) {
    summary :global(.chev) {
      transition: none;
    }
  }
</style>
