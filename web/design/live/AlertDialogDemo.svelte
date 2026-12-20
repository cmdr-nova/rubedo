<script lang="ts">
  import Icon from '../../src/lib/ui/foundation/Icon.svelte';
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import Dialog from '../../src/lib/ui/parts/Dialog.svelte';

  let open = $state(false);
</script>

<Button variant="danger" icon="trash-2" onclick={() => (open = true)}>
  delete worktrees
</Button>
{#if open}
  <Dialog
    role="alertdialog"
    aria-labelledby="delete-title"
    aria-describedby="delete-line"
    oncancel={() => (open = false)}
    focus="footer button"
  >
    {#snippet header()}
      <h2 id="delete-title">
        <Icon name="triangle-alert" />delete 3 worktrees?
      </h2>
      <p id="delete-line">
        their files go with them, including 2 uncommitted changes in
        <b>mcp-editor-parity</b>. sessions that used them stay.
      </p>
    {/snippet}
    {#snippet footer()}
      <Button onclick={() => (open = false)}>keep them</Button>
      <Button variant="danger" solid onclick={() => (open = false)}>
        delete 3 worktrees
      </Button>
    {/snippet}
  </Dialog>
{/if}
