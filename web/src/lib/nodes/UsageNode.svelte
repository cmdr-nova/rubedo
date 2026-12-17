<script lang="ts">
  import type { UsageWindow, WindowProps } from '../board/board.svelte';
  import UsageView from '../views/UsageView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  // What the provider calls used and what is left of each limit, on its own: no
  // session, so it opens from the top bar's menu or the palette and tiles,
  // docks and pops out like any other window.
  let { id, selected }: WindowProps<UsageWindow> = $props();
</script>

<WindowFrame {id} selected={!!selected} title="usage &amp; limits">
  <UsageView />
</WindowFrame>
