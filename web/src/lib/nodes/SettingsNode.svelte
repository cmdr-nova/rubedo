<script lang="ts">
  import { onMount } from 'svelte';
  import { boards } from '../board/boards.svelte';
  import {
    boardOf,
    type SettingsWindow,
    type WindowProps,
  } from '../board/board.svelte';
  import Settings from '../Settings.svelte';
  import { hosts } from '../tiles/hosts';
  import WindowFrame from './WindowFrame.svelte';

  let { id, selected }: WindowProps<SettingsWindow> = $props();
  // Captured on mount, so changing boards never hands ownership to the new board.
  const owner = boards.board!;
  let view = $state<Settings>();
  let discarding = false;

  onMount(() =>
    owner.guardClose(id, () => discarding || (view?.canClose() ?? true)),
  );
  $effect(() => {
    // Keep this board's settings editor mounted while its board is hidden:
    // drafts and in-flight saves are not serialized into the saved layout.
    if (boardOf(owner.id)?.windows[id]) hosts.hold(owner.id, id, 'settings');
    else hosts.free(owner.id, id, 'settings');
  });

  function close() {
    discarding = true;
    owner.remove(id);
  }
</script>

<WindowFrame {id} {selected} title="settings" canPopOut={false}>
  <Settings bind:this={view} onclose={close} boardId={owner.id} />
</WindowFrame>
