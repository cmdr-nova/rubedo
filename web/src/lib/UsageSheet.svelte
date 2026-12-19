<script lang="ts">
  import UsageView from './views/UsageView.svelte';
  import Button from './ui/parts/Button.svelte';
  let { onclose }: { onclose: () => void } = $props();
  let dialog: HTMLDialogElement;
  $effect(() => {
    dialog.showModal();
    return () => dialog.close();
  });
</script>

<dialog bind:this={dialog} aria-labelledby="usage-sheet-title" {onclose}>
  <header>
    <h2 id="usage-sheet-title">usage &amp; limits</h2>
    <Button
      variant="ghost"
      icon="x"
      label="close usage details"
      class="close"
      onclick={() => dialog.close()}
    />
  </header>
  <UsageView />
</dialog>

<style>
  dialog {
    /* A bottom sheet is chrome outside a window: its heading and the reading inside it take the
       user's text size for the chrome, the same size the top bar's pane uses. */
    --canvas-scale: var(--ui-scale);
    inset: auto 0 0;
    margin: 0 auto;
    padding: 0 0 env(safe-area-inset-bottom);
    width: min(100%, 760px);
    max-width: 100%;
    height: min(92dvh, 1000px);
    max-height: 100dvh;
    border: 0;
    border-radius: 20px 20px 0 0;
    color: var(--text);
    background: var(--raised);
    box-shadow: var(--overlay);
    overflow: hidden;
  }
  dialog[open] {
    display: flex;
    flex-direction: column;
  }
  /* The artifact's drawer: raised, the overlay shadow, a blurred scrim. */
  dialog::backdrop {
    background: var(--scrim);
    backdrop-filter: blur(2px);
  }
  header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-4);
    /* The close button's cross (about 9px of ink) ends on the content's 16px edge. */
    padding: var(--space-4) calc(16px - (var(--h-md) - 9px) / 2) var(--space-2)
      var(--space-6);
  }
  h2 {
    margin: 0;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
</style>
