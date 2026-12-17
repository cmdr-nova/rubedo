<script lang="ts">
  import type { Component } from 'svelte';
  import type { Window, WindowProps } from '../board/board.svelte';

  // A window whose component loads on first use (lazy.ts). `props` is passed
  // through as one object, so getters on it stay live.
  let {
    load,
    props,
  }: {
    load: () => Promise<Component<WindowProps<Window>>>;
    props: WindowProps<Window>;
  } = $props();
</script>

{#await load() then Loaded}<Loaded {...props} />{/await}
