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
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Checkbox from '../ui/parts/Checkbox.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import InputGroup from '../ui/parts/InputGroup.svelte';
  import Segmented from '../ui/parts/Segmented.svelte';
  import Select from '../ui/parts/Select.svelte';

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
  let address = $state<HTMLInputElement>();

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
  {#if shown(key)}<p class="error" id={at(`${key}-error`)}>
      <Icon name="circle-alert" />{shown(key)}
    </p>{/if}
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
          <Input
            size="sm"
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
            <Input
              size="sm"
              type="password"
              bind:value={row.value}
              placeholder="secret value"
              autocomplete="new-password"
              aria-label="{kind} secret value"
            />
          {:else if row.kept === 'env'}
            <Input
              size="sm"
              mono
              bind:value={row.value}
              placeholder="ENV_VAR_NAME"
              autocomplete="off"
              spellcheck="false"
              aria-label="{kind} value from environment variable"
            />
          {:else}
            <Input
              size="sm"
              bind:value={row.value}
              placeholder="value"
              autocomplete="off"
              aria-label="{kind} value"
            />
          {/if}
          <Select
            size="sm"
            bind:value={row.kept}
            onchange={() => rekept(row)}
            aria-label="{kind} kept as"
          >
            <option value="secret">secret</option>
            <option value="env">env var</option>
            <option value="plain">plain</option>
          </Select>
          <Button
            variant="ghost"
            size="sm"
            icon="x"
            label="Remove {kind} {row.name || index + 1}"
            onclick={() =>
              removeRow(
                kind === 'header' ? draft.headers : draft.environment,
                index,
              )}
          />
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
      <div class="group">
        <span class="label" id={at('transport')}>connects by</span>
        <Segmented
          label="connects by"
          options={[
            { value: 'http', label: 'http address' },
            { value: 'stdio', label: 'stdio command' },
            { value: 'socket', label: 'unix socket' },
          ]}
          bind:value={draft.transport}
        />
      </div>
    {/if}

    {#if draft.transport === 'http'}
      <Field label="address" error={shown('url')}>
        {#snippet control({ id, describedby, invalid })}<Input
            {id}
            aria-describedby={describedby}
            aria-invalid={invalid}
            bind:element={address}
            bind:value={draft.url}
            placeholder="https://mcp.example.com/mcp"
            autocomplete="off"
            spellcheck="false"
          />{/snippet}
      </Field>
    {:else if draft.transport === 'stdio'}
      <Field
        label="command"
        help="Split like a shell, but no shell runs it. A bare name is looked up on the daemon's PATH."
        error={shown('command')}
      >
        {#snippet control({ id, describedby, invalid })}<Input
            {id}
            aria-describedby={describedby}
            aria-invalid={invalid}
            mono
            bind:value={draft.command}
            placeholder="npx -y @modelcontextprotocol/server-filesystem /path"
            autocomplete="off"
            spellcheck="false"
          />{/snippet}
      </Field>
      <Field label="runs in" help="Optional." error={shown('cwd')}>
        {#snippet control({ id, describedby, invalid })}<Input
            {id}
            aria-describedby={describedby}
            aria-invalid={invalid}
            mono
            bind:value={draft.cwd}
            placeholder="the session's workspace"
            autocomplete="off"
            spellcheck="false"
          />{/snippet}
      </Field>
    {:else}
      <Field
        label="socket path"
        help="An absolute unix socket path, under 104 bytes."
        error={shown('socket')}
      >
        {#snippet control({ id, describedby, invalid })}<Input
            {id}
            aria-describedby={describedby}
            aria-invalid={invalid}
            mono
            bind:value={draft.socket}
            placeholder="/tmp/mcp.sock"
            autocomplete="off"
            spellcheck="false"
          />{/snippet}
      </Field>
    {/if}

    {#if mode === 'add'}
      <Field
        label="name"
        help="Letters, digits, - and _. Filled in for you; can't be changed later."
        error={shown('name')}
      >
        {#snippet control({ id, describedby, invalid })}<Input
            {id}
            aria-describedby={describedby}
            aria-invalid={invalid}
            bind:value={draft.name}
            oninput={() => (touchedName = true)}
            autocomplete="off"
            spellcheck="false"
          />{/snippet}
      </Field>
    {/if}

    <div class="group" role="group" aria-labelledby={at('channel')}>
      <span class="label" id={at('channel')}>channel</span>
      <Checkbox
        bind:checked={draft.channel}
        desc="For a server that pushes messages of its own. A session hears them once it subscribes."
      >
        let sessions listen to this server
      </Checkbox>
    </div>

    {#if draft.transport === 'http'}
      <div class="group">
        <span class="label" id={at('signin')}>sign-in</span>
        <Segmented
          label="sign-in"
          options={[
            { value: 'none', label: 'none' },
            { value: 'oauth', label: 'OAuth' },
            { value: 'bearer', label: 'bearer token' },
            { value: 'bearer-env', label: 'token from env' },
          ]}
          bind:value={draft.signIn}
        />
        {#if draft.signIn === 'none'}
          <p class="help">
            albedo never signs in to this server. If it asks for authorization,
            it fails to connect.
          </p>
        {:else if draft.signIn === 'oauth'}
          <p class="help">
            {authHeader
              ? 'This server sends its own Authorization header, so albedo will not sign in to it.'
              : 'Most hosted servers. albedo signs in through your browser when the server asks.'}
          </p>
        {:else if draft.signIn === 'bearer'}
          <Input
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
            <p class="help">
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
            </p>
          {:else if draft.removeToken}
            <p class="help">The saved token is removed when you save.</p>
          {/if}
          {@render issue('token')}
        {:else}
          <Input
            mono
            bind:value={draft.envVariable}
            placeholder="API_TOKEN"
            autocomplete="off"
            spellcheck="false"
            aria-label="environment variable holding the token"
            aria-invalid={!!shown('envVariable')}
          />
          <p class="help">
            Read on the daemon's machine when a session connects.
          </p>
          {@render issue('envVariable')}
        {/if}
      </div>
    {/if}

    {#if draft.transport !== 'socket'}
      <div class="group">
        <span class="label">
          {draft.transport === 'http' ? 'headers' : 'environment'}
        </span>
        {#if draft.transport === 'http'}
          {@render sourceRows(draft.headers, 'header')}
          <span class="add">
            <Button
              variant="ghost"
              size="sm"
              icon="plus"
              onclick={() => addRow(draft.headers)}
            >
              add a header
            </Button>
          </span>
          {@render issue('headers')}
        {:else}
          {@render sourceRows(draft.environment, 'variable')}
          <span class="add">
            <Button
              variant="ghost"
              size="sm"
              icon="plus"
              onclick={() => addRow(draft.environment)}
            >
              add a variable
            </Button>
          </span>
          {@render issue('environment')}
        {/if}
      </div>
    {/if}
  </div>

  <button
    type="button"
    class="disclosure"
    aria-expanded={draft.more}
    onclick={() => (draft.more = !draft.more)}
  >
    <Icon name="chevron-right" class="chev" />
    tools, timeouts{draft.transport === 'http' && draft.signIn === 'oauth'
      ? ', protocol version and sign-in client'
      : ''}
  </button>

  {#if draft.more}
    <div class="fields">
      <div class="group">
        <span class="label" id={at('tools')}>tools</span>
        <Segmented
          label="tools"
          options={[
            { value: 'all', label: 'all' },
            { value: 'only', label: 'only these' },
            { value: 'except', label: 'all except' },
          ]}
          bind:value={draft.tools}
        />
        {#if draft.tools !== 'all'}
          <Input
            mono
            bind:value={draft.toolList}
            placeholder="search, fetch"
            autocomplete="off"
            spellcheck="false"
            aria-label="tool names, comma-separated"
          />
          {@render issue('toolList')}
        {/if}
      </div>
      <div class="group">
        <span class="label">timeouts</span>
        <div class="units">
          <label class="unit">
            <span>start</span>
            <InputGroup>
              <input
                bind:value={draft.startupSeconds}
                placeholder="20"
                inputmode="numeric"
                autocomplete="off"
              /><span class="addon">s</span>
            </InputGroup>
          </label>
          <label class="unit">
            <span>idle call</span>
            <InputGroup>
              <input
                bind:value={draft.callSeconds}
                placeholder="60"
                inputmode="numeric"
                autocomplete="off"
              /><span class="addon">s</span>
            </InputGroup>
          </label>
          <label class="unit">
            <span>longest call</span>
            <InputGroup>
              <input
                bind:value={draft.maxCallSeconds}
                placeholder="3600"
                inputmode="numeric"
                autocomplete="off"
              /><span class="addon">s</span>
            </InputGroup>
          </label>
        </div>
        {@render issue('startupSeconds')}
        {@render issue('callSeconds')}
        {@render issue('maxCallSeconds')}
      </div>
      {#if draft.transport === 'http' && draft.signIn === 'oauth'}
        <div class="group">
          <span class="label" id={at('protocol')}>protocol version</span>
          <Segmented
            label="protocol version"
            options={[
              { value: '', label: 'detect' },
              { value: '2025-03-26', label: '2025-03-26' },
              { value: '2024-11-05', label: '2024-11-05' },
            ]}
            bind:value={draft.protocolVersion}
          />
          <p class="help">
            Only for a server older than MCP 2025-06-18 whose sign-in fails for
            want of resource metadata: albedo then signs in at the server's own
            address.
          </p>
        </div>
        <div class="group">
          <span class="label">sign-in client</span>
          {#if draft.clientStored === 'configured' && !draft.forgetClient}
            <p class="help">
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
            </p>
          {:else if draft.forgetClient}
            <p class="help">
              The saved client id is forgotten when you save. <button
                class="link"
                type="button"
                onclick={() => (draft.forgetClient = false)}
              >
                undo
              </button>
            </p>
          {/if}
          {#if !draft.forgetClient}
            <div class="pair">
              <Input
                bind:value={draft.clientId}
                placeholder="client id"
                autocomplete="off"
                spellcheck="false"
                aria-label="client id"
              />
              <Input
                type="password"
                bind:value={draft.clientSecret}
                placeholder="client secret (optional)"
                autocomplete="new-password"
                aria-label="client secret"
              />
            </div>
            <Input
              bind:value={draft.clientIssuer}
              placeholder="authorization server issuer (optional)"
              autocomplete="off"
              spellcheck="false"
              aria-label="authorization server issuer"
            />
            {@render issue('clientIssuer')}
            <p class="help">
              Optional. Only if the server won't let albedo register itself.
              Register this redirect address with it:
              <code>http://127.0.0.1:33418/callback</code>. The client is used
              only with the authorization server it is for: the issuer you name,
              or else the one it first signs in at.
            </p>
          {/if}
        </div>
      {/if}
    </div>
  {/if}

  {#if problem && !saving}
    <div class="problem" role="alert">
      <Icon name="circle-alert" /><span>{problem.text}</span>
    </div>
  {/if}
  {#if tried && !valid}
    <div class="problem" role="alert">
      <Icon name="circle-alert" /><span>
        Fix the fields marked above to {mode === 'add' ? 'add' : 'save'} it.
      </span>
    </div>
  {/if}

  <footer>
    {#if mcp.canSkipCheck(owner, draft) && !saving && valid}
      <Button variant="ghost" onclick={() => void submit(false)}>
        {mode === 'add' ? 'add without checking' : 'save without checking'}
      </Button>
    {/if}
    <span class="spacer"></span>
    <Button variant="ghost" onclick={close} disabled={saving}>cancel</Button>
    <Button variant="primary" type="submit" disabled={saving}>
      {#if saving}<span class="spinner" aria-hidden="true"></span>checking and
        saving…{:else}{mode === 'add' ? 'add server' : 'save changes'}{/if}
    </Button>
  </footer>
</form>

<style>
  /* stacked fields, as a settings page draws them */
  .form {
    display: flex;
    flex-direction: column;
    gap: 22px;
    min-width: 0;
  }
  /* an add form inside its group: under a --line rule, not a card in a card */
  .form.add {
    padding-top: var(--space-6);
    border-top: 1px solid var(--line);
  }
  header {
    display: flex;
    flex-direction: column;
    gap: 2px;
  }
  header strong {
    font-weight: var(--weight-medium);
  }
  header span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .fields {
    display: flex;
    flex-direction: column;
    gap: 22px;
    max-width: 520px;
  }
  .fields :global(:is(.input, .input-group)) {
    max-width: 320px;
  }
  .fields .table :global(.input),
  .fields .pair :global(.input),
  .fields .unit :global(.input-group) {
    max-width: none;
  }
  /* a field whose control is not one labelled input: a track, a check, rows */
  .group {
    display: grid;
    justify-items: start;
    gap: var(--space-3);
    min-width: 0;
  }
  .group > :global(:is(.input, .table, .pair)) {
    justify-self: stretch;
  }
  .label {
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .help,
  .error {
    margin: 0;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.5;
  }
  .help {
    color: var(--muted);
  }
  .error {
    display: flex;
    gap: var(--space-2);
    color: var(--danger);
  }
  .error > :global(.icon) {
    --icon: 14px;
    margin-top: 2px;
  }
  code {
    padding: 1px 4px;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-xs);
  }
  /* an inline link, as in prose */
  .link {
    display: inline;
    padding: 0;
    color: var(--accent);
    font: inherit;
    text-decoration: underline;
    text-decoration-color: color-mix(in oklab, var(--accent) 40%, transparent);
    text-underline-offset: 2px;
    background: none;
    border: 0;
    cursor: pointer;
  }
  .link:hover {
    text-decoration-color: currentColor;
  }
  .link:focus-visible {
    outline: var(--ring);
    outline-offset: 2px;
    border-radius: var(--r-xs);
  }
  /* the plus's strokes start 3px inside its 14px box */
  .add > :global(.btn) {
    margin-inline-start: calc(-1 * var(--inset) - 3px);
  }
  .table {
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
  }
  .tr {
    display: grid;
    grid-template-columns: minmax(0, 1fr) minmax(0, 1.4fr) 96px auto;
    gap: var(--space-3);
    align-items: center;
  }
  .th {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .tr > :global(.btn:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .stored {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    height: var(--h-sm);
    padding: 0 8px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-sm);
  }
  .pair {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: var(--space-4);
    max-width: 520px;
  }
  .units {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4) var(--space-7);
  }
  .unit {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .unit > :global(.input-group) {
    width: 7em;
  }
  /* a collapsible: what most people skip */
  .disclosure {
    display: inline-flex;
    align-self: flex-start;
    align-items: center;
    gap: var(--space-4);
    margin: 0 calc(-1 * var(--space-3));
    padding: var(--space-2) var(--space-3);
    color: var(--muted);
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  .disclosure:hover {
    color: var(--text);
    background: var(--hover);
  }
  .disclosure :global(.chev) {
    color: var(--muted);
    transition: transform var(--dur-base) var(--ease-out);
  }
  .disclosure[aria-expanded='true'] :global(.chev) {
    transform: rotate(90deg);
  }
  /* a danger alert */
  .problem {
    display: flex;
    gap: var(--space-5);
    padding: 10px 12px;
    line-height: 1.5;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .problem > :global(.icon) {
    flex: none;
    margin-top: 2px;
    color: var(--danger);
  }
  footer {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  footer > :global(.btn[data-variant='ghost']:first-child) {
    margin-inline-start: calc(-1 * var(--inset));
  }
  .spacer {
    flex: 1;
  }
  .spinner {
    width: 14px;
    height: 14px;
    border: 1.75px solid color-mix(in oklab, currentColor 22%, transparent);
    border-top-color: currentColor;
    border-radius: 50%;
    animation: spin 0.7s linear infinite;
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
  @container settings (max-width: 560px) {
    .group {
      justify-items: stretch;
    }
    .group > :global(.segmented) {
      max-width: 100%;
    }
    .group > :global(.segmented > button) {
      flex: 1 1 auto;
      justify-content: center;
      padding-inline: var(--space-3);
    }
    .tr {
      grid-template-columns: minmax(0, 1fr) 96px auto;
      padding-bottom: var(--space-3);
      border-bottom: 1px solid var(--line);
    }
    .tr > :global(:first-child) {
      grid-column: 1 / -1;
    }
    .th {
      display: none;
    }
    .pair {
      grid-template-columns: minmax(0, 1fr);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .disclosure :global(.chev) {
      transition: none;
    }
    .spinner {
      animation-duration: 2.4s;
    }
  }
</style>
