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
        {#if server.transport === 'http'}
          <svg viewBox="0 0 16 16" width="15" height="15">
            <circle
              cx="8"
              cy="8"
              r="6.2"
              fill="none"
              stroke="currentColor"
              stroke-width="1.3"
            /><path
              d="M1.8 8h12.4M8 1.8c1.9 1.8 2.8 3.9 2.8 6.2S9.9 12.4 8 14.2C6.1 12.4 5.2 10.3 5.2 8S6.1 3.6 8 1.8z"
              fill="none"
              stroke="currentColor"
              stroke-width="1.3"
            />
          </svg>
        {:else}
          <svg viewBox="0 0 16 16" width="15" height="15">
            <path
              d="M3 4.5 6.5 8 3 11.5M8.5 11.5H13"
              fill="none"
              stroke="currentColor"
              stroke-width="1.5"
              stroke-linecap="round"
              stroke-linejoin="round"
            />
          </svg>
        {/if}
        <span class="dot"></span>
      </span>
      <span class="who">
        <span class="title">
          <strong>{server.name}</strong>
          {#if status}<span class="chip" data-tone={signing ? 'busy' : t}>
              {status}
            </span>{/if}
        </span>
        <span class="address" title={summary(server)}>{address(server)}</span>
      </span>
      <svg
        class="chevron"
        viewBox="0 0 16 16"
        width="14"
        height="14"
        aria-hidden="true"
      >
        <path
          d="m4.5 6.5 3.5 3.5 3.5-3.5"
          fill="none"
          stroke="currentColor"
          stroke-width="1.5"
          stroke-linecap="round"
          stroke-linejoin="round"
        />
      </svg>
      <span class="visually-hidden">details for {server.name}</span>
    </button>
    <div class="controls">
      {#if pinned && !signing}
        <button
          class="primary"
          bind:this={signInButton}
          disabled={busy || !!otherSigning}
          title={signInTitle}
          onclick={() => mcp.signIn(server.name)}
        >
          {server.auth.step_up ? 'grant access' : 'sign in'}
        </button>
      {/if}
      <button
        class="toggle"
        class:enabled={server.enabled}
        aria-pressed={server.enabled}
        aria-label={toggleLabel}
        title={toggleLabel}
        disabled={busy}
        onclick={() => mcp.setEnabled(server.name, !server.enabled)}
      >
        {server.enabled ? 'on' : 'off'}
      </button>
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
            <button
              disabled={busy}
              onclick={() => mcp.setEnabled(server.name, true, true)}
            >
              turn on anyway
            </button>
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
          <span>
            Remove <strong>{server.name}</strong>? Its saved credentials and
            sign-in go too.
          </span>
          <span class="spacer"></span>
          <button class="ghost" onclick={() => (removing = false)}>keep</button>
          <button
            class="danger"
            disabled={busy}
            onclick={() => {
              removing = false;
              void mcp.remove(server.name);
            }}
          >
            remove
          </button>
        </div>
      {:else}
        <div class="bar">
          {#if oauth && !pinned && server.auth.state === 'signed_in'}
            <button
              bind:this={signInButton}
              disabled={busy || !!otherSigning || signing}
              title={signInTitle}
              onclick={() => mcp.signIn(server.name)}
            >
              sign in again
            </button>
            <button disabled={busy} onclick={() => mcp.signOut(server.name)}>
              sign out
            </button>
          {:else if oauth && !pinned}
            <button
              bind:this={signInButton}
              disabled={busy || !!otherSigning || signing}
              title={signInTitle}
              onclick={() => mcp.signIn(server.name)}
            >
              sign in
            </button>
          {/if}
          {#if server.enabled}
            <button
              disabled={busy}
              title={server.transport === 'stdio'
                ? "Starts the command once on the daemon's machine to check it"
                : undefined}
              onclick={() => mcp.check(server.name)}
            >
              {checking ? 'checking…' : 'check connection'}
            </button>
          {/if}
          <button disabled={busy} onclick={onedit}>edit</button>
          <span class="spacer"></span>
          <button
            class="ghost danger-text"
            disabled={busy}
            onclick={() => (removing = true)}
          >
            remove…
          </button>
        </div>
      {/if}
    {/if}
  </div>
</li>

<style>
  .row {
    display: flex;
    flex-direction: column;
    border: 1px solid var(--selected);
    border-radius: 10px;
    background: var(--surface);
    min-width: 0;
    transition:
      border-color 120ms,
      box-shadow 120ms;
  }
  .row.open {
    box-shadow: var(--shadow-raised, none);
  }
  .row.attention {
    border-color: color-mix(in oklab, var(--danger) 55%, var(--selected));
  }
  .row.flat {
    border: 0;
    border-top: 1px solid var(--selected);
    border-radius: 0;
    box-shadow: none;
  }
  .row.flat:first-child {
    border-top: 0;
  }
  .row.flat .head {
    padding-left: 0;
    padding-right: 0;
  }
  .head {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 6px 10px 6px 6px;
    min-width: 0;
  }
  .disclose {
    flex: 1;
    display: flex;
    align-items: center;
    gap: 12px;
    min-width: 0;
    padding: 6px 8px 6px 6px;
    border: 0;
    border-radius: 8px;
    background: none;
    color: inherit;
    font: inherit;
    text-align: left;
    cursor: pointer;
  }
  .disclose:hover:not(:disabled) {
    background: color-mix(in oklab, var(--text) 6%, transparent);
  }
  .disclose:disabled {
    cursor: default;
    opacity: 1;
  }
  .disclose:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: -2px;
  }
  .glyph {
    position: relative;
    flex: none;
    display: grid;
    place-items: center;
    width: 32px;
    height: 32px;
    border-radius: 9px;
    background: var(--open-tint);
    color: var(--accent);
  }
  .off .glyph {
    background: var(--well);
    color: var(--faint);
  }
  .dot {
    position: absolute;
    right: -2px;
    bottom: -2px;
    width: 9px;
    height: 9px;
    border-radius: 50%;
    border: 2px solid var(--surface);
    background: var(--faint);
  }
  .glyph[data-tone='ok'] .dot {
    background: var(--added);
  }
  .glyph[data-tone='idle'] .dot {
    background: var(--accent);
  }
  .glyph[data-tone='attention'] .dot {
    background: var(--danger);
  }
  .glyph[data-tone='off'] .dot {
    background: var(--surface);
    border-color: var(--faint);
    width: 8px;
    height: 8px;
  }
  .who {
    flex: 1;
    display: flex;
    flex-direction: column;
    gap: 2px;
    min-width: 0;
  }
  .title {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 2px 8px;
    min-width: 0;
  }
  .title strong {
    font-weight: var(--weight-strong);
    overflow-wrap: anywhere;
  }
  .off .title strong {
    color: var(--muted);
  }
  .address {
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .chip {
    flex: none;
    padding: 1px 8px;
    border-radius: 999px;
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    line-height: 1.5;
    background: var(--well);
    color: var(--muted);
  }
  .chip[data-tone='attention'] {
    background: color-mix(in oklab, var(--danger) 14%, transparent);
    color: var(--danger);
  }
  .chip[data-tone='ok'] {
    background: color-mix(in oklab, var(--added) 16%, transparent);
    color: color-mix(in oklab, var(--added) 75%, var(--text));
  }
  .chip[data-tone='busy'] {
    background: var(--open-tint);
    color: var(--accent);
  }
  .chevron {
    flex: none;
    color: var(--faint);
    transition: transform 140ms;
  }
  .open .chevron {
    transform: rotate(180deg);
  }
  .controls {
    flex: none;
    display: flex;
    align-items: center;
    gap: 6px;
  }
  .notes {
    display: flex;
    flex-direction: column;
    gap: 4px;
    padding: 0 16px 10px 58px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    color: var(--muted);
  }
  .notes p {
    margin: 0;
    line-height: 1.45;
  }
  .warn {
    color: var(--danger);
  }
  .good {
    color: color-mix(in oklab, var(--added) 75%, var(--text));
  }
  .more {
    border-top: 1px solid var(--selected);
    border-radius: 0 0 10px 10px;
    background: color-mix(in oklab, var(--well) 45%, var(--surface));
    padding: 14px 16px 14px;
    display: flex;
    flex-direction: column;
    gap: 14px;
  }
  .more[hidden] {
    display: none;
  }
  .facts {
    display: grid;
    grid-template-columns: max-content minmax(0, 1fr);
    gap: 6px 18px;
    margin: 0;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  dt {
    color: var(--faint);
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
    gap: 6px;
  }
  .confirm {
    padding: 10px 12px;
    border-radius: 8px;
    background: color-mix(in oklab, var(--danger) 8%, transparent);
    color: var(--text);
  }
  .spacer {
    flex: 1;
  }
  button {
    font: inherit;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 11px;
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
  .danger {
    background: var(--danger);
    border-color: var(--danger);
    color: var(--surface);
  }
  .danger-text {
    color: var(--danger);
  }
  .toggle {
    min-width: 44px;
  }
  .toggle.enabled {
    color: var(--accent);
    background: var(--open-tint);
    border-color: transparent;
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
      padding: 0 0 6px 50px;
    }
    .head.has-primary .controls .primary {
      flex: 1;
    }
    .notes {
      padding-left: 16px;
    }
    .facts {
      grid-template-columns: 1fr;
      gap: 2px;
    }
    dd + dt {
      margin-top: 8px;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .chevron,
    .row {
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

  .disclose:hover:not(:disabled) {
    background: color-mix(in oklab, var(--text) 6%, transparent);
  }
  .disclose:hover:not(:disabled) .chevron {
    color: var(--muted);
  }
  .danger:hover:not(:disabled) {
    background: color-mix(in oklab, var(--danger), #000 14%);
    border-color: color-mix(in oklab, var(--danger), #000 14%);
  }
  .danger-text:hover:not(:disabled) {
    background: color-mix(in oklab, var(--danger) 10%, transparent);
  }
  .toggle.enabled:hover:not(:disabled) {
    background: color-mix(in oklab, var(--open-tint), var(--accent) 22%);
    border-color: transparent;
  }
</style>
