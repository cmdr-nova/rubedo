<script lang="ts">
  import type { PtyWindow, WindowProps } from '../board/board.svelte';
  import type { TerminalReady } from '../runtime/terminals.svelte';
  import { place } from '../ui/format';
  import { shells, windowTitle } from '../tiles/title';
  import Badge from '../ui/parts/Badge.svelte';
  import PtyView from '../views/PtyView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  let { id, data, selected }: WindowProps<PtyWindow> = $props();

  let ready = $state<TerminalReady | null>(null);
  let exitCode = $state<number | null>(null);
  let view = $state<PtyView>();

  const cwd = $derived(ready?.cwd ?? data.cwd ?? '');
  const shell = $derived(ready?.shell ?? 'sh');
  const running = $derived(ready ? ready.state === 'running' : true);
  const title = $derived(windowTitle({ type: 'pty', data }));
</script>

<WindowFrame {id} selected={!!selected} {title}>
  {#snippet meta()}
    {#if cwd}
      <span class="place" title={cwd}>
        <span class="place-text">{place(cwd)}</span>
      </span>
    {/if}
    <span
      class="status"
      title={running ? `${shell} running` : `exited with code ${exitCode ?? 0}`}
    >
      <Badge tone={running ? 'success' : 'danger'} dot>
        {running ? shell : `exit ${exitCode ?? 0}`}
      </Badge>
    </span>
  {/snippet}

  <PtyView
    bind:this={view}
    terminalId={data.terminalId}
    cwd={data.cwd}
    sessionId={data.sessionId}
    windowId={id}
    onready={(found) => {
      ready = found;
      if (data.terminalId)
        shells.set(data.terminalId, { cwd: found.cwd, shell: found.shell });
    }}
    onexit={(code) => (exitCode = code)}
  />
</WindowFrame>

<style>
  /* Where the shell runs, drawn as a neutral badge that gives way to the title. */
  .place {
    display: inline-flex;
    flex: 0 1 auto;
    align-items: center;
    min-width: 40px;
    max-width: 160px;
    height: var(--h-xs);
    padding: 0 7px;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
    background: var(--field);
    border-radius: var(--r-full);
  }

  .place-text {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }

  .status {
    display: inline-flex;
    flex: none;
  }
</style>
