<script lang="ts">
  import type { Component } from 'svelte';

  // A window whose component loads on first use (lazy.ts). `props` is passed
  // through as one object, so getters on it stay live.
  let {
    load,
    props,
  }: { load: () => Promise<Component<any>>; props: Record<string, unknown> } =
    $props();
</script>

{#await load() then Loaded}<Loaded {...props} />{/await}
