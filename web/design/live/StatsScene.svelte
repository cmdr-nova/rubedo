<!-- The stats window, reading the guide daemon's year; "gather again" plays the first read of older history. -->
<script lang="ts">
  import StatsView from '../../src/lib/views/StatsView.svelte';
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import { startCounting } from '../fixtures/stats';

  let round = $state(0);
</script>

<div class="scene">
  <div class="window">
    {#key round}<StatsView onwrapped={() => {}} />{/key}
  </div>
  <Button icon="repeat" onclick={() => (startCounting(), round++)}>
    gather again
  </Button>
</div>

<style>
  .scene {
    display: grid;
    justify-items: center;
    gap: var(--space-6);
  }
  .window {
    display: flex;
    width: 100%;
    height: 760px;
    overflow: hidden;
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>
