<script lang="ts">
  import HourBars from '../../src/lib/ui/parts/HourBars.svelte';
  import Punchcard from '../../src/lib/ui/parts/Punchcard.svelte';
  import { stats } from '../fixtures/stats';

  let { bars = false }: { bars?: boolean } = $props();
</script>

<div class="frame">
  {#if bars}
    <HourBars
      hours={stats.hours}
      label="typed messages by hour; busiest at 5pm"
    />
  {:else}
    <Punchcard
      rows={stats.punchcard}
      label="typed messages by weekday and hour; busiest on wednesday nights"
    />
  {/if}
</div>

<style>
  .frame {
    width: min(460px, 100%);
  }
</style>
