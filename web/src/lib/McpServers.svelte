<script lang="ts">
  import {
    cancelLogin,
    mcpServers,
    readLogin,
    signInToMcp,
    signOutOfMcp,
    type McpAuth,
    type McpServer,
  } from './api';
  import { safeHref } from './markdown';

  // The HTTP MCP servers that sign in with OAuth, with where each sign-in
  // stands and the action it needs. A sign-in opens the authorization page
  // in a new tab; the daemon's loopback callback finishes it, and this
  // section polls until it has.
  let servers = $state<McpServer[] | null>(null);
  let failure = $state('');
  let signing = $state<{
    server: string;
    id: string;
    url: string | null;
    progress: string;
  } | null>(null);

  const shown = $derived(
    (servers ?? []).filter(
      (server) => server.transport === 'http' && server.auth.state !== 'none',
    ),
  );

  async function load() {
    try {
      servers = await mcpServers();
    } catch (error) {
      failure = `could not read MCP servers: ${(error as Error).message}`;
      servers = [];
    }
  }
  $effect(() => {
    load();
  });

  function describe(auth: McpAuth): string {
    switch (auth.state) {
      case 'signed_in': {
        const who = auth.account ? `signed in as ${auth.account}` : 'signed in';
        const until = auth.expires_at
          ? ` · token renews ${new Date(auth.expires_at).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}`
          : '';
        return who + until;
      }
      case 'signed_out':
        return 'sign in to use its tools again';
      default:
        return auth.reason ? `needs sign-in · ${auth.reason}` : 'needs sign-in';
    }
  }

  async function signIn(server: string) {
    failure = '';
    signing = { server, id: '', url: null, progress: 'starting the sign-in' };
    try {
      const login = await signInToMcp(server);
      // The authorization page comes from the server's own metadata: only a web address opens.
      const url = login.url ? safeHref(login.url) : null;
      signing = {
        server,
        id: login.id,
        url,
        progress: 'waiting for the browser',
      };
      if (url) window.open(url, '_blank', 'noopener');
      await follow(login.id);
    } catch (error) {
      failure = (error as Error).message;
      signing = null;
    }
  }

  async function follow(id: string) {
    while (signing?.id === id) {
      await new Promise((done) => setTimeout(done, 1000));
      const login = await readLogin(id);
      if (signing?.id !== id) return;
      if (login.state === 'complete') {
        signing = null;
        await load();
        return;
      }
      if (login.state !== 'waiting' && login.state !== 'exchanging') {
        failure = `sign-in ${login.state}${login.failure ? `: ${login.failure.detail}` : ''}`;
        signing = null;
        return;
      }
      signing = { ...signing, progress: login.progress || signing.progress };
    }
  }

  async function cancel() {
    const id = signing?.id;
    signing = null;
    if (id) await cancelLogin(id).catch(() => {});
  }

  async function signOut(server: string) {
    failure = '';
    try {
      await signOutOfMcp(server);
      await load();
    } catch (error) {
      failure = (error as Error).message;
    }
  }
</script>

{#if servers === null}
  <p class="note">reading MCP servers…</p>
{:else if shown.length === 0 && !failure}
  <p class="note">
    no MCP server asks for a sign-in. one that answers with a sign-in request
    shows here.
  </p>
{:else}
  <ul class="servers">
    {#each shown as server (server.name)}
      {@const active = signing?.server === server.name}
      <li>
        <div class="row">
          <span class="name">{server.name}</span>
          <span
            class="state"
            data-state={active ? 'signing' : server.auth.state}
            >{active
              ? 'signing in'
              : server.auth.state.replaceAll('_', ' ')}</span
          >
        </div>
        <p class="note url">{server.url}</p>
        {#if active && signing}
          <p class="note" role="status">{signing.progress}</p>
          <div class="actions">
            {#if signing.url}<a
                class="button"
                href={signing.url}
                target="_blank"
                rel="noopener noreferrer">open sign-in page</a
              >{/if}
            <button onclick={cancel}>cancel</button>
          </div>
        {:else}
          <p class="note">{describe(server.auth)}</p>
          {#if server.auth.step_up}<p class="note">
              needs wider access: {server.auth.step_up}
            </p>{/if}
          <div class="actions">
            <button
              onclick={() => signIn(server.name)}
              disabled={signing !== null}
            >
              {server.auth.state === 'signed_in'
                ? server.auth.step_up
                  ? 'grant access'
                  : 'sign in again'
                : 'sign in'}
            </button>
            {#if server.auth.state === 'signed_in'}<button
                onclick={() => signOut(server.name)}
                disabled={signing !== null}>sign out</button
              >{/if}
          </div>
        {/if}
      </li>
    {/each}
  </ul>
{/if}
{#if failure}<p class="note failure" role="alert">{failure}</p>{/if}

<style>
  /* Settings' own note, button and action styles, which do not reach a child component. */
  .note {
    display: block;
    margin: 6px 0 0;
    color: var(--muted);
    font-size: calc(12px * var(--ui-scale));
    line-height: 1.4;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
    margin-top: 10px;
  }
  button,
  .button {
    display: inline-flex;
    align-items: center;
    height: 28px;
    padding: 0 10px;
    color: var(--text);
    font: inherit;
    font-size: calc(12.5px * var(--ui-scale));
    text-decoration: none;
    background: var(--field);
    border: 0;
    border-radius: 10px;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      transform 100ms ease-out;
  }
  button:hover:not(:disabled),
  .button:hover {
    background: var(--selected);
  }
  button:active:not(:disabled) {
    transform: scale(0.97);
  }
  button:disabled {
    color: var(--faint);
    cursor: default;
  }
  .servers {
    list-style: none;
    margin: 0;
    padding: 0;
    display: grid;
    gap: 12px;
  }
  .row {
    display: flex;
    align-items: baseline;
    justify-content: space-between;
    gap: 8px;
  }
  .name {
    font-size: calc(13px * var(--ui-scale));
    font-weight: 560;
  }
  .state {
    color: var(--muted);
    font-size: calc(12px * var(--ui-scale));
  }
  .state[data-state='signed_in'] {
    color: var(--added);
  }
  .state[data-state='needs_sign_in'] {
    color: var(--danger);
  }
  .url {
    overflow-wrap: anywhere;
  }
  .failure {
    color: var(--danger);
  }
</style>
