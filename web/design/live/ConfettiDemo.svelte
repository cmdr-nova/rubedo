<script lang="ts">
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import Confetti from '../../src/lib/ui/parts/Confetti.svelte';

  let burst = $state(0);
</script>

<div class="box">
  <Button variant="primary" icon="sparkles" onclick={() => burst++}>
    celebrate
  </Button>
  <Confetti {burst} />
</div>

<style>
  .box {
    position: relative;
    display: grid;
    place-items: center;
    width: min(420px, 100%);
    height: 240px;
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
    overflow: hidden;
  }
</style>
