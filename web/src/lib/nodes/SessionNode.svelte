<script lang="ts">
  import type { NodeProps } from '@xyflow/svelte';
  import type { SessionWindow } from '../board.svelte';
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
    {#if session}<ModelPicker {session} {usage} {entries} down />{/if}
    <ArtifactsButton sessionId={data.sessionId} busy={working} onopen={(artifact) => boards.board?.openArtifact(artifact.id, data.sessionId, artifact.version, id)} />
    <AgentsButton
      sessionId={data.sessionId}
      {rootId}
      busy={working}
      onopen={(agent) => (sessions.adopt(agent), boards.board?.openSession(agent.id, id))}
      ontree={() => boards.board?.openAgents(rootId, id)}
    />
    <JobsButton sessionId={data.sessionId} onopen={(job) => boards.board?.openTerminal(data.sessionId, job, id)} />
    {#if session}<span class="place" title={session.workspace}>{place(session.workspace)}</span>{/if}
  {/snippet}

  {#if session || !missing}
    <Chat sessionId={data.sessionId} {session} windowId={id} onusage={(next, items) => { usage = next; entries = items; }} />
  {:else}
    <p class="gone">(・_・;) this session is no longer on the daemon</p>
  {/if}
</WindowFrame>

<style>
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
