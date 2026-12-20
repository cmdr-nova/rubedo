<script lang="ts">
  import Checkbox from '../../src/lib/ui/parts/Checkbox.svelte';
  import Row from './Row.svelte';

  let thinking = $state(true);
  let tools = $state(true);
  let commentary = $state(false);
</script>

<Row column>
  <fieldset>
    <legend>show in the trace</legend>
    <Checkbox bind:checked={thinking}>thinking</Checkbox>
    <Checkbox bind:checked={tools}>tool calls</Checkbox>
    <Checkbox bind:checked={commentary} desc="what albedo says between tools">
      commentary
    </Checkbox>
    <Checkbox disabled>raw provider events</Checkbox>
  </fieldset>
</Row>

<style>
  fieldset {
    display: grid;
    gap: var(--space-4);
    margin: 0;
    padding: 0;
    border: 0;
  }
  legend {
    margin-bottom: var(--space-4);
    padding: 0;
    font-weight: var(--weight-medium);
  }
</style>
