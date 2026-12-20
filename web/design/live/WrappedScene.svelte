<!-- A year's wrapped, as the overlay frames it, reading the guide daemon's year. -->
<script lang="ts">
  import WrappedView from '../../src/lib/views/WrappedView.svelte';

  let round = $state(0);
</script>

<div class="frame">
  {#key round}
    <WrappedView year={2026} onclose={() => round++} onstats={() => {}} />
  {/key}
</div>

<style>
  .frame {
    width: min(440px, 100%);
    height: 780px;
    overflow: hidden;
    border-radius: var(--r-xl);
    box-shadow: var(--overlay);
  }
</style>
