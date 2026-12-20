<!-- A row of examples, wrapping, as the guide lays them out. -->
<script lang="ts">
  import type { Snippet } from 'svelte';

  let { column = false, children }: { column?: boolean; children: Snippet } =
    $props();
</script>

<div class="row" class:column>{@render children()}</div>

<style>
  .row {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: center;
    gap: var(--space-4);
  }
  .column {
    flex-direction: column;
    align-items: stretch;
    width: min(380px, 100%);
    gap: var(--space-6);
  }
</style>
