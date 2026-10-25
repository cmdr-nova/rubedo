<script lang="ts">
  import type { NodeProps } from '@xyflow/svelte';
  import type { SessionWindow } from '../board.svelte';
  import Chat from '../chat/Chat.svelte';
  import { place } from '../format';
  import { boards } from '../boards.svelte';
  import { busy } from '../live.svelte';
  import AgentsButton from '../AgentsButton.svelte';
  import ArtifactsButton from '../ArtifactsButton.svelte';
  import JobsButton from '../JobsButton.svelte';
  import LiveFace from '../LiveFace.svelte';
  import { sessions } from '../sessions.svelte';
  import WindowFrame from './WindowFrame.svelte';

  let { id, data, selected }: NodeProps<SessionWindow> = $props();
  const session = $derived(sessions.byId.get(data.sessionId));
  const working = $derived(busy(session));
  const rootId = $derived(session?.root_id ?? data.sessionId);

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
    <ArtifactsButton sessionId={data.sessionId} busy={working} onopen={(artifact) => boards.board?.openArtifact(artifact.id, data.sessionId, artifact.version, id)} />
    <AgentsButton
      sessionId={data.sessionId}
      {rootId}
      busy={working}
      onopen={(agent) => (sessions.adopt(agent), boards.board?.openSession(agent.id, id))}
      ontree={() => boards.board?.openAgents(rootId, id)}
    />
    <JobsButton sessionId={data.sessionId} onopen={(job) => boards.board?.openTerminal(data.sessionId, job, id)} />
    {#if working}<LiveFace {session} />{/if}
    {#if session}<span title={session.workspace}>{place(session.workspace)}</span>{/if}
  {/snippet}

  {#if session || !missing}
    <Chat sessionId={data.sessionId} {session} windowId={id} />
  {:else}
    <p class="gone">(・_・;) this session is no longer on the daemon</p>
  {/if}
</WindowFrame>

<style>
  .gone {
    margin: 20px;
    color: var(--muted);
  }
</style>
