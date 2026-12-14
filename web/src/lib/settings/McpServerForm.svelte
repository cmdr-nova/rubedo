<script lang="ts">
  import { untrack } from 'svelte';
  import { ADDING, mcp } from './mcp.svelte';
  import {
    draftFor,
    nameFromCommand,
    nameFromSocket,
    nameFromUrl,
    problems,
    splitCommand,
    type Draft,
    type SourceRow,
  } from './mcp';
  import type { McpServer } from './mcp';

  // Add or edit one MCP server. The daemon probes a validated save, which
  // can take up to the startup timeout, so the button says so while it runs;
  // a failed probe keeps the form and offers saving without the check.
  let {
    mode,
    server,
    onclose,
  }: {
    mode: 'add' | 'edit';
    server?: McpServer;
    onclose: () => void;
  } = $props();

  // The form is mounted per open: mode and server are its birth certificate,
  // and later prop changes come as a fresh mount.
  let draft = $state<Draft>(untrack(() => draftFor(server)));
  let touchedName = $state(untrack(() => mode === 'edit'));

  // What the form opened with: unsaved typing is anything that differs.
  const initial = JSON.stringify(draft);
  let tried = $state(false);
  let address = $state<HTMLInputElement | null>(null);

  const owner = $derived(mode === 'add' ? ADDING : (server?.name ?? ''));
  const others = $derived(
    (mcp.servers ?? []).map((s) => s.name).filter((n) => n !== server?.name),
  );
  const issues = $derived(problems(draft, others, server));
  const valid = $derived(Object.keys(issues).length === 0);
  const saving = $derived(mcp.isBusy(owner));
  const problem = $derived(mcp.problem?.owner === owner ? mcp.problem : null);
  // A header named Authorization (public or secret) switches OAuth off on
  // the daemon, whatever the radio says; this follows the rows as typed.
  const authHeader = $derived(
    draft.transport === 'http' &&
      draft.headers.some(
        (row) => row.name.trim().toLowerCase() === 'authorization',
      ),
  );

  // An empty add form is not wrong yet: a field's problem shows once it has
  // something in it, or after a save was tried. An edit shows them at once.
  function shown(key: keyof Draft): string | undefined {
    const issue = issues[key];
    if (!issue || tried || mode === 'edit') return issue;
    const value = draft[key];
    if (typeof value === 'string') return value.trim() ? issue : undefined;
    if (Array.isArray(value)) return undefined; // a fresh empty row is not a mistake yet
    return issue;
  }

  // Settings asks before closing over unsaved typing; the store carries it.
  $effect(() => {
    mcp.formDirty = JSON.stringify(draft) !== initial;
  });
  $effect(() => () => {
    mcp.formDirty = false;
  });

  $effect(() => {
    if (mode === 'add') address?.focus();
  });

  // The name fills itself from the address or command until the user types one.
  $effect(() => {
    if (touchedName || mode === 'edit') return;
    if (draft.transport === 'http') {
      draft.name = nameFromUrl(draft.url.trim());
      return;
    }
    if (draft.transport === 'socket') {
      draft.name = nameFromSocket(draft.socket);
      return;
    }
    try {
      draft.name = draft.command.trim()
        ? nameFromCommand(splitCommand(draft.command))
        : '';
    } catch {
      /* the command problem is reported on its own field */
    }
  });

  function addRow(list: SourceRow[]) {
    list.push({ name: '', value: '', kept: 'secret', stored: false });
  }

  // [replace] lets a stored secret be typed over; the daemon replaces it.
  function replaceStored(row: SourceRow) {
    row.stored = false;
  }

  function removeRow(list: SourceRow[], index: number) {
    list.splice(index, 1);
  }

  // A value typed under one "kept as" means something else under another (a
  // secret is not an env var name, and must not quietly become a plain one).
  function rekept(row: SourceRow) {
    row.value = '';
    // a stored secret turned public is no longer stored; its secret goes
    row.stored = false;
  }

  async function submit(validate = true) {
    if (saving) return;
    if (!valid) {
      tried = true;
      return;
    }
    const done =
      mode === 'add'
        ? await mcp.add(draft, validate)
        : server
          ? await mcp.save(draft, server, validate)
          : false;
    if (done) {
      mcp.formDirty = false;
      onclose();
    }
  }

  // Stable ids for label/hint/error wiring; two forms can be open in a page life.
  const uid = `mcpf-${Math.random().toString(36).slice(2, 8)}`;
  const at = (key: string) => `${uid}-${key}`;

  function close() {
    if (mcp.problem?.owner === owner) mcp.dismiss();
    onclose();
  }
</script>

{#snippet issue(key: keyof Draft)}
  {#if shown(key)}<span class="error" id={at(`${key}-error`)}>
      {shown(key)}
    </span>{/if}
{/snippet}

{#snippet sourceRows(rows: SourceRow[], kind: 'header' | 'variable')}
  {#if rows.length}
    <div
      class="table"
      role="group"
      aria-label={kind === 'header' ? 'headers' : 'environment variables'}
    >
      <div class="tr th" aria-hidden="true">
        <span>name</span><span>value</span><span>kept as</span><span></span>
      </div>
      {#each rows as row, index (index)}
        <div class="tr">
          <input
            bind:value={row.name}
            placeholder={kind === 'header' ? 'X-Api-Key' : 'API_TOKEN'}
            autocomplete="off"
            spellcheck="false"
            disabled={row.kept === 'secret' && row.stored}
            aria-label="{kind} name"
          />
          {#if row.kept === 'secret' && row.stored}
            <span class="stored">
              <span>stored</span>
              <button
                type="button"
                class="link"
                onclick={() => replaceStored(row)}
              >
                replace
              </button>
            </span>
          {:else if row.kept === 'secret'}
            <input
              type="password"
              bind:value={row.value}
              placeholder="secret value"
              autocomplete="new-password"
              aria-label="{kind} secret value"
            />
          {:else if row.kept === 'env'}
            <input
              class="mono"
              bind:value={row.value}
              placeholder="ENV_VAR_NAME"
              autocomplete="off"
              spellcheck="false"
              aria-label="{kind} value from environment variable"
            />
          {:else}
            <input
              bind:value={row.value}
              placeholder="value"
              autocomplete="off"
              aria-label="{kind} value"
            />
          {/if}
          <select
            bind:value={row.kept}
            onchange={() => rekept(row)}
            aria-label="{kind} kept as"
          >
            <option value="secret">secret</option>
            <option value="env">env var</option>
            <option value="plain">plain</option>
          </select>
          <button
            type="button"
            class="icon"
            aria-label="Remove {kind} {row.name || index + 1}"
            onclick={() =>
              removeRow(
                kind === 'header' ? draft.headers : draft.environment,
                index,
              )}
          >
            ✕
          </button>
        </div>
      {/each}
    </div>
  {/if}
{/snippet}

<form
  class="form"
  class:add={mode === 'add'}
  aria-label={mode === 'add' ? 'Add an MCP server' : `Edit ${server?.name}`}
  onsubmit={(event) => {
    event.preventDefault();
    void submit(true);
  }}
>
  {#if mode === 'add'}
    <header>
      <strong>new MCP server</strong>
      <span>Saving connects once first, to check it works.</span>
    </header>
  {/if}

  <div class="fields">
    {#if mode === 'add'}
      <div class="field">
        <span class="label" id={at('transport')}>connects by</span>
        <div class="control">
          <div
            class="segmented"
            role="radiogroup"
            aria-labelledby={at('transport')}
          >
            <label>
              <input
                type="radio"
                name="{uid}-transport"
                value="http"
                bind:group={draft.transport}
              />
              <span>http address</span>
            </label>
            <label>
              <input
                type="radio"
                name="{uid}-transport"
                value="stdio"
                bind:group={draft.transport}
              />
              <span>stdio command</span>
            </label>
            <label>
              <input
                type="radio"
                name="{uid}-transport"
                value="socket"
                bind:group={draft.transport}
              />
              <span>unix socket</span>
            </label>
          </div>
        </div>
      </div>
    {/if}

    {#if draft.transport === 'http'}
      <div class="field">
        <label class="label" for={at('url')}>address</label>
        <div class="control">
          <input
            id={at('url')}
            bind:this={address}
            bind:value={draft.url}
            placeholder="https://mcp.example.com/mcp"
            autocomplete="off"
            spellcheck="false"
            aria-invalid={!!shown('url')}
            aria-describedby={shown('url') ? at('url-error') : undefined}
          />
          {@render issue('url')}
        </div>
      </div>
    {:else if draft.transport === 'stdio'}
      <div class="field">
        <label class="label" for={at('command')}>command</label>
        <div class="control">
          <input
            id={at('command')}
            class="mono"
            bind:value={draft.command}
            placeholder="npx -y @modelcontextprotocol/server-filesystem /path"
            autocomplete="off"
            spellcheck="false"
            aria-invalid={!!shown('command')}
            aria-describedby="{at('command-hint')} {shown('command')
              ? at('command-error')
              : ''}"
          />
          <span class="hint" id={at('command-hint')}>
            Split like a shell, but no shell runs it. A bare name is looked up
            on the daemon's PATH.
          </span>
          {@render issue('command')}
        </div>
      </div>
      <div class="field">
        <label class="label" for={at('cwd')}>runs in <em>optional</em></label>
        <div class="control">
          <input
            id={at('cwd')}
            class="mono"
            bind:value={draft.cwd}
            placeholder="the session's workspace"
            autocomplete="off"
            spellcheck="false"
            aria-invalid={!!shown('cwd')}
          />
          {@render issue('cwd')}
        </div>
      </div>
    {:else}
      <div class="field">
        <label class="label" for={at('socket')}>socket path</label>
        <div class="control">
          <input
            id={at('socket')}
            class="mono"
            bind:value={draft.socket}
            placeholder="/tmp/mcp.sock"
            autocomplete="off"
            spellcheck="false"
            aria-invalid={!!shown('socket')}
            aria-describedby="{at('socket-hint')} {shown('socket')
              ? at('socket-error')
              : ''}"
          />
          <span class="hint" id={at('socket-hint')}>
            An absolute unix socket path, under 104 bytes.
          </span>
          {@render issue('socket')}
        </div>
      </div>
    {/if}

    {#if mode === 'add'}
      <div class="field">
        <label class="label" for={at('name')}>name</label>
        <div class="control">
          <input
            id={at('name')}
            bind:value={draft.name}
            oninput={() => (touchedName = true)}
            autocomplete="off"
            spellcheck="false"
            aria-invalid={!!shown('name')}
            aria-describedby={at('name-hint')}
          />
          <span class="hint" id={at('name-hint')}>
            Letters, digits, - and _. Filled in for you; can't be changed later.
          </span>
          {@render issue('name')}
        </div>
      </div>
    {/if}

    <div class="field">
      <span class="label" id={at('channel')}>channel</span>
      <div class="control">
        <label class="check">
          <input type="checkbox" bind:checked={draft.channel} />
          <span>let sessions listen to this server</span>
        </label>
        <span class="hint">
          For a server that pushes messages of its own. A session hears them
          once it subscribes.
        </span>
      </div>
    </div>

    {#if draft.transport === 'http'}
      <div class="field">
        <span class="label" id={at('signin')}>sign-in</span>
        <div class="control">
          <div
            class="segmented"
            role="radiogroup"
            aria-labelledby={at('signin')}
          >
            <label>
              <input
                type="radio"
                name="{uid}-signin"
                value="none"
                bind:group={draft.signIn}
              />
              <span>none</span>
            </label>
            <label>
              <input
                type="radio"
                name="{uid}-signin"
                value="oauth"
                bind:group={draft.signIn}
              />
              <span>OAuth</span>
            </label>
            <label>
              <input
                type="radio"
                name="{uid}-signin"
                value="bearer"
                bind:group={draft.signIn}
              />
              <span>bearer token</span>
            </label>
            <label>
              <input
                type="radio"
                name="{uid}-signin"
                value="bearer-env"
                bind:group={draft.signIn}
              />
              <span>token from env</span>
            </label>
          </div>
          {#if draft.signIn === 'none'}
            <span class="hint">
              albedo never signs in to this server. If it asks for
              authorization, it fails to connect.
            </span>
          {:else if draft.signIn === 'oauth'}
            <span class="hint">
              {authHeader
                ? 'This server sends its own Authorization header, so albedo will not sign in to it.'
                : 'Most hosted servers. albedo signs in through your browser when the server asks.'}
            </span>
          {:else if draft.signIn === 'bearer'}
            <input
              type="password"
              bind:value={draft.token}
              placeholder={draft.tokenStored
                ? 'stored — leave blank to keep it'
                : 'token'}
              autocomplete="new-password"
              aria-label="bearer token"
              aria-invalid={!!shown('token')}
            />
            {#if draft.tokenStored}
              <button
                class="link"
                type="button"
                onclick={() => {
                  draft.removeToken = true;
                  draft.tokenStored = false;
                }}
              >
                remove saved token
              </button>
            {:else if draft.removeToken}
              <span class="hint">
                The saved token is removed when you save.
              </span>
            {/if}
            {@render issue('token')}
          {:else}
            <input
              class="mono"
              bind:value={draft.envVariable}
              placeholder="API_TOKEN"
              autocomplete="off"
              spellcheck="false"
              aria-label="environment variable holding the token"
              aria-invalid={!!shown('envVariable')}
            />
            <span class="hint">
              Read on the daemon's machine when a session connects.
            </span>
            {@render issue('envVariable')}
          {/if}
        </div>
      </div>
    {/if}

    {#if draft.transport !== 'socket'}
      <div class="field">
        <span class="label">
          {draft.transport === 'http' ? 'headers' : 'environment'}
        </span>
        <div class="control">
          {#if draft.transport === 'http'}
            {@render sourceRows(draft.headers, 'header')}
            <button
              type="button"
              class="link"
              onclick={() => addRow(draft.headers)}
            >
              + add a header
            </button>
            {@render issue('headers')}
          {:else}
            {@render sourceRows(draft.environment, 'variable')}
            <button
              type="button"
              class="link"
              onclick={() => addRow(draft.environment)}
            >
              + add a variable
            </button>
            {@render issue('environment')}
          {/if}
        </div>
      </div>
    {/if}
  </div>

  <button
    type="button"
    class="disclosure"
    aria-expanded={draft.more}
    onclick={() => (draft.more = !draft.more)}
  >
    <svg viewBox="0 0 16 16" width="12" height="12" aria-hidden="true">
      <path
        d="m6 4 4 4-4 4"
        fill="none"
        stroke="currentColor"
        stroke-width="1.6"
        stroke-linecap="round"
        stroke-linejoin="round"
      />
    </svg>
    tools, timeouts{draft.transport === 'http' && draft.signIn === 'oauth'
      ? ', protocol version and sign-in client'
      : ''}
  </button>

  {#if draft.more}
    <div class="fields">
      <div class="field">
        <span class="label" id={at('tools')}>tools</span>
        <div class="control">
          <div
            class="segmented"
            role="radiogroup"
            aria-labelledby={at('tools')}
          >
            <label>
              <input
                type="radio"
                name="{uid}-tools"
                value="all"
                bind:group={draft.tools}
              />
              <span>all</span>
            </label>
            <label>
              <input
                type="radio"
                name="{uid}-tools"
                value="only"
                bind:group={draft.tools}
              />
              <span>only these</span>
            </label>
            <label>
              <input
                type="radio"
                name="{uid}-tools"
                value="except"
                bind:group={draft.tools}
              />
              <span>all except</span>
            </label>
          </div>
          {#if draft.tools !== 'all'}
            <input
              class="mono"
              bind:value={draft.toolList}
              placeholder="search, fetch"
              autocomplete="off"
              spellcheck="false"
              aria-label="tool names, comma-separated"
            />
            {@render issue('toolList')}
          {/if}
        </div>
      </div>
      <div class="field">
        <span class="label">timeouts</span>
        <div class="control">
          <div class="units">
            <label class="unit">
              <span>start</span>
              <input
                bind:value={draft.startupSeconds}
                placeholder="20"
                inputmode="numeric"
                autocomplete="off"
              />
              <span>s</span>
            </label>
            <label class="unit">
              <span>idle call</span>
              <input
                bind:value={draft.callSeconds}
                placeholder="60"
                inputmode="numeric"
                autocomplete="off"
              />
              <span>s</span>
            </label>
            <label class="unit">
              <span>longest call</span>
              <input
                bind:value={draft.maxCallSeconds}
                placeholder="3600"
                inputmode="numeric"
                autocomplete="off"
              />
              <span>s</span>
            </label>
          </div>
          {@render issue('startupSeconds')}
          {@render issue('callSeconds')}
          {@render issue('maxCallSeconds')}
        </div>
      </div>
      {#if draft.transport === 'http' && draft.signIn === 'oauth'}
        <div class="field">
          <span class="label" id={at('protocol')}>protocol version</span>
          <div class="control">
            <div
              class="segmented"
              role="radiogroup"
              aria-labelledby={at('protocol')}
            >
              <label>
                <input
                  type="radio"
                  name="{uid}-protocol"
                  value=""
                  bind:group={draft.protocolVersion}
                />
                <span>detect</span>
              </label>
              <label>
                <input
                  type="radio"
                  name="{uid}-protocol"
                  value="2025-03-26"
                  bind:group={draft.protocolVersion}
                />
                <span>2025-03-26</span>
              </label>
              <label>
                <input
                  type="radio"
                  name="{uid}-protocol"
                  value="2024-11-05"
                  bind:group={draft.protocolVersion}
                />
                <span>2024-11-05</span>
              </label>
            </div>
            <span class="hint">
              Only for a server older than MCP 2025-06-18 whose sign-in fails
              for want of resource metadata: albedo then signs in at the
              server's own address.
            </span>
          </div>
        </div>
        <div class="field">
          <span class="label">sign-in client <em>optional</em></span>
          <div class="control">
            {#if draft.clientStored === 'configured' && !draft.forgetClient}
              <span class="hint">
                A client id is saved{#if draft.clientIssuer}, for <code>
                    {draft.clientIssuer}
                  </code>{/if}.
                <button
                  class="link"
                  type="button"
                  onclick={() => (draft.forgetClient = true)}
                >
                  remove saved client ID
                </button>
              </span>
            {:else if draft.forgetClient}
              <span class="hint">
                The saved client id is forgotten when you save. <button
                  class="link"
                  type="button"
                  onclick={() => (draft.forgetClient = false)}
                >
                  undo
                </button>
              </span>
            {/if}
            {#if !draft.forgetClient}
              <div class="pair">
                <input
                  bind:value={draft.clientId}
                  placeholder="client id"
                  autocomplete="off"
                  spellcheck="false"
                  aria-label="client id"
                />
                <input
                  type="password"
                  bind:value={draft.clientSecret}
                  placeholder="client secret (optional)"
                  autocomplete="new-password"
                  aria-label="client secret"
                />
              </div>
              <input
                bind:value={draft.clientIssuer}
                placeholder="authorization server issuer (optional)"
                autocomplete="off"
                spellcheck="false"
                aria-label="authorization server issuer"
              />
              {@render issue('clientIssuer')}
              <span class="hint">
                Only if the server won't let albedo register itself. Register
                this redirect address with it:
                <code>http://127.0.0.1:33418/callback</code>. The client is used
                only with the authorization server it is for: the issuer you
                name, or else the one it first signs in at.
              </span>
            {/if}
          </div>
        </div>
      {/if}
    </div>
  {/if}

  {#if problem && !saving}
    <div class="problem" role="alert">{problem.text}</div>
  {/if}
  {#if tried && !valid}
    <div class="problem" role="alert">
      Fix the fields marked above to {mode === 'add' ? 'add' : 'save'} it.
    </div>
  {/if}

  <footer>
    {#if mcp.canSkipCheck(owner, draft) && !saving && valid}
      <button type="button" class="ghost" onclick={() => void submit(false)}>
        {mode === 'add' ? 'add without checking' : 'save without checking'}
      </button>
    {/if}
    <span class="spacer"></span>
    <button type="button" class="ghost" onclick={close} disabled={saving}>
      cancel
    </button>
    <button type="submit" class="primary" disabled={saving}>
      {#if saving}<span class="spinner" aria-hidden="true"></span>checking and
        saving…{:else}{mode === 'add' ? 'add server' : 'save changes'}{/if}
    </button>
  </footer>
</form>

<style>
  .form {
    display: flex;
    flex-direction: column;
    gap: 14px;
    min-width: 0;
  }
  .form.add {
    padding: 16px;
    border: 1px solid var(--accent);
    border-radius: 10px;
    background: var(--surface);
    box-shadow: var(--shadow-raised, none);
  }
  header {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }
  header span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .fields {
    display: flex;
    flex-direction: column;
    gap: 14px;
    max-width: 760px;
  }
  .field {
    display: grid;
    grid-template-columns: 120px minmax(0, 1fr);
    gap: 4px 16px;
    align-items: start;
  }
  .label {
    padding-top: 6px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .label em,
  .label :global(em) {
    display: block;
    color: var(--faint);
    font-style: normal;
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .control {
    display: flex;
    flex-direction: column;
    align-items: stretch;
    gap: 6px;
    min-width: 0;
  }
  .control > .link {
    align-self: flex-start;
  }
  .hint {
    color: var(--faint);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    line-height: 1.45;
  }
  .error {
    color: var(--danger);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .segmented {
    display: inline-flex;
    align-self: flex-start;
    flex-wrap: wrap;
    padding: 2px;
    gap: 2px;
    border-radius: 8px;
    background: var(--well);
  }
  .segmented label {
    position: relative;
    cursor: pointer;
  }
  .segmented input {
    position: absolute;
    opacity: 0;
    inset: 0;
    margin: 0;
    cursor: pointer;
  }
  .segmented span {
    display: block;
    padding: 4px 12px;
    border-radius: 6px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .segmented input:checked + span {
    background: var(--surface);
    color: var(--text);
    box-shadow: 0 1px 2px rgb(0 0 0 / 0.12);
  }
  .segmented input:focus-visible + span {
    outline: 2px solid var(--accent);
    outline-offset: 1px;
  }
  .table {
    display: flex;
    flex-direction: column;
    gap: 6px;
  }
  .tr {
    display: grid;
    grid-template-columns: minmax(0, 1fr) minmax(0, 1.4fr) 92px auto;
    gap: 6px;
    align-items: center;
  }
  .th {
    color: var(--faint);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
  }
  .stored {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 0 10px;
    height: 100%;
    min-height: 30px;
    border-radius: 6px;
    background: var(--well);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .pair {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: 6px;
  }
  .units {
    display: flex;
    flex-wrap: wrap;
    gap: 8px 24px;
  }
  .unit {
    display: flex;
    align-items: center;
    gap: 6px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .unit input {
    width: 5em;
    flex: none;
  }
  .disclosure {
    align-self: flex-start;
    display: inline-flex;
    align-items: center;
    gap: 6px;
    padding: 2px 4px;
    border: 0;
    background: none;
    color: var(--muted);
  }
  .disclosure svg {
    transition: transform 140ms;
  }
  .disclosure[aria-expanded='true'] svg {
    transform: rotate(90deg);
  }
  .problem {
    padding: 10px 12px;
    border-radius: 8px;
    border: 1px solid var(--danger);
    background: color-mix(in oklab, var(--danger) 6%, transparent);
    line-height: 1.45;
  }
  footer {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 6px;
    padding-top: 2px;
  }
  .spacer {
    flex: 1;
  }
  input,
  select,
  button {
    font: inherit;
    color: var(--text);
    min-width: 0;
  }
  input,
  select {
    padding: 5px 9px;
    border: 1px solid var(--selected);
    border-radius: 6px;
    background: var(--field);
  }
  input:focus-visible,
  select:focus-visible {
    outline: 2px solid var(--focus-ring, var(--accent));
    outline-offset: 0;
    border-color: var(--accent);
  }
  input[aria-invalid='true'] {
    border-color: var(--danger);
  }
  input:disabled {
    color: var(--muted);
    background: var(--well);
  }
  input::placeholder {
    color: var(--faint);
  }
  .mono,
  code {
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  button {
    padding: 5px 12px;
    border: 1px solid var(--selected);
    border-radius: 6px;
    background: var(--field);
    cursor: pointer;
    white-space: nowrap;
  }
  button:disabled {
    opacity: 0.45;
    cursor: default;
  }
  button:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .primary {
    display: inline-flex;
    align-items: center;
    gap: 8px;
    background: var(--accent);
    border-color: var(--accent);
    color: var(--surface);
  }
  .ghost {
    background: none;
    border-color: transparent;
  }
  .ghost:hover:not(:disabled) {
    background: color-mix(in oklab, var(--text) 10%, transparent);
    border-color: transparent;
  }
  .icon {
    padding: 4px 8px;
    background: none;
    border-color: transparent;
    color: var(--faint);
  }
  .link {
    padding: 0;
    border: 0;
    background: none;
    color: var(--accent);
    text-decoration: underline;
    text-underline-offset: 2px;
  }
  .spinner {
    width: 11px;
    height: 11px;
    border-radius: 50%;
    border: 2px solid color-mix(in oklab, var(--surface) 40%, transparent);
    border-top-color: var(--surface);
    animation: spin 0.8s linear infinite;
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
  @container settings (max-width: 560px) {
    .field {
      grid-template-columns: 1fr;
    }
    .label {
      padding-top: 0;
    }
    .tr {
      grid-template-columns: minmax(0, 1fr) 92px auto;
      padding-bottom: 6px;
      border-bottom: 1px solid var(--selected);
    }
    .tr > :first-child {
      grid-column: 1 / -1;
    }
    .th {
      display: none;
    }
    .pair {
      grid-template-columns: 1fr;
    }
  }
  @media (max-width: 760px) {
    input,
    select {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .spinner {
      animation: none;
    }
    .disclosure svg {
      transition: none;
    }
  }

  /* hover: every button answers the pointer. --selected is a translucent overlay
     that all but vanishes over --field in dark themes, so tint toward the text. */
  button {
    transition:
      background-color 100ms ease,
      border-color 100ms ease,
      color 100ms ease;
  }
  button:hover:not(:disabled) {
    background: color-mix(in oklab, var(--field), var(--text) 12%);
    border-color: color-mix(in oklab, var(--text) 28%, transparent);
  }
  .primary:hover:not(:disabled) {
    background: color-mix(in oklab, var(--accent), var(--text) 16%);
    border-color: color-mix(in oklab, var(--accent), var(--text) 16%);
  }
  .ghost:hover:not(:disabled) {
    background: color-mix(in oklab, var(--text) 10%, transparent);
    border-color: transparent;
  }
  button:active:not(:disabled) {
    filter: brightness(0.96);
  }
  @media (prefers-reduced-motion: reduce) {
    button {
      transition: none;
    }
  }

  .icon:hover:not(:disabled) {
    color: var(--danger);
    background: color-mix(in oklab, var(--danger) 12%, transparent);
    border-color: transparent;
  }
  .link:hover:not(:disabled) {
    background: none;
    color: color-mix(in oklab, var(--accent), var(--text) 25%);
    text-decoration-thickness: 2px;
  }
  .disclosure:hover:not(:disabled) {
    background: none;
    color: var(--text);
  }
  .segmented label:hover input:not(:checked) + span {
    background: color-mix(in oklab, var(--text) 9%, transparent);
    color: var(--text);
  }
  .segmented span {
    transition:
      background-color 100ms ease,
      color 100ms ease;
  }
</style>
