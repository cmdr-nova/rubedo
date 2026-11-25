<script lang="ts">
  import {
    ApiError,
    createHook,
    deleteHook,
    editHook,
    hookDeliveries,
    hookPermission,
    listHooks,
    listSessions,
    rotateHookSecret,
    setHookPermission,
    type Delivery,
    type Hook,
    type Session,
  } from '../api';

  // The TUI's /webhooks: each hook is a URL an outside service POSTs signed
  // events to, and each delivery wakes the session the hook belongs to.
  // Served by the webhooks extension; a 404 means it is off. A secret is
  // shown once, when it is made or rotated.
  let {
    active = true,
    onopen,
  }: { active?: boolean; onopen?: (section: 'extensions') => void } = $props();

  let hooks = $state.raw<Hook[]>([]);
  let sessions = $state.raw<Session[]>([]);
  let loaded = $state(false);
  let off = $state(false);
  let problem = $state('');
  let busy = $state<string | null>(null);
  let secret = $state<{ hook: string; value: string } | null>(null);
  let creating = $state<{
    name: string;
    session: string;
    secret: string;
    header: string;
    prefix: string;
    advanced: boolean;
  } | null>(null);
  let editing = $state<{
    id: string;
    name: string;
    header: string;
    prefix: string;
  } | null>(null);
  let removing = $state<string | null>(null);
  let opened = $state<Record<string, Delivery[] | 'loading' | string>>({});
  let permissions = $state<
    Record<string, { agent_manage: boolean; etag: string }>
  >({});
  let copied = $state('');

  $effect(() => {
    if (active) load();
  });

  const message = (error: unknown) =>
    error instanceof Error ? error.message : String(error);
  const config = (hook: Hook) => hook.configuration_resource.value;
  const sessionName = (id: string) => {
    const session = sessions.find((item) => item.id === id);
    return session?.name || `session ${id.slice(0, 8)}`;
  };

  async function load() {
    try {
      const [list, roots] = await Promise.all([
        listHooks(),
        listSessions().then((page) => page.items),
      ]);
      hooks = list;
      sessions = roots;
      off = false;
      for (const session of new Set(
        list.map((hook) => config(hook).session_id),
      ))
        readPermission(session);
    } catch (error) {
      if (error instanceof ApiError && error.status === 404) {
        off = true;
        hooks = [];
      } else problem = message(error);
    } finally {
      loaded = true;
    }
  }

  async function readPermission(session: string) {
    try {
      permissions[session] = await hookPermission(session);
    } catch {
      /* the switch stays hidden */
    }
  }

  const groups = $derived.by(() => {
    const out = new Map<string, Hook[]>();
    for (const hook of hooks)
      out.set(config(hook).session_id, [
        ...(out.get(config(hook).session_id) ?? []),
        hook,
      ]);
    return [...out.entries()].sort(([a], [b]) =>
      sessionName(a).localeCompare(sessionName(b)),
    );
  });

  async function act(id: string, run: () => Promise<unknown>) {
    busy = id;
    problem = '';
    try {
      await run();
      await load();
    } catch (error) {
      problem =
        error instanceof ApiError && error.status === 412
          ? 'This hook changed elsewhere; the list now shows it as it is. Nothing was overwritten.'
          : message(error);
      await load();
    } finally {
      busy = null;
    }
  }

  function toggle(hook: Hook) {
    return act(config(hook).id, () =>
      editHook(config(hook).id, hook.configuration_resource.etag, {
        enabled: !config(hook).enabled,
      }),
    );
  }

  function saveEdit(hook: Hook) {
    if (!editing) return;
    const { name, header, prefix } = editing;
    return act(config(hook).id, async () => {
      await editHook(config(hook).id, hook.configuration_resource.etag, {
        name,
        signature_header: header,
        signature_prefix: prefix,
      });
      editing = null;
    });
  }

  function rotate(hook: Hook) {
    return act(config(hook).id, async () => {
      const change = await rotateHookSecret(
        config(hook).id,
        hook.configuration_resource.etag,
      );
      if (change.secret)
        secret = { hook: config(hook).id, value: change.secret };
    });
  }

  function remove(hook: Hook) {
    return act(config(hook).id, async () => {
      await deleteHook(config(hook).id, hook.configuration_resource.etag);
      removing = null;
    });
  }

  async function deliveries(hook: Hook) {
    const id = config(hook).id;
    if (opened[id] && opened[id] !== 'loading') {
      const { [id]: _, ...rest } = opened;
      opened = rest;
      return;
    }
    opened[id] = 'loading';
    try {
      opened[id] = await hookDeliveries(id);
    } catch (error) {
      opened[id] = message(error);
    }
  }

  async function create() {
    if (!creating) return;
    const { name, session, secret: given, header, prefix } = creating;
    busy = 'new';
    problem = '';
    try {
      const change = await createHook({
        name,
        session_id: session,
        enabled: true,
        ...(given ? { secret: given } : {}),
        ...(header ? { signature_header: header } : {}),
        ...(prefix ? { signature_prefix: prefix } : {}),
      });
      if (change.secret)
        secret = { hook: change.resource.value.id, value: change.secret };
      creating = null;
      await load();
    } catch (error) {
      problem = message(error);
    } finally {
      busy = null;
    }
  }

  function setPermission(session: string, value: boolean) {
    const current = permissions[session];
    if (!current) return;
    return act(`permission:${session}`, async () => {
      await setHookPermission(session, current.etag, value);
      await readPermission(session);
    });
  }

  async function copy(text: string, what: string) {
    try {
      await navigator.clipboard.writeText(text);
      copied = what;
      setTimeout(() => {
        if (copied === what) copied = '';
      }, 1500);
    } catch {
      problem = 'The browser did not allow copying; select the text instead.';
    }
  }

  const when = (time: string | null) =>
    time
      ? new Date(time).toLocaleString([], {
          month: 'short',
          day: 'numeric',
          hour: '2-digit',
          minute: '2-digit',
        })
      : '';
  const validName = (name: string) => /^[A-Za-z0-9_-]{1,64}$/.test(name);
</script>

<div class="pane">
  <p class="muted">
    A hook is an address an outside service sends signed events to. Each event
    wakes the session the hook belongs to, which reads it as a delivery.
  </p>
  {#if problem}<div class="banner bad" role="alert">{problem}</div>{/if}
  {#if secret}
    <div class="banner secret" role="status">
      <strong
        >Secret for {hooks.find((hook) => config(hook).id === secret?.hook)
          ? config(hooks.find((hook) => config(hook).id === secret?.hook)!).name
          : 'the hook'}</strong
      >
      <p class="muted">
        Shown once. Give it to the sender, which signs each event with it.
      </p>
      <div class="inline">
        <code class="grow">{secret.value}</code><button
          onclick={() => secret && copy(secret.value, 'secret')}
          >{copied === 'secret' ? 'Copied' : 'Copy'}</button
        ><button onclick={() => (secret = null)}>Done</button>
      </div>
    </div>
  {/if}

  {#if !loaded}<p class="muted">Loading hooks…</p>
  {:else if off}
    <div class="empty">
      <p>
        <strong>Webhooks are off.</strong> Turn on the webhooks extension to receive
        events.
      </p>
      {#if onopen}<button onclick={() => onopen('extensions')}
          >Open extensions</button
        >{/if}
    </div>
  {:else}
    {#each groups as [session, list] (session)}
      <section
        class="group"
        aria-label={`Hooks waking ${sessionName(session)}`}
      >
        <div class="group-head">
          <h4>wakes {sessionName(session)}</h4>
          {#if permissions[session]}
            <label class="switch"
              ><input
                type="checkbox"
                checked={permissions[session].agent_manage}
                disabled={busy === `permission:${session}`}
                onchange={(event) =>
                  setPermission(session, event.currentTarget.checked)}
              /> its agent may manage hooks</label
            >
          {/if}
        </div>
        <ul class="cards">
          {#each list as hook (config(hook).id)}
            {@const value = config(hook)}
            <li
              class="card"
              class:off={!value.enabled}
              aria-label={`Hook ${value.name}`}
            >
              <div class="head">
                <strong>{value.name}</strong>
                {#if hook.pending_count}<span class="tag"
                    >{hook.pending_count} waiting</span
                  >{/if}
                <button
                  class="toggle"
                  class:enabled={value.enabled}
                  aria-pressed={value.enabled}
                  aria-label={`${value.enabled ? 'Turn off' : 'Turn on'} ${value.name}`}
                  disabled={busy === value.id}
                  onclick={() => toggle(hook)}
                  >{value.enabled ? 'on' : 'off'}</button
                >
              </div>
              {#if hook.delivery_url}
                <div class="inline">
                  <code class="grow url">{hook.delivery_url}</code><button
                    onclick={() => copy(hook.delivery_url!, value.id)}
                    >{copied === value.id ? 'Copied' : 'Copy URL'}</button
                  >
                </div>
              {/if}
              {#if hook.deferral_reason}<p class="sub warn">
                  {hook.deferral_reason.detail}
                </p>{/if}
              {#if editing?.id === value.id}
                <form
                  class="grid"
                  onsubmit={(event) => {
                    event.preventDefault();
                    saveEdit(hook);
                  }}
                >
                  <label
                    ><span>Name</span><input
                      bind:value={editing.name}
                      maxlength="64"
                      spellcheck="false"
                    /></label
                  >
                  <label
                    ><span>Signature header</span><input
                      bind:value={editing.header}
                      maxlength="64"
                      spellcheck="false"
                    /></label
                  >
                  <label
                    ><span>Signature prefix</span><input
                      bind:value={editing.prefix}
                      maxlength="32"
                      spellcheck="false"
                    /></label
                  >
                  <div class="actions">
                    <button
                      class="primary"
                      type="submit"
                      disabled={busy === value.id || !validName(editing.name)}
                      >Save</button
                    ><button type="button" onclick={() => (editing = null)}
                      >Cancel</button
                    >
                  </div>
                </form>
              {:else}
                <p class="sub faint">
                  signed in <code>{value.signature_header}</code
                  >{value.signature_prefix
                    ? ` as ${value.signature_prefix}…`
                    : ''}
                </p>
              {/if}
              {#if removing === value.id}
                <div class="confirm" role="group" aria-label="Confirm deletion">
                  <span
                    >Delete {value.name}? Events already accepted are kept.</span
                  ><button
                    class="danger"
                    disabled={busy === value.id}
                    onclick={() => remove(hook)}>Delete</button
                  ><button onclick={() => (removing = null)}>Keep</button>
                </div>
              {:else if editing?.id !== value.id}
                <div class="actions">
                  <button
                    onclick={() => deliveries(hook)}
                    aria-expanded={!!opened[value.id]}>Recent events</button
                  >
                  <button
                    onclick={() => {
                      editing = {
                        id: value.id,
                        name: value.name,
                        header: value.signature_header,
                        prefix: value.signature_prefix,
                      };
                      removing = null;
                    }}>Edit</button
                  >
                  <button
                    disabled={busy === value.id}
                    onclick={() => rotate(hook)}>New secret</button
                  >
                  <button
                    onclick={() => {
                      removing = value.id;
                      editing = null;
                    }}>Delete</button
                  >
                </div>
              {/if}
              {#if opened[value.id]}
                {@const shown = opened[value.id]}
                {#if shown === 'loading'}<p class="sub">Loading events…</p>
                {:else if typeof shown === 'string'}<p class="sub warn">
                    {shown}
                  </p>
                {:else if !shown.length}<p class="sub">No events yet.</p>
                {:else}
                  <ul class="events">
                    {#each shown as delivery (delivery.id)}<li>
                        <span>{when(delivery.received_at)}</span><span
                          class="faint"
                          >{delivery.delivered_at
                            ? `delivered ${when(delivery.delivered_at)}`
                            : delivery.deferral_reason
                              ? delivery.deferral_reason.detail
                              : 'waiting'}{delivery.attempts > 1
                            ? ` · ${delivery.attempts} tries`
                            : ''}</span
                        >
                      </li>{/each}
                  </ul>
                {/if}
              {/if}
            </li>
          {/each}
        </ul>
      </section>
    {:else}
      {#if !creating}<p class="empty">No hooks yet.</p>{/if}
    {/each}

    {#if creating}
      <form
        class="card grid"
        aria-label="New hook"
        onsubmit={(event) => {
          event.preventDefault();
          create();
        }}
      >
        <label
          ><span>Name <em>(letters, digits, - and _)</em></span><input
            bind:value={creating.name}
            maxlength="64"
            spellcheck="false"
            placeholder="e.g. github"
          /></label
        >
        <label
          ><span>Session it wakes</span>
          <select bind:value={creating.session}
            >{#each sessions as session (session.id)}<option value={session.id}
                >{session.name || session.id.slice(0, 8)}</option
              >{/each}</select
          >
        </label>
        <label
          ><span>Secret <em>(leave empty to generate one)</em></span><input
            type="password"
            bind:value={creating.secret}
            autocomplete="off"
            spellcheck="false"
            minlength="16"
          /></label
        >
        {#if creating.advanced}
          <label
            ><span>Signature header</span><input
              bind:value={creating.header}
              maxlength="64"
              spellcheck="false"
              placeholder="the extension's default"
            /></label
          >
          <label
            ><span>Signature prefix</span><input
              bind:value={creating.prefix}
              maxlength="32"
              spellcheck="false"
              placeholder="e.g. sha256="
            /></label
          >
        {:else}<button
            type="button"
            class="link"
            onclick={() => creating && (creating.advanced = true)}
            >Signature header and prefix…</button
          >{/if}
        <div class="actions">
          <button
            class="primary"
            type="submit"
            disabled={busy === 'new' ||
              !validName(creating.name) ||
              !creating.session}
            >{busy === 'new' ? 'Creating…' : 'Create hook'}</button
          ><button type="button" onclick={() => (creating = null)}
            >Cancel</button
          >
        </div>
      </form>
    {:else}
      <div class="actions">
        <button
          onclick={() => {
            creating = {
              name: '',
              session: sessions[0]?.id ?? '',
              secret: '',
              header: '',
              prefix: '',
              advanced: false,
            };
            problem = '';
          }}
          disabled={!sessions.length}>New hook</button
        >
      </div>
    {/if}
  {/if}
</div>

<style>
  .pane {
    display: flex;
    flex-direction: column;
    gap: 16px;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale, 1));
  }
  p,
  h4 {
    margin: 0;
  }
  .muted {
    color: var(--muted);
    line-height: 1.5;
  }
  h4 {
    color: var(--muted);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    text-transform: uppercase;
    letter-spacing: 0.06em;
    font-weight: var(--weight-strong);
  }
  .group {
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .group-head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
  }
  .cards {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .card {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 12px 14px;
    border: 1px solid var(--selected);
    border-radius: 8px;
    background: var(--surface);
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .card.off strong {
    color: var(--muted);
  }
  .head {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 6px 8px;
  }
  .toggle {
    margin-left: auto;
    min-width: 42px;
    justify-content: center;
  }
  .toggle.enabled {
    color: var(--accent);
    background: var(--open-tint);
    border-color: transparent;
  }
  .tag {
    padding: 1px 7px;
    border-radius: 999px;
    background: var(--field);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .sub {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .faint {
    color: var(--faint);
  }
  .warn {
    color: var(--danger);
  }
  code {
    font-family: var(--mono, ui-monospace, monospace);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: 5px;
    padding: 1px 5px;
  }
  .url,
  .secret code {
    padding: 6px 8px;
    overflow-wrap: anywhere;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
  }
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
  }
  .grow {
    flex: 1 1 220px;
    min-width: 0;
  }
  .grid {
    display: grid;
    gap: 10px;
  }
  button,
  input,
  select {
    font: inherit;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 10px;
    min-width: 0;
  }
  button {
    cursor: pointer;
    display: inline-flex;
    align-items: center;
  }
  button:disabled {
    opacity: 0.45;
    cursor: default;
  }
  button:focus-visible,
  input:focus-visible,
  select:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .primary {
    background: var(--accent);
    color: var(--surface);
    border-color: var(--accent);
  }
  .danger {
    color: var(--danger);
    border-color: var(--danger);
  }
  .link {
    padding: 0;
    border: 0;
    background: none;
    color: var(--accent);
    text-decoration: underline;
    text-underline-offset: 2px;
    justify-self: start;
  }
  label {
    display: flex;
    flex-direction: column;
    gap: 4px;
    min-width: 0;
  }
  label > span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  label em {
    color: var(--faint);
    font-style: normal;
  }
  .switch {
    flex-direction: row;
    align-items: center;
    gap: 6px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .switch input {
    padding: 0;
  }
  .confirm {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
    color: var(--muted);
  }
  .events {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: 4px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .events li {
    display: flex;
    flex-wrap: wrap;
    gap: 4px 12px;
  }
  .banner {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 12px;
    border: 1px solid var(--selected);
    border-radius: 8px;
  }
  .bad {
    border-color: var(--danger);
  }
  .secret {
    border-color: var(--accent);
  }
  .empty {
    display: flex;
    flex-direction: column;
    align-items: flex-start;
    gap: 12px;
    color: var(--muted);
    padding: 14px 16px;
    border: 1px dashed var(--selected);
    border-radius: 8px;
    line-height: 1.5;
  }
  .empty strong {
    color: var(--text);
  }
  @media (max-width: 760px) {
    input,
    select {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
</style>
