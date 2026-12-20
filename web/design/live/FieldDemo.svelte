<script lang="ts">
  import Field from '../../src/lib/ui/parts/Field.svelte';
  import Input from '../../src/lib/ui/parts/Input.svelte';
  import Switch from '../../src/lib/ui/parts/Switch.svelte';
  import Row from './Row.svelte';

  let name = $state('albedo');
  let url = $state('htp:/albedo.example');
  let blink = $state(true);
</script>

<Row column>
  <Field label="assistant name" help="shown above replies in every client">
    {#snippet control({ id, describedby })}
      <Input {id} aria-describedby={describedby} bind:value={name} />
    {/snippet}
  </Field>
  <Field
    label="public url"
    required
    error={url.startsWith('https://') ? '' : 'start the address with https://'}
  >
    {#snippet control({ id, describedby, invalid })}
      <Input
        {id}
        aria-describedby={describedby}
        aria-invalid={invalid}
        bind:value={url}
      />
    {/snippet}
  </Field>
  <Field label="blink terminal cursor" inline>
    {#snippet control({ id })}
      <Switch {id} bind:checked={blink} />
    {/snippet}
  </Field>
</Row>
