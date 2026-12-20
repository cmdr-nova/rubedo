<script lang="ts">
  import Field from '../../src/lib/ui/parts/Field.svelte';
  import Textarea from '../../src/lib/ui/parts/Textarea.svelte';
  import Row from './Row.svelte';
</script>

<Row column>
  <Field
    label="what should the schedule say?"
    help="sent as you, at the time you pick"
  >
    {#snippet control({ id, describedby })}
      <Textarea
        {id}
        aria-describedby={describedby}
        placeholder="every morning, summarise what changed in the albedo repo overnight"
      />
    {/snippet}
  </Field>
  <Field label="one line">
    {#snippet control({ id })}<Textarea
        {id}
        compact
        value="a compact textarea is as tall as an input"
      />{/snippet}
  </Field>
</Row>
