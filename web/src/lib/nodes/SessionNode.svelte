<script lang="ts">
  import type { NodeProps } from '@xyflow/svelte';
  import type { ChipKind, SessionWindow } from '../board.svelte';
  import Chat from '../chat/Chat.svelte';
  import ModelPicker from '../chat/ModelPicker.svelte';
  import { place } from '../format';
  import { boards } from '../boards.svelte';
  import { busy } from '../live.svelte';
  import AgentsButton from '../AgentsButton.svelte';
  import ArtifactsButton from '../ArtifactsButton.svelte';
  import JobsButton from '../JobsButton.svelte';
  import { sessions } from '../sessions.svelte';
  import type { HistoryEntry, Usage } from '../context';
  import WindowFrame from './WindowFrame.svelte';

  let { id, data, selected }: NodeProps<SessionWindow> = $props();
  const session = $derived(sessions.byId.get(data.sessionId));
  const working = $derived(busy(session));
  const rootId = $derived(session?.root_id ?? data.sessionId);
  let usage = $state<Usage | null>(null);
  let entries = $state<HistoryEntry[]>([]);

  const hasModelChip = $derived(boards.board?.hasChip(id, 'model') ?? false);
  const hasArtifactsChip = $derived(boards.board?.hasChip(id, 'artifacts') ?? false);
  const hasAgentsChip = $derived(boards.board?.hasChip(id, 'agents') ?? false);
  const hasJobsChip = $derived(boards.board?.hasChip(id, 'jobs') ?? false);

  // Dragging a chip >10px out of the title bar tears it off into a tethered
  // window on the canvas; a plain click still opens its normal menu.
  function grabChip(chip: ChipKind, event: PointerEvent) {
    if (event.button !== 0 || event.altKey) return;
    const target = event.target as HTMLElement | null;
    if (!target || target.closest('.pane, .list, .tip')) return;
    const wrap = event.currentTarget as HTMLElement;
    const btn = wrap.querySelector<HTMLElement>('button');
    if (!btn) return;
    const pointer = event.pointerId;
    const startX = event.clientX;
    const startY = event.clientY;
    let torn = false;
    let ghost: HTMLElement | null = null;

    const move = (moved: PointerEvent) => {
      if (moved.pointerId !== pointer) return;
      if (!torn && Math.hypot(moved.clientX - startX, moved.clientY - startY) > 10) {
        torn = true;
        ghost = btn.cloneNode(true) as HTMLElement;
        ghost.classList.add('chip-drag-ghost');
        document.body.appendChild(ghost);
      }
      if (torn && ghost) {
        ghost.style.left = `${moved.clientX}px`;
        ghost.style.top = `${moved.clientY}px`;
      }
    };

    const cleanup = () => {
      document.removeEventListener('pointermove', move, true);
      document.removeEventListener('pointerup', up, true);
      document.removeEventListener('pointercancel', cancel, true);
      ghost?.remove();
      ghost = null;
    };

    const up = (ended: PointerEvent) => {
      if (ended.pointerId !== pointer) return;
      cleanup();
      if (!torn) return;
      const swallow = (click: MouseEvent) => {
        click.preventDefault();
        click.stopPropagation();
      };
      window.addEventListener('click', swallow, true);
      setTimeout(() => window.removeEventListener('click', swallow, true), 0);
      boards.board?.undockChip(data.sessionId, chip, id, { x: ended.clientX, y: ended.clientY });
    };

    const cancel = (cancelled: PointerEvent) => {
      if (cancelled.pointerId !== pointer) return;
      cleanup();
    };

    document.addEventListener('pointermove', move, true);
    document.addEventListener('pointerup', up, true);
    document.addEventListener('pointercancel', cancel, true);
  }

  // An agent's window is not in the list of sessions a person started, so its
  // record is read when the board opens it again.
  let missing = $state(false);
  $effect(() => {
    if (session) missing = false;
    else if (sessions.loaded) sessions.ensure(data.sessionId).then((found) => (missing = !found));
  });
</script>

<WindowFrame {id} selected={!!selected} title={session?.name || 'untitled session'}>
  {#snippet meta()}
    {#if session && !hasModelChip}
      <span class="chip-slot nodrag" role="presentation" onpointerdown={(e) => grabChip('model', e)}>
        <ModelPicker {session} {usage} {entries} down />
      </span>
    {/if}
    {#if !hasArtifactsChip}
      <span class="chip-slot nodrag" role="presentation" onpointerdown={(e) => grabChip('artifacts', e)}>
        <ArtifactsButton sessionId={data.sessionId} busy={working} onopen={(artifact) => boards.board?.openArtifact(artifact.id, data.sessionId, artifact.version, id)} />
      </span>
    {/if}
    {#if !hasAgentsChip}
      <span class="chip-slot nodrag" role="presentation" onpointerdown={(e) => grabChip('agents', e)}>
        <AgentsButton
          sessionId={data.sessionId}
          {rootId}
          busy={working}
          onopen={(agent) => (sessions.adopt(agent), boards.board?.openSession(agent.id, id))}
          ontree={() => boards.board?.openAgents(rootId, id)}
        />
      </span>
    {/if}
    {#if !hasJobsChip}
      <span class="chip-slot nodrag" role="presentation" onpointerdown={(e) => grabChip('jobs', e)}>
        <JobsButton sessionId={data.sessionId} onopen={(job) => boards.board?.openTerminal(data.sessionId, job, id)} />
      </span>
    {/if}
    {#if session}<span class="place" title={session.workspace}>{place(session.workspace)}</span>{/if}
  {/snippet}

  {#if session || !missing}
    <Chat
      sessionId={data.sessionId}
      {session}
      windowId={id}
      onusage={(next, items) => {
        usage = next;
        entries = items;
        sessions.recordReading(data.sessionId, next, items);
      }}
    />
  {:else}
    <p class="gone">(・_・;) this session is no longer on the daemon</p>
  {/if}
</WindowFrame>

<style>
  .chip-slot {
    display: contents;
  }
  :global(.chip-drag-ghost) {
    position: fixed;
    z-index: 100;
    display: inline-flex;
    align-items: center;
    gap: 5px;
    height: 26px;
    padding: 0 9px;
    color: var(--text);
    font-family: var(--sans);
    font-size: calc(11.5px * var(--ui-scale));
    line-height: 1;
    white-space: nowrap;
    pointer-events: none;
    background: var(--field);
    border: 0;
    border-radius: 8px;
    box-shadow: var(--shadow-raised);
    transform: translate(-50%, -50%) scale(1.04);
  }
  .place {
    display: inline-flex;
    align-items: center;
    height: 26px;
    padding: 0 9px;
    color: var(--muted);
    font-size: calc(11.5px * var(--ui-scale));
    line-height: 1;
    white-space: nowrap;
    background: var(--well);
    border-radius: 8px;
  }
  .gone {
    margin: 20px;
    color: var(--muted);
  }
</style>
