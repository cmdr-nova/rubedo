<script lang="ts">
  import { onDestroy } from 'svelte';
  import Settings from './Settings.svelte';
  import { keepFocus } from './ui/popover';

  let { onclose }: { onclose: () => void } = $props();
  let dialog = $state<HTMLDialogElement>();
  let view = $state<Settings>();
  onDestroy(keepFocus());
  $effect(() => {
    dialog?.showModal();
  });
</script>

<dialog
  bind:this={dialog}
  aria-label="Settings"
  oncancel={(event) => {
    event.preventDefault();
    view?.requestClose();
  }}
>
  <Settings bind:this={view} showHeader {onclose} />
</dialog>

<style>
  dialog {
    width: 100vw;
    height: 100dvh;
    max-width: none;
    max-height: none;
    margin: 0;
    padding: 0;
    border: 0;
    color: var(--text);
    background: var(--surface);
  }
  dialog::backdrop {
    background: var(--scrim);
  }
</style>
