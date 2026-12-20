<script lang="ts">
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import Dialog from '../../src/lib/ui/parts/Dialog.svelte';
  import Field from '../../src/lib/ui/parts/Field.svelte';
  import Input from '../../src/lib/ui/parts/Input.svelte';

  let open = $state(false);
  let name = $state('design system');
</script>

<Button icon="pencil" onclick={() => (open = true)}>rename session</Button>
{#if open}
  <Dialog
    aria-labelledby="rename-title"
    aria-describedby="rename-line"
    oncancel={() => (open = false)}
    dismissible
    focus="input"
  >
    {#snippet header()}
      <h2 id="rename-title">rename session</h2>
      <p id="rename-line">
        the name shows in the rail, the window title and search.
      </p>
    {/snippet}
    <Field label="name">
      {#snippet control({ id })}<Input {id} bind:value={name} />{/snippet}
    </Field>
    {#snippet footer()}
      <Button variant="ghost" onclick={() => (open = false)}>cancel</Button>
      <Button variant="primary" onclick={() => (open = false)}>save</Button>
    {/snippet}
  </Dialog>
{/if}
