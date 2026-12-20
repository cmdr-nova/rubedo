<!-- A year's wrapped, as the overlay frames it, reading the guide daemon's year; "count again" plays a first count before the story. -->
<script lang="ts">
  import WrappedView from '../../src/lib/views/WrappedView.svelte';
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import { startCounting } from '../fixtures/stats';

  let round = $state(0);

  function countAgain() {
    startCounting();
    round++;
  }
</script>

<div class="scene">
  <div class="frame">
    {#key round}
      <WrappedView year={2026} onclose={() => round++} onstats={() => {}} />
    {/key}
  </div>
  <Button icon="repeat" onclick={countAgain}>count again</Button>
</div>

<style>
  .scene {
    display: grid;
    justify-items: center;
    gap: var(--space-6);
  }
  .frame {
    width: min(440px, 100%);
    height: 780px;
    overflow: hidden;
    border-radius: var(--r-xl);
    box-shadow: var(--overlay);
  }
</style>
