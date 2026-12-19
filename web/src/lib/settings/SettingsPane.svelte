<script lang="ts">
  import type { Snippet } from 'svelte';
  let { children }: { children: Snippet } = $props();
</script>

<div class="pane">{@render children()}</div>

<style>
  /* A settings page: fields and groups stacked about 22px apart. */
  .pane {
    display: flex;
    flex-direction: column;
    gap: 22px;
    min-width: 0;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
</style>
