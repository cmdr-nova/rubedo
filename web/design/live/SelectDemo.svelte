<script lang="ts">
  import Field from '../../src/lib/ui/parts/Field.svelte';
  import Select from '../../src/lib/ui/parts/Select.svelte';
  import Row from './Row.svelte';

  let effort = $state('high');
</script>

<Row column>
  <Field label="reasoning">
    {#snippet control({ id })}
      <Select {id} bind:value={effort}>
        <option>low</option>
        <option>medium</option>
        <option>high</option>
        <option>max</option>
      </Select>
    {/snippet}
  </Field>
</Row>
