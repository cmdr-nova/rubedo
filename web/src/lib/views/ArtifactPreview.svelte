<script lang="ts">
  import { hosted } from '../mode';
  import type { ComponentProps } from 'svelte';
  import ArtifactView from './ArtifactView.svelte';

  let props: ComponentProps<typeof ArtifactView> = $props();
</script>

{#if hosted}
  <p>Open the local Albedo web client to view this artifact.</p>
{:else}
  <ArtifactView {...props} />
{/if}

<style>
  p {
    padding: 0 12px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
</style>
