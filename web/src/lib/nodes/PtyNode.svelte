<script lang="ts">
  import type { PtyWindow, WindowProps } from '../board/board.svelte';
  import type { TerminalReady } from '../runtime/terminals.svelte';
  import { place } from '../ui/format';
  import { shells, windowTitle } from '../tiles/title';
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
      class="status-badge"
      class:running
      class:exited={!running}
      title={running ? `${shell} running` : `exited with code ${exitCode ?? 0}`}
    >
      <span class="dot"></span>
      <span class="label">{running ? shell : `exit ${exitCode ?? 0}`}</span>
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
  .place {
    display: inline-flex;
    flex: 0 1 auto;
    min-width: 40px;
    max-width: 160px;
    align-items: center;
    height: 22px;
    padding: 0 8px;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    line-height: 1;
    background: var(--well);
    border-radius: 6px;
  }

  .place-text {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }

  .status-badge {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    height: 22px;
    padding: 0 7px;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    color: var(--muted);
    background: var(--well);
    border-radius: 6px;
  }

  .status-badge .dot {
    width: 6px;
    height: 6px;
    border-radius: 50%;
    background: var(--muted);
  }

  .status-badge.running .dot {
    background: var(--added);
    box-shadow: 0 0 5px color-mix(in oklab, var(--added) 70%, transparent);
  }

  .status-badge.exited {
    color: var(--danger);
  }

  .status-badge.exited .dot {
    background: var(--danger);
  }
</style>
