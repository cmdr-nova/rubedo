<script lang="ts">
  import type { StatsWindow, WindowProps } from '../board/board.svelte';
  import { openWrapped } from '../stats/wrapped.svelte';
  import StatsView from '../views/StatsView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  // What the daemon remembers doing, a year or all time, on its own: no
  // session, so it opens from the palette or /stats and tiles like any window.
  let { id, selected }: WindowProps<StatsWindow> = $props();
</script>

<WindowFrame {id} selected={!!selected} title="stats">
  <StatsView onwrapped={(year) => openWrapped(year)} />
</WindowFrame>
