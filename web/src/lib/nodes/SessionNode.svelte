<script lang="ts">
  import { copyText } from '../api';
  import type { ChipKind, SessionWindow, WindowProps } from '../board.svelte';
  import Chat from '../chat/Chat.svelte';
  import type { Panel } from '../chat/panel';
  import ContextChip from '../chat/ContextChip.svelte';
  import ModelPicker from '../chat/ModelPicker.svelte';
  import { place } from '../format';
  import { windowBoard } from '../boards.svelte';
  import { busy } from '../live.svelte';
  import { prefs } from '../prefs.svelte';
  import { notifications } from '../notifications.svelte';
  import AgentsButton from '../AgentsButton.svelte';
  import ArtifactsButton from '../ArtifactsButton.svelte';
  import SkillsButton from '../SkillsButton.svelte';
  import JobsButton from '../JobsButton.svelte';
  import { sessions } from '../sessions.svelte';
  import { browserPresence } from '../browsers.svelte';
  import WindowFrame from './WindowFrame.svelte';

  let { id, data, selected }: WindowProps<SessionWindow> = $props();
  const session = $derived(sessions.byId.get(data.sessionId));
  const working = $derived(busy(session));
  const rootId = $derived(session?.root_id ?? data.sessionId);
  const reading = $derived(sessions.readings.get(data.sessionId));
  const getBoard = windowBoard();
  const board = $derived(getBoard());
  const docked = (chip: ChipKind) => !board?.hasChip(id, chip);
  // compact composer moves model and context up, unless bars are compact too, then the composer rests
  const raised = $derived(prefs.compactComposer && !prefs.compactBars);
  const rests = $derived(prefs.compactComposer && prefs.compactBars);

  $effect(() => {
    const sid = data.sessionId;
    return () => sessions.clearReading(sid);
  });
  // The browser button shows only while the agent has a browser to watch.
  $effect(() => browserPresence.watch());

  /**
   * What the chat asks to open beside it, on the board: each is a window of
   * its own, tied to this one by `parent`. The chat takes its own path only
   * when nothing here answers, which is on the phone.
   */
  function opened(panel: Panel) {
    switch (panel.kind) {
      case 'artifact':
        return board?.openArtifact(panel.id, data.sessionId, panel.version, id);
      case 'display':
        return board?.openDisplay(
          data.sessionId,
          panel.entryId,
          panel.index,
          panel.title,
          panel.detail,
          id,
        );
      case 'review':
        return board?.openReview(
          data.sessionId,
          panel.turnId,
          panel.from,
          id,
          panel.jump?.path,
        );
      case 'job':
        return board?.openTerminal(data.sessionId, panel.job, id);
      case 'command':
        return board?.openShellCommand(data.sessionId, panel.commandId, id);
      case 'terminal':
        return board?.openPty({
          cwd: session?.workspace,
          sessionId: data.sessionId,
          parent: id,
        });
      case 'browser':
        return board?.openBrowser(data.sessionId, id);
    }
  }

  // An agent's window is not in the list of sessions a person started, so its
  // record is read when the board opens it again.
  let missing = $state(false);
  $effect(() => {
    if (session) missing = false;
    else if (sessions.loaded)
      sessions.ensure(data.sessionId).then((found) => (missing = !found));
  });
</script>

{#snippet chips(under: boolean)}
  {#if under !== raised && !rests}{@render context(under)}{/if}
  {#if under !== raised && session && docked('model')}
    <span class="chip-slot nodrag" data-chip="model">
      <ModelPicker {session} down={!under} />
    </span>
  {/if}
  {#if under === prefs.compactBars && docked('artifacts')}
    <span class="chip-slot nodrag" data-chip="artifacts">
      <ArtifactsButton
        sessionId={data.sessionId}
        busy={working}
        up={under}
        onopen={(artifact) =>
          board?.openArtifact(
            artifact.id,
            data.sessionId,
            artifact.version,
            id,
          )}
      />
    </span>
  {/if}
  {#if under === prefs.compactBars && docked('skills')}
    <span class="chip-slot nodrag" data-chip="skills">
      <SkillsButton sessionId={data.sessionId} busy={working} up={under} />
    </span>
  {/if}
  {#if under === prefs.compactBars && docked('agents')}
    <span class="chip-slot nodrag" data-chip="agents">
      <AgentsButton
        sessionId={data.sessionId}
        {rootId}
        busy={working}
        up={under}
        onopen={(agent) => (
          sessions.adopt(agent),
          board?.openSession(agent.id, id)
        )}
        ontree={() => board?.openAgents(rootId, id)}
      />
    </span>
  {/if}
  {#if under === prefs.compactBars && session && browserPresence.has(data.sessionId)}
    <button
      class="terminal nodrag"
      class:flat={under}
      aria-label="open the agent's browser"
      title="open the agent's browser"
      onclick={() => board?.openBrowser(data.sessionId, id)}
    >
      <svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true"
        ><circle
          cx="8"
          cy="8"
          r="6"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
        /><circle
          cx="8"
          cy="8"
          r="2.4"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
        /><path
          d="M8 5.6h5.4M10.08 9.2 7.4 13.9M5.92 9.2 3.2 4.55"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
          stroke-linecap="round"
        /></svg
      >
    </button>
  {/if}
  {#if under === prefs.compactBars && docked('jobs')}
    <span class="chip-slot nodrag" data-chip="jobs">
      <JobsButton
        sessionId={data.sessionId}
        up={under}
        onopen={(job) => board?.openTerminal(data.sessionId, job, id)}
      />
    </span>
  {/if}
  {#if under === prefs.compactBars && session}
    <button
      class="terminal nodrag"
      class:flat={under}
      aria-label="Open a terminal in {place(session.workspace)}"
      title="Open a terminal in {session.workspace}"
      onclick={() =>
        board?.openPty({
          cwd: session.workspace,
          sessionId: data.sessionId,
          parent: id,
        })}
    >
      <svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true"
        ><path
          d="M3 4.5l3.5 3.5L3 11.5M8 12h5"
          fill="none"
          stroke="currentColor"
          stroke-width="1.5"
          stroke-linecap="round"
          stroke-linejoin="round"
        /></svg
      >
    </button>
  {/if}
{/snippet}
{#snippet context(under: boolean)}
  {#if session && docked('context')}
    <span class="chip-slot nodrag" data-chip="context">
      <ContextChip
        {session}
        usage={reading?.usage ?? null}
        entries={reading?.entries ?? []}
        down={!under}
      />
    </span>
  {/if}
{/snippet}
{#snippet bar()}{@render chips(false)}{/snippet}
{#snippet menu()}
  <button
    class="item"
    role="menuitem"
    onclick={() => board?.openExtensions(data.sessionId, id)}>extensions</button
  >
  <button class="item" role="menuitem" onclick={() => copyText(data.sessionId)}
    >copy session id</button
  >
{/snippet}
{#snippet below()}{@render chips(true)}{/snippet}
{#snippet resting()}{@render context(true)}{/snippet}

<WindowFrame
  {id}
  selected={!!selected}
  unread={notifications.unread.has(data.sessionId)}
  attention={notifications.flashing.has(data.sessionId)}
  title={session?.name || 'untitled session'}
  place={session ? place(session.workspace) : undefined}
  {menu}
  meta={prefs.compactBars ? undefined : bar}
>
  {#if session || !missing}
    <Chat
      sessionId={data.sessionId}
      {session}
      windowId={id}
      chips={raised ? undefined : below}
      glance={rests ? resting : undefined}
      {rests}
      onusage={(next, items) =>
        sessions.recordReading(data.sessionId, next, items)}
      onopen={opened}
    />
  {:else}
    <p class="gone">
      <span aria-hidden="true">(・_・;)</span> this session is no longer on the daemon
    </p>
  {/if}
</WindowFrame>

<style>
  .chip-slot {
    display: contents;
  }

  /* As the menu icons beside it (MenuButton's .icon); the browser button
     shares the look. */
  .terminal {
    display: inline-flex;
    flex: none;
    align-items: center;
    height: 26px;
    padding: 0 7px;
    color: var(--muted);
    background: var(--well);
    border: 0;
    border-radius: 8px;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      color 120ms ease;
  }
  .terminal:hover {
    color: var(--text);
    background: var(--field);
  }
  .terminal.flat {
    height: 28px;
    background: none;
  }
  .terminal.flat:hover {
    background: var(--hover);
  }
  .gone {
    margin: 20px;
    color: var(--muted);
  }
</style>
