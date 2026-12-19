<!-- A small fact about something: a count, a state, a tag. Never a button. -->
<script lang="ts">
  import type { Snippet } from 'svelte';

  let {
    tone = 'neutral',
    dot = false,
    children,
  }: {
    tone?: 'neutral' | 'accent' | 'success' | 'warning' | 'danger';
    dot?: boolean;
    children: Snippet;
  } = $props();
</script>

<span class="badge" data-tone={tone}>
  {#if dot}<span class="dot" aria-hidden="true"></span>{/if}
  {@render children()}
</span>

<style>
  .badge {
    display: inline-flex;
    align-items: center;
    gap: var(--space-2);
    height: var(--h-xs);
    padding: 0 7px;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
    background: var(--field);
    border-radius: var(--r-full);
  }
  .badge :global(.icon) {
    --icon: 12px;
  }
  .badge[data-tone='accent'] {
    color: var(--accent);
    background: var(--accent-soft);
  }
  .badge[data-tone='success'] {
    color: var(--success);
    background: var(--success-soft);
  }
  .badge[data-tone='warning'] {
    color: var(--warning);
    background: var(--warning-soft);
  }
  .badge[data-tone='danger'] {
    color: var(--danger);
    background: var(--danger-soft);
  }
  .dot {
    width: 6px;
    height: 6px;
    background: currentColor;
    border-radius: 50%;
  }
</style>
