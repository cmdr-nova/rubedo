<script lang="ts">
  import type { Snippet } from 'svelte';
  let { children }: { children: Snippet } = $props();
</script>

<div class="pane">{@render children()}</div>

<style>
  .pane {
    display: flex;
    flex-direction: column;
    gap: calc(14px * var(--ui-scale, 1));
    min-width: 0;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale, 1));
  }
</style>
