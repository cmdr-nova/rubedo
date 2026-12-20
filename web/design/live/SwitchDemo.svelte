<script lang="ts">
  import Field from '../../src/lib/ui/parts/Field.svelte';
  import Switch from '../../src/lib/ui/parts/Switch.svelte';
  import Row from './Row.svelte';

  let faces = $state(true);
  let collapse = $state(false);
</script>

<Row column>
  <Field label="animate session faces" inline>
    {#snippet control({ id })}<Switch {id} bind:checked={faces} />{/snippet}
  </Field>
  <Field label="collapse traces" inline>
    {#snippet control({ id })}<Switch {id} bind:checked={collapse} />{/snippet}
  </Field>
  <Field label="send usage to discord" inline>
    {#snippet control({ id })}<Switch {id} disabled />{/snippet}
  </Field>
</Row>
