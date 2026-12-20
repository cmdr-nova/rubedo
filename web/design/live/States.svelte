<!-- A grid of a part's states, each a State over its name. -->
<script lang="ts">
  import type { Snippet } from 'svelte';

  let { children }: { children: Snippet } = $props();
</script>

<div class="states">{@render children()}</div>

<style>
  .states {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(150px, 1fr));
    gap: var(--space-6) var(--space-5);
    width: 100%;
  }
</style>
