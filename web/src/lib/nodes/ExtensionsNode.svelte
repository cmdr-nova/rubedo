<script lang="ts">
  import type { ExtensionsWindow, WindowProps } from '../board/board.svelte';
  import { sessions } from '../sessions/sessions.svelte';
  import ExtensionsView from '../views/ExtensionsView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  let { id, data, selected }: WindowProps<ExtensionsWindow> = $props();
  const session = $derived(sessions.byId.get(data.sessionId));
</script>

<WindowFrame
  {id}
  selected={!!selected}
  title="extensions · {session?.name || 'untitled session'}"
>
  <ExtensionsView sessionId={data.sessionId} />
</WindowFrame>
