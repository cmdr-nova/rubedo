<script lang="ts">
  import Field from '../../src/lib/ui/parts/Field.svelte';
  import Input from '../../src/lib/ui/parts/Input.svelte';
  import Row from './Row.svelte';
</script>

<Row column>
  <Field label="workspace">
    {#snippet control({ id })}<Input
        {id}
        value="~/Developer/albedo"
        mono
      />{/snippet}
  </Field>
  <Field label="public url" required>
    {#snippet control({ id })}<Input {id} placeholder="https://" />{/snippet}
  </Field>
</Row>
