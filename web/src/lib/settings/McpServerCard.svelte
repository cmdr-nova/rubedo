<script lang="ts">
  import { mcp } from './mcp.svelte';
  import {
    address,
    authLine,
    chip,
    DEFAULT_MAX_CALL_MS,
    joinCommand,
    needsSignIn,
    oauthCapable,
    summary,
    tone,
    type McpServer,
  } from './mcp';
  import McpServerForm from './McpServerForm.svelte';
  import McpSignInPanel from './McpSignInPanel.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Switch from '../ui/parts/Switch.svelte';

  // One server as a row: what it is and the one thing it needs from you at a
  // glance; everything else (details and the rarer actions) behind its
  // disclosure. Editing opens the form inside the row.
  let {
    server,
    pinned,
    editing,
    flat = false,
    onedit,
    oneditclose,
  }: {
    server: McpServer;
    pinned: boolean;
    editing: boolean;
    flat?: boolean;
    onedit: () => void;
    oneditclose: () => void;
  } = $props();

  let expanded = $state(false);
  let removing = $state(false);
  let signInButton = $state<HTMLButtonElement | null>(null);
  const holdSignIn = (node: HTMLButtonElement) => {
    signInButton = node;
    return () => {
      if (signInButton === node) signInButton = null;
    };
  };

  const id = $derived(`mcp-${server.name}`);
  const busy = $derived(mcp.isBusy(server.name));
  const checking = $derived(mcp.checking.has(server.name));
  const signing = $derived(mcp.signIns.has(server.name));
  const flow = $derived(mcp.signIns.get(server.name));
  const t = $derived(tone(server));
  const line = $derived(authLine(server));
  // What the collapsed row says under the address: only what matters at a
  // glance (who you are signed in as, why it needs you). The rest of the
  // credential story is in the details.
  const rowLine = $derived.by(() => {
    if (!server.enabled || !oauthCapable(server)) return '';
    if (server.auth.state === 'signed_in') return line ?? '';
    if (server.auth.state === 'needs_sign_in' && server.auth.reason)
      return (
        server.auth.reason.charAt(0).toUpperCase() + server.auth.reason.slice(1)
      );
    return '';
  });
  // "on"/"off" is the toggle's job; the chip only says what the toggle cannot.
  const status = $derived.by(() => {
    const text = chip(server, signing);
    return text === 'on' || text === 'off' ? '' : text;
  });
  const stepUp = $derived(
    needsSignIn(server) && server.auth.step_up ? server.auth.step_up : '',
  );
  const check = $derived(mcp.lastCheck[server.name]);
  const problem = $derived(
    mcp.problem?.owner === server.name && !editing ? mcp.problem.text : '',
  );
  const open = $derived(expanded || editing);
  const oauth = $derived(server.enabled && oauthCapable(server));
  // The single loopback callback port: one sign-in at a time.
  const otherSigning = $derived(
    [...mcp.signIns.keys()].find((name) => name !== server.name),
  );
  const signInTitle = $derived(
    otherSigning
      ? `Finish or cancel the sign-in to ${otherSigning} first`
      : undefined,
  );
  const toggleLabel = $derived(
    server.enabled ? `Turn off ${server.name}` : `Turn on ${server.name}`,
  );

  const stored = $derived.by(() => {
    const names = server.secret_presence;
    const parts: string[] = [];
    if (names.bearer_token) parts.push('bearer token');
    for (const header of names.headers) parts.push(`header ${header}`);
    for (const env of names.environment) parts.push(`env ${env}`);
    return parts.length ? parts.join(', ') : 'none';
  });
  const publicEntries = $derived(
    Object.entries(
      server.transport === 'http' ? server.headers : server.environment,
    ).map(([name, ref]) =>
      ref.source === 'env' ? `${name} from $${ref.value}` : `${name} (plain)`,
    ),
  );
  const tools = $derived(
    server.enabled_tools?.length
      ? `only ${server.enabled_tools.join(', ')}`
      : server.disabled_tools.length
        ? `all except ${server.disabled_tools.join(', ')}`
        : 'all',
  );

  // After an add that asks for a sign-in, its [sign in] takes focus (no popup:
  // one opened after an await gets blocked).
  $effect(() => {
    if (mcp.focusSignIn === server.name && signInButton) {
      signInButton.focus();
      mcp.focusSignIn = '';
    }
  });

  const when = (at: Date) =>
    at.toLocaleTimeString([], {
      hour: '2-digit',
      minute: '2-digit',
      hour12: false,
    });
</script>

<li
  class="row"
  class:flat
  class:attention={t === 'attention'}
  class:off={!server.enabled}
  class:open
>
  <div class="head" class:has-primary={pinned && !signing}>
    <button
      class="disclose"
      aria-expanded={open}
      aria-controls="{id}-more"
      disabled={editing}
      onclick={() => {
        expanded = !expanded;
        if (!expanded) removing = false;
      }}
    >
      <span class="glyph" data-tone={t} aria-hidden="true">
        <Icon
          name={server.transport === 'http'
            ? 'globe'
            : server.transport === 'socket'
              ? 'plug'
              : 'terminal'}
        />
        <span class="dot"></span>
      </span>
      <span class="who">
        <span class="title">
          <strong>{server.name}</strong>
          {#if status}<Badge
              tone={signing
                ? 'accent'
                : t === 'attention'
                  ? 'danger'
                  : t === 'ok'
                    ? 'success'
                    : 'neutral'}
            >
              {status}
            </Badge>{/if}
        </span>
        <span class="address" title={summary(server)}>{address(server)}</span>
      </span>
      <Icon name="chevron-down" class="chevron" />
      <span class="visually-hidden">details for {server.name}</span>
    </button>
    <div class="controls">
      {#if pinned && !signing}
        <Button
          variant="primary"
          size="sm"
          disabled={busy || !!otherSigning}
          title={signInTitle}
          onclick={() => mcp.signIn(server.name)}
          {@attach holdSignIn}
        >
          {server.auth.step_up ? 'grant access' : 'sign in'}
        </Button>
      {/if}
      <Switch
        bind:checked={
          () => server.enabled, (on) => mcp.setEnabled(server.name, on)
        }
        aria-label={`Turn ${server.name} on or off`}
        title={toggleLabel}
        disabled={busy}
      />
    </div>
  </div>

  {#if rowLine || stepUp || check || problem}
    <div class="notes">
      {#if rowLine}<p>{rowLine}</p>{/if}
      {#if stepUp}<p class="warn">Needs wider access: {stepUp}</p>{/if}
      {#if check}
        <p class={check.ok ? 'good' : 'warn'}>
          {check.ok ? 'Reachable' : check.detail || 'Could not connect'} · checked
          {when(check.at)}
        </p>
      {/if}
      {#if problem}
        <p class="warn" role="alert">{problem}</p>
        {#if mcp.forceEnable === server.name}
          <div>
            <Button
              size="sm"
              disabled={busy}
              onclick={() => mcp.setEnabled(server.name, true, true)}
            >
              turn on anyway
            </Button>
          </div>
        {/if}
      {/if}
    </div>
  {/if}

  {#if signing && flow}
    <McpSignInPanel
      name={server.name}
      {flow}
      oncancel={() => mcp.cancelSignIn(server.name)}
    />
  {/if}

  <div class="more" id="{id}-more" hidden={!open}>
    {#if editing}
      <McpServerForm mode="edit" {server} onclose={oneditclose} />
    {:else if expanded}
      <dl class="facts">
        <dt>connects by</dt>
        <dd>{server.transport}</dd>
        {#if server.transport === 'http'}
          <dt>address</dt>
          <dd class="mono">{server.url}</dd>
        {:else if server.transport === 'socket'}
          <dt>socket path</dt>
          <dd class="mono">{server.socket}</dd>
        {:else}
          <dt>command</dt>
          <dd class="mono">
            {joinCommand(server.command ?? '', server.arguments)}
          </dd>
          <dt>runs in</dt>
          <dd class:mono={!!server.cwd}>
            {server.cwd ?? "the session's workspace"}
          </dd>
        {/if}
        {#if line}
          <dt>sign-in</dt>
          <dd>{line}</dd>
        {/if}
        <dt>channel</dt>
        <dd>{server.channel ? 'sessions may listen' : 'off'}</dd>
        {#if publicEntries.length}
          <dt>{server.transport === 'http' ? 'headers' : 'environment'}</dt>
          <dd>{publicEntries.join(', ')}</dd>
        {/if}
        <dt>stored privately</dt>
        <dd>{stored}</dd>
        {#if oauthCapable(server) && server.auth.client}
          <dt>sign-in client</dt>
          <dd>
            {server.auth.client === 'registered'
              ? 'registered by albedo'
              : 'your own client id'}
          </dd>
        {/if}
        <dt>tools</dt>
        <dd>{tools}</dd>
        <dt>timeouts</dt>
        <dd>
          start {Math.round(server.startup_timeout_ms / 1000)} s · idle call {Math.round(
            server.call_timeout_ms / 1000,
          )} s · longest call {Math.round(
            (server.max_call_timeout_ms ?? DEFAULT_MAX_CALL_MS) / 1000,
          )} s
        </dd>
      </dl>
      {#if removing}
        <div class="bar confirm" role="group" aria-label="Remove {server.name}">
          <Icon name="circle-alert" />
          <span>
            Remove <strong>{server.name}</strong>? Its saved credentials and
            sign-in go too.
          </span>
          <span class="spacer"></span>
          <Button size="sm" onclick={() => (removing = false)}>keep</Button>
          <Button
            variant="danger"
            size="sm"
            solid
            disabled={busy}
            onclick={() => {
              removing = false;
              void mcp.remove(server.name);
            }}
          >
            remove
          </Button>
        </div>
      {:else}
        <div class="bar">
          {#if oauth && !pinned && server.auth.state === 'signed_in'}
            <Button
              size="sm"
              disabled={busy || !!otherSigning || signing}
              title={signInTitle}
              onclick={() => mcp.signIn(server.name)}
              {@attach holdSignIn}
            >
              sign in again
            </Button>
            <Button
              size="sm"
              disabled={busy}
              onclick={() => mcp.signOut(server.name)}
            >
              sign out
            </Button>
          {:else if oauth && !pinned}
            <Button
              size="sm"
              disabled={busy || !!otherSigning || signing}
              title={signInTitle}
              onclick={() => mcp.signIn(server.name)}
              {@attach holdSignIn}
            >
              sign in
            </Button>
          {/if}
          {#if server.enabled}
            <Button
              size="sm"
              disabled={busy}
              title={server.transport === 'stdio'
                ? "Starts the command once on the daemon's machine to check it"
                : undefined}
              onclick={() => mcp.check(server.name)}
            >
              {checking ? 'checking…' : 'check connection'}
            </Button>
          {/if}
          <Button size="sm" icon="pencil" disabled={busy} onclick={onedit}>
            edit
          </Button>
          <span class="spacer"></span>
          <Button
            variant="danger"
            size="sm"
            disabled={busy}
            onclick={() => (removing = true)}
          >
            remove…
          </Button>
        </div>
      {/if}
    {/if}
  </div>
</li>

<style>
  /* --indent: the name's column, past the row's inset, the glyph and the gap */
  .row {
    --indent: calc(var(--space-3) + 24px + var(--space-5));
    display: flex;
    flex-direction: column;
    min-width: 0;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .row.flat {
    --indent: calc(24px + var(--space-5));
    background: none;
    border-radius: 0;
    box-shadow: none;
  }
  .head {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    min-width: 0;
    padding: var(--space-3) var(--space-6) var(--space-3) var(--space-3);
  }
  /* in a card the row's own inset hangs into the card's padding */
  .row.flat .head {
    padding: var(--space-2) 0;
  }
  .row.flat .disclose {
    margin-inline-start: calc(-1 * var(--space-3));
  }
  /* an item: the whole name and address open the details */
  .disclose {
    display: flex;
    flex: 1;
    align-items: center;
    gap: var(--space-5);
    min-width: 0;
    padding: 6px var(--space-4) 6px var(--space-3);
    color: inherit;
    font: inherit;
    text-align: start;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition: background-color var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .disclose:hover:not(:disabled) {
      background: var(--hover);
    }
    .disclose:hover:not(:disabled) :global(.chevron) {
      color: var(--muted);
    }
  }
  .disclose:disabled {
    cursor: default;
  }
  .disclose:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  /* the same neutral tile as a key's or an agent's mark; the switch says on */
  .glyph {
    position: relative;
    display: grid;
    flex: none;
    place-items: center;
    width: 24px;
    height: 24px;
    color: var(--text);
    background: var(--field);
    border-radius: var(--r-md);
  }
  .glyph > :global(.icon) {
    --icon: 14px;
  }
  .off .glyph {
    color: var(--faint);
  }
  .dot {
    position: absolute;
    right: -2px;
    bottom: -2px;
    width: 9px;
    height: 9px;
    background: var(--faint);
    border: 2px solid var(--raised);
    border-radius: 50%;
  }
  .glyph[data-tone='ok'] .dot {
    background: var(--success);
  }
  .glyph[data-tone='idle'] .dot {
    background: var(--accent);
  }
  .glyph[data-tone='attention'] .dot {
    background: var(--danger);
  }
  .glyph[data-tone='off'] .dot {
    width: 8px;
    height: 8px;
    background: var(--raised);
    border-color: var(--faint);
  }
  .who {
    display: flex;
    flex: 1;
    flex-direction: column;
    gap: 2px;
    min-width: 0;
  }
  .title {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 2px var(--space-4);
    min-width: 0;
  }
  .title strong {
    font-weight: var(--weight-medium);
    overflow-wrap: anywhere;
  }
  .off .title strong {
    color: var(--muted);
  }
  .address {
    overflow: hidden;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .disclose :global(.chevron) {
    color: var(--faint);
    transition: transform var(--dur-base) var(--ease-out);
  }
  .open .disclose :global(.chevron) {
    transform: rotate(180deg);
  }
  .controls {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-5);
  }
  .notes {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    padding: 0 var(--space-6) 10px var(--indent);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .row.flat .notes {
    padding-inline-end: 0;
  }
  .notes p {
    margin: 0;
    line-height: 1.45;
  }
  .row:not(.flat) > :global(.signin) {
    margin-inline-end: var(--space-6);
  }
  .warn {
    color: var(--danger);
  }
  .good {
    color: var(--success);
  }
  .more {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    padding: var(--space-6);
    border-top: 1px solid var(--line);
  }
  .row.flat .more {
    padding: var(--space-2) 0 var(--space-6) var(--indent);
    border-top: 0;
  }
  .more[hidden] {
    display: none;
  }
  .facts {
    display: grid;
    grid-template-columns: max-content minmax(0, 1fr);
    gap: var(--space-3) var(--space-7);
    margin: 0;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  dt {
    color: var(--muted);
  }
  dd {
    margin: 0;
    color: var(--text);
    overflow-wrap: anywhere;
  }
  .mono {
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .bar {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  /* a danger alert that asks before the server goes */
  .confirm {
    padding: 10px 12px;
    line-height: 1.5;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .confirm > :global(.icon) {
    align-self: flex-start;
    margin-top: 2px;
    color: var(--danger);
  }
  .confirm > span:not(.spacer) {
    flex: 1 1 220px;
  }
  .confirm > .spacer {
    display: none;
  }
  .spacer {
    flex: 1;
  }
  .visually-hidden {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  @container settings (max-width: 560px) {
    .head {
      flex-wrap: wrap;
    }
    /* a primary action gets its own line under the name, where the thumb is */
    .head.has-primary .disclose {
      flex-basis: 100%;
    }
    .head.has-primary .controls {
      flex: 1;
      padding: 0 0 var(--space-3) var(--indent);
    }
    .head.has-primary .controls > :global(.btn) {
      flex: 1;
    }
    .notes {
      padding-inline-start: var(--space-6);
    }
    .row.flat .notes {
      padding-inline-start: 0;
    }
    .facts {
      grid-template-columns: 1fr;
      gap: 2px;
    }
    dd + dt {
      margin-top: var(--space-4);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .disclose,
    .disclose :global(.chevron) {
      transition: none;
    }
  }
</style>
