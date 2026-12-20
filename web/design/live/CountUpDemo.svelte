<script lang="ts">
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import CountUp from '../../src/lib/ui/parts/CountUp.svelte';
  import Row from './Row.svelte';

  let round = $state(0);
</script>

<Row column>
  {#key round}
    <p class="big"><CountUp value={150167} /></p>
    <p class="big">
      <CountUp value={98.2} format={(count) => `${count.toFixed(1)}%`} />
    </p>
  {/key}
  <Button icon="repeat" onclick={() => round++}>count again</Button>
</Row>

<style>
  .big {
    margin: 0;
    font-size: calc(var(--type-3xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
</style>
