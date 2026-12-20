<!-- One state in a States grid: its name, then the part in it. -->
<script lang="ts">
  import type { Snippet } from 'svelte';

  let { label, children }: { label: string; children: Snippet } = $props();
</script>

<div class="state">
  <span class="label">{label}</span>
  {@render children()}
</div>

<style>
  .state {
    display: grid;
    gap: var(--space-3);
    justify-items: start;
  }
  .label {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
</style>
