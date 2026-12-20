<!-- Icons from the hand-drawn set, each drawn by the client's Icon. -->
<script lang="ts">
  import Icon from '../../src/lib/ui/foundation/Icon.svelte';
  import type { IconName } from '../../src/lib/ui/foundation/icons';

  let { names }: { names: IconName[] } = $props();
</script>

<div class="grid">
  {#each names as name (name)}
    <div><Icon {name} />{name}</div>
  {/each}
</div>

<style>
  .grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(96px, 1fr));
    gap: var(--space-3);
    width: 100%;
  }
  .grid > div {
    display: grid;
    justify-items: center;
    gap: var(--space-3);
    padding: var(--space-5) var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    text-align: center;
    border-radius: var(--r-md);
  }
  .grid > div:hover {
    background: var(--hover);
  }
  .grid :global(.icon) {
    color: var(--text);
  }
</style>
