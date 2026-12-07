<script lang="ts">
  import UsageView from './views/UsageView.svelte';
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
    <button aria-label="close usage details" onclick={() => dialog.close()}>
      ×
    </button>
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
    border-radius: 18px 18px 0 0;
    color: var(--text);
    background: var(--surface);
    box-shadow: var(--shadow-lg);
    overflow: hidden;
  }
  dialog[open] {
    display: flex;
    flex-direction: column;
  }
  dialog::backdrop {
    background: rgb(0 0 0 / 0.35);
  }
  header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    padding: 10px 12px 8px 18px;
    background: var(--title-bar);
  }
  h2 {
    margin: 0;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  button {
    width: 44px;
    height: 44px;
    padding: 0;
    border: 0;
    border-radius: 8px;
    color: var(--text);
    background: none;
    font: inherit;
    font-size: calc(var(--type-3xl) * var(--ui-scale));
    cursor: pointer;
  }
  button:hover,
  button:focus-visible {
    background: var(--hover);
  }
</style>
