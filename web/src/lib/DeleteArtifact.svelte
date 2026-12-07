<script lang="ts">
  import { onMount } from 'svelte';
  import type { Artifact } from './api';

  let {
    artifact,
    remove,
    refresh,
    onclose,
  }: {
    artifact: Artifact;
    remove: (artifact: Artifact) => Promise<void>;
    refresh: () => Promise<void>;
    onclose: () => void;
  } = $props();
  let dialog: HTMLDialogElement;
  let busy = $state(false);
  let problem = $state('');

  onMount(() => dialog.showModal());

  function close() {
    if (busy) return;
    dialog.close();
    onclose();
  }

  async function submit() {
    if (busy) return;
    busy = true;
    try {
      if (problem) await refresh();
      else await remove(artifact);
    } catch {
      problem = problem
        ? "couldn't refresh the artifact list. try again."
        : `couldn't confirm that "${artifact.title}" was deleted. refresh the artifact list to check.`;
      return;
    } finally {
      busy = false;
    }
    close();
  }
</script>

<dialog
  bind:this={dialog}
  aria-labelledby="delete-artifact-title"
  aria-describedby="delete-artifact-warning"
  oncancel={(event) => (event.preventDefault(), close())}
>
  <h2 id="delete-artifact-title">delete "{artifact.title}"?</h2>
  <p id="delete-artifact-warning">
    this permanently deletes all versions of the artifact.
  </p>
  {#if problem}<p role="alert">{problem}</p>{/if}
  <footer>
    <button disabled={busy} onclick={close}>
      {problem ? 'close' : 'keep artifact'}
    </button>
    <button disabled={busy} class:danger={!problem} onclick={submit}>
      {problem ? 'refresh artifact list' : 'delete artifact'}
    </button>
  </footer>
</dialog>

<style>
  dialog {
    width: min(420px, calc(100vw - 32px));
    padding: 16px;
    color: var(--text);
    background: var(--surface);
    border: 1px solid color-mix(in oklab, var(--text) 16%, transparent);
    border-radius: 12px;
    box-shadow: var(--shadow-raised);
    overflow-wrap: anywhere;
  }
  dialog::backdrop {
    background: var(--scrim);
  }
  h2 {
    margin: 0;
    font-size: var(--type-xl);
  }
  p {
    color: var(--muted);
  }
  footer {
    display: flex;
    justify-content: flex-end;
    gap: 8px;
  }
  button {
    padding: 6px 10px;
    color: var(--text);
    font: inherit;
    background: var(--well);
    border: 1px solid color-mix(in oklab, var(--text) 16%, transparent);
    border-radius: 6px;
    cursor: pointer;
  }
  button.danger,
  [role='alert'] {
    color: var(--danger);
  }
</style>
