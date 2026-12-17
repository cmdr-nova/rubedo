<script lang="ts">
  import { untrack } from 'svelte';
  import { SvelteMap } from 'svelte/reactivity';
  import {
    getSession,
    signOutEditorServer,
    startEditorServerSignIn,
    type EditorServer,
    type LoginProvider,
  } from './api';
  import {
    availabilityLine,
    needsSignIn,
    place,
    signInLine,
    signInOffered,
    SignIns,
  } from './runtime/editor-servers';
  import { homePath } from './ui/format';
  import MenuButton from './MenuButton.svelte';
  import { SignInFlow } from './settings/sign-in-flow.svelte';

  // The MCP servers an ACP session's editor supplied: a server icon, counting
  // those that need a sign-in, that lists each with its origin (never its
  // URL), why the daemon cannot use it, and where its sign-in stands and for
  // which workspace, and signs in to or out of one that offers it. Read again
  // when the session's work stops and when the list opens. Nothing shows for
  // a session the editor gave no server; another session starts clean.
  let {
    sessionId,
    acp,
    busy = false,
    up = false,
  }: {
    sessionId: string;
    acp: boolean;
    busy?: boolean;
    up?: boolean;
  } = $props();
  let servers = $state.raw<EditorServer[] | null>(null);
  let failure = $state('');
  let notice = $state('');
  let trouble = $state('');
  let listed = $state(false);
  let reads = $state(0);
  let reading = $state(false);
  const signIns = new SignIns<SignInFlow>(new SvelteMap());
  const needing = $derived((servers ?? []).filter(needsSignIn).length);

  function leave() {
    servers = null;
    failure = notice = trouble = '';
    reading = listed = false;
  }

  $effect(() => {
    const id = sessionId;
    const editor = acp;
    if (untrack(() => signIns.enter(id, editor))) untrack(leave);
    if (!editor) return;
    void busy;
    void listed;
    void reads;
    const read = new AbortController();
    reading = true;
    getSession(id, read.signal)
      .then(
        (found) => {
          if (read.signal.aborted) return;
          servers = found.acp?.mcp_servers ?? [];
          signIns.refresh(servers);
          failure = '';
        },
        (error) => {
          if (!read.signal.aborted)
            failure = error instanceof Error ? error.message : String(error);
        },
      )
      .finally(() => {
        if (!read.signal.aborted) reading = false;
      });
    return () => read.abort();
  });

  // A sign-in left running when the session leaves the view closes the
  // daemon's callback listener.
  $effect(() => () => signIns.stopAll());

  const provider = (server: EditorServer): LoginProvider => ({
    id: `mcp-editor:${server.origin ?? ''}`,
    label: server.name,
    detail: 'MCP server from the editor',
    kind: 'service',
    flows: ['browser'],
    fields: [],
    terms: null,
  });

  function signIn(server: EditorServer) {
    notice = trouble = '';
    const flow = new SignInFlow(
      () => provider(server),
      () => {
        signIns.finish(server);
        notice = `Signed in to ${server.name}. Its tools join the session after its next turn.`;
        reads++;
      },
      () => startEditorServerSignIn(sessionId, server.name),
    );
    signIns.begin(server, flow);
    void flow.start();
  }

  function cancel(server: EditorServer) {
    signIns.get(server)?.stop();
    signIns.finish(server);
  }

  async function signOut(server: EditorServer, workspace: string) {
    const asked = sessionId;
    notice = trouble = '';
    try {
      await signOutEditorServer(asked, server.name);
      if (asked !== sessionId) return;
      notice = `Signed out of ${server.name} for ${homePath(workspace)}.`;
    } catch (error) {
      if (asked !== sessionId) return;
      trouble = `Could not sign out of ${server.name}: ${error instanceof Error ? error.message : String(error)}`;
    }
    reads++;
  }
</script>

{#if acp && (servers?.length || failure)}
  <MenuButton
    label="MCP servers from the editor"
    count={needing}
    live={needing > 0}
    {up}
    grow
    bind:open={listed}
  >
    {#snippet icon()}
      <svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true">
        <rect
          x="2.5"
          y="2.5"
          width="11"
          height="4.5"
          rx="1.2"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
        />
        <rect
          x="2.5"
          y="9"
          width="11"
          height="4.5"
          rx="1.2"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
        />
        <circle cx="5" cy="4.75" r=".8" fill="currentColor" />
        <circle cx="5" cy="11.25" r=".8" fill="currentColor" />
      </svg>
    {/snippet}
    <li class="state heading" aria-live="polite">
      {reading ? 'from the editor · reading…' : 'from the editor'}
    </li>
    {#if failure}
      <li class="state bad" role="alert">
        <span>Could not read the editor's servers: {failure}</span>
        <div class="act">
          <button type="button" onclick={() => reads++}>try again</button>
        </div>
      </li>
    {/if}
    {#if notice}<li class="state good" role="status">{notice}</li>{/if}
    {#if trouble}<li class="state bad" role="alert">{trouble}</li>{/if}
    {#each servers ?? [] as server (server.name)}
      {@const flow = signIns.get(server)}
      {@const unusable = availabilityLine(server)}
      <li class="server">
        <span class="name">{server.name}</span>
        <span class="kind">{server.kind}</span>
        <span
          class="origin"
          class:local={server.kind === 'stdio'}
          title={place(server)}
        >
          {place(server)}
        </span>
        {#if unusable}<span class="line bad">{unusable}</span>{/if}
        <span class="line" class:warn={needsSignIn(server)}>
          {signInLine(server)}
        </span>
        {#if flow}
          <span class="line" class:bad={!!flow.problem} role="status">
            {flow.problem || flow.progress || flow.instructions}
          </span>
          <div class="act">
            {#if flow.problem}
              <button type="button" onclick={() => signIn(server)}>
                try again
              </button>
            {:else if flow.url}
              <a href={flow.url} target="_blank" rel="noopener noreferrer">
                open the sign-in page
              </a>
            {/if}
            <button type="button" onclick={() => cancel(server)}>
              cancel
            </button>
          </div>
        {:else if signInOffered(server)}
          {@const auth = server.auth}
          <div class="act">
            <button
              type="button"
              class:primary={needsSignIn(server)}
              onclick={() => signIn(server)}
            >
              {auth?.state === 'signed_in' ? 'sign in again' : 'sign in'}
            </button>
            {#if auth?.stored}
              <button
                type="button"
                onclick={() => signOut(server, auth.workspace)}
              >
                sign out
              </button>
            {/if}
          </div>
        {/if}
      </li>
    {/each}
  </MenuButton>
{/if}

<style>
  .server {
    display: grid;
    grid-template-columns: minmax(0, 1fr) auto;
    gap: 2px 10px;
    padding: 7px 10px;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .server + .server {
    border-top: 1px solid var(--well);
  }
  .name {
    overflow: hidden;
    font-weight: 600;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .kind {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .origin {
    grid-column: 1 / -1;
    overflow: hidden;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .origin.local {
    font-family: inherit;
  }
  .heading {
    padding-bottom: 2px;
  }
  .line {
    grid-column: 1 / -1;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    overflow-wrap: anywhere;
  }
  .state {
    display: grid;
    gap: 6px;
    padding: 7px 10px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .warn {
    color: var(--accent);
  }
  .bad {
    color: var(--danger);
  }
  .good {
    color: color-mix(in oklab, var(--added) 75%, var(--text));
  }
  .act {
    grid-column: 1 / -1;
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
    margin-top: 4px;
  }
  .act button,
  .act a {
    padding: 4px 10px;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    text-decoration: none;
    background: var(--well);
    border: 0;
    border-radius: 8px;
    cursor: pointer;
  }
  .act :is(button, a):hover {
    background: var(--field);
  }
  .act button.primary {
    color: var(--surface);
    background: var(--accent);
  }
</style>
