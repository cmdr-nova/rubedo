<script lang="ts">
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import ProgressBar from '../../src/lib/ui/parts/ProgressBar.svelte';
  import Row from './Row.svelte';

  let value = $state(0.63);
</script>

<Row column>
  <ProgressBar
    {value}
    label="gathering 2026"
    valuetext="{Math.round(value * 100)}%"
  />
  <ProgressBar value={null} label="getting started" />
  <Button
    icon="repeat"
    onclick={() => (value = value >= 1 ? 0 : Math.min(1, value + 0.2))}
  >
    a little further
  </Button>
</Row>
