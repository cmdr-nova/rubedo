<script lang="ts">
  import SettingsEmpty from './SettingsEmpty.svelte';
  import SettingsPane from './SettingsPane.svelte';
  import Badge from '../ui/parts/Badge.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Input from '../ui/parts/Input.svelte';
  import Select from '../ui/parts/Select.svelte';
  import Switch from '../ui/parts/Switch.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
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
      problem = "couldn't copy. select and copy the text yourself.";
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

{#snippet text(
  label: string,
  help: string,
  value: string,
  set: (value: string) => void,
  max: number,
  placeholder = '',
)}
  <Field {label} {help}>
    {#snippet control({ id, describedby })}
      <Input
        {id}
        aria-describedby={describedby}
        mono
        {value}
        oninput={(event) => set(event.currentTarget.value)}
        maxlength={max}
        spellcheck="false"
        {placeholder}
      />
    {/snippet}
  </Field>
{/snippet}

<SettingsPane>
  {#if problem}<div class="alert" data-tone="danger" role="alert">
      <Icon name="circle-alert" />
      <p>{problem}</p>
    </div>{/if}
  {#if secret}
    <div class="alert secret" data-tone="success" role="status">
      <Icon name="key-round" />
      <div class="body">
        <strong>
          Secret for {hooks.find((hook) => config(hook).id === secret?.hook)
            ? config(hooks.find((hook) => config(hook).id === secret?.hook)!)
                .name
            : 'the hook'}
        </strong>
        <p class="muted">
          Shown once. Give it to the sender, which signs each event with it.
        </p>
        <div class="inline">
          <code class="grow">{secret.value}</code><Button
            size="sm"
            icon="copy"
            onclick={() => secret && copy(secret.value, 'secret')}
          >
            {copied === 'secret' ? 'copied' : 'copy'}
          </Button><Button
            variant="ghost"
            size="sm"
            onclick={() => (secret = null)}
          >
            done
          </Button>
        </div>
      </div>
    </div>
  {/if}

  {#if !loaded}<p class="muted">Loading hooks…</p>
  {:else if off}
    <SettingsEmpty
      title="webhooks are off"
      description="Turn on the webhooks extension to receive events."
      action="open extensions"
      onclick={onopen && (() => onopen('extensions'))}
    />
  {:else}
    {#each groups as [session, list] (session)}
      <section
        class="group"
        aria-label={`Hooks waking ${sessionName(session)}`}
      >
        <div class="group-head">
          <h4>wakes {sessionName(session)}</h4>
          {#if permissions[session]}
            <label class="switch">
              its agent may manage hooks
              <Switch
                checked={permissions[session].agent_manage}
                disabled={busy === `permission:${session}`}
                onchange={(event) =>
                  setPermission(session, event.currentTarget.checked)}
              />
            </label>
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
                {#if hook.pending_count}<Badge tone="warning">
                    {hook.pending_count} waiting
                  </Badge>{/if}
                <span class="toggle">
                  <Switch
                    checked={value.enabled}
                    aria-label={`${value.enabled ? 'Turn off' : 'Turn on'} ${value.name}`}
                    disabled={busy === value.id}
                    onclick={(event) => {
                      event.preventDefault();
                      toggle(hook);
                    }}
                  />
                </span>
              </div>
              {#if hook.delivery_url}
                <div class="inline">
                  <code class="grow url">{hook.delivery_url}</code><Button
                    size="sm"
                    icon="copy"
                    onclick={() => copy(hook.delivery_url!, value.id)}
                  >
                    {copied === value.id ? 'copied' : 'copy URL'}
                  </Button>
                </div>
              {/if}
              {#if hook.deferral_reason}<p class="sub warn">
                  {hook.deferral_reason.detail}
                </p>{/if}
              {#if editing?.id === value.id}
                {@const draft = editing}
                <form
                  class="grid"
                  onsubmit={(event) => {
                    event.preventDefault();
                    saveEdit(hook);
                  }}
                >
                  {@render text(
                    'name',
                    '',
                    draft.name,
                    (name) => (draft.name = name),
                    64,
                  )}
                  {@render text(
                    'signature header',
                    '',
                    draft.header,
                    (header) => (draft.header = header),
                    64,
                  )}
                  {@render text(
                    'signature prefix',
                    '',
                    draft.prefix,
                    (prefix) => (draft.prefix = prefix),
                    32,
                  )}
                  <div class="actions">
                    <Button
                      variant="primary"
                      type="submit"
                      disabled={busy === value.id || !validName(draft.name)}
                    >
                      save
                    </Button><Button
                      variant="ghost"
                      onclick={() => (editing = null)}
                    >
                      cancel
                    </Button>
                  </div>
                </form>
              {:else}
                <p class="sub faint">
                  signed in <code>
                    {value.signature_header}
                  </code>{value.signature_prefix
                    ? ` as ${value.signature_prefix}…`
                    : ''}
                </p>
              {/if}
              {#if removing === value.id}
                <div class="confirm" role="group" aria-label="Confirm deletion">
                  <span>
                    delete {value.name}? Events already accepted are kept.
                  </span><Button
                    variant="danger"
                    solid
                    size="sm"
                    disabled={busy === value.id}
                    onclick={() => remove(hook)}
                  >
                    delete
                  </Button><Button
                    variant="ghost"
                    size="sm"
                    onclick={() => (removing = null)}
                  >
                    keep
                  </Button>
                </div>
              {:else if editing?.id !== value.id}
                <div class="actions">
                  <Button
                    size="sm"
                    onclick={() => deliveries(hook)}
                    aria-expanded={!!opened[value.id]}
                  >
                    recent events
                  </Button>
                  <Button
                    size="sm"
                    onclick={() => {
                      editing = {
                        id: value.id,
                        name: value.name,
                        header: value.signature_header,
                        prefix: value.signature_prefix,
                      };
                      removing = null;
                    }}
                  >
                    edit
                  </Button>
                  <Button
                    size="sm"
                    disabled={busy === value.id}
                    onclick={() => rotate(hook)}
                  >
                    new secret
                  </Button>
                  <Button
                    variant="danger"
                    size="sm"
                    onclick={() => {
                      removing = value.id;
                      editing = null;
                    }}
                  >
                    delete
                  </Button>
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
                        >
                          {delivery.delivered_at
                            ? `delivered ${when(delivery.delivered_at)}`
                            : delivery.deferral_reason
                              ? delivery.deferral_reason.detail
                              : 'waiting'}{delivery.attempts > 1
                            ? ` · ${delivery.attempts} tries`
                            : ''}
                        </span>
                      </li>{/each}
                  </ul>
                {/if}
              {/if}
            </li>
          {/each}
        </ul>
      </section>
    {:else}
      {#if !creating}<SettingsEmpty title="no hooks yet" />{/if}
    {/each}

    {#if creating}
      {@const draft = creating}
      <form
        class="grid new"
        aria-label="New hook"
        onsubmit={(event) => {
          event.preventDefault();
          create();
        }}
      >
        {@render text(
          'name',
          'letters, digits, - and _',
          draft.name,
          (name) => (draft.name = name),
          64,
          'e.g. github',
        )}
        <Field label="session it wakes">
          {#snippet control({ id })}
            <Select {id} bind:value={draft.session}>
              {#each sessions as session (session.id)}<option
                  value={session.id}
                >
                  {session.name || session.id.slice(0, 8)}
                </option>{/each}
            </Select>
          {/snippet}
        </Field>
        <Field label="secret" help="leave empty to generate one">
          {#snippet control({ id, describedby })}
            <Input
              {id}
              aria-describedby={describedby}
              type="password"
              bind:value={draft.secret}
              autocomplete="off"
              spellcheck="false"
              minlength={16}
            />
          {/snippet}
        </Field>
        {#if draft.advanced}
          {@render text(
            'signature header',
            '',
            draft.header,
            (header) => (draft.header = header),
            64,
            "the extension's default",
          )}
          {@render text(
            'signature prefix',
            '',
            draft.prefix,
            (prefix) => (draft.prefix = prefix),
            32,
            'e.g. sha256=',
          )}
        {:else}<div>
            <Button
              class="more"
              variant="ghost"
              size="sm"
              icon="chevron-right"
              onclick={() => (draft.advanced = true)}
            >
              signature header and prefix
            </Button>
          </div>{/if}
        <div class="actions">
          <Button
            variant="primary"
            type="submit"
            busy={busy === 'new'}
            disabled={busy === 'new' ||
              !validName(draft.name) ||
              !draft.session}
          >
            create hook
          </Button><Button variant="ghost" onclick={() => (creating = null)}>
            cancel
          </Button>
        </div>
      </form>
    {:else}
      <div class="actions">
        <Button
          icon="plus"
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
          disabled={!sessions.length}
        >
          new hook
        </Button>
      </div>
    {/if}
  {/if}
</SettingsPane>

<style>
  p,
  h4 {
    margin: 0;
  }
  .muted {
    color: var(--muted);
    line-height: 1.5;
  }
  h4 {
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .group {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    max-width: 520px;
  }
  .group-head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-4);
  }
  .cards {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .card {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    min-width: 0;
    padding: var(--space-6);
    overflow-wrap: anywhere;
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .card.off strong {
    color: var(--muted);
  }
  .head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3) var(--space-4);
  }
  .toggle {
    display: inline-flex;
    margin-inline-start: auto;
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
    padding: 0.1em 0.35em;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: var(--r-xs);
  }
  .url,
  .secret code {
    padding: 4px 8px;
    overflow-wrap: anywhere;
    background: var(--well);
    border-radius: var(--r-sm);
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3);
  }
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  .grow {
    flex: 1 1 220px;
    min-width: 0;
  }
  .grid {
    display: grid;
    gap: 22px;
    max-width: 320px;
  }
  .grid > .actions {
    gap: var(--space-4);
  }
  .grid :global(.more) {
    margin-inline-start: calc(-1 * var(--inset));
  }
  .switch {
    display: inline-flex;
    align-items: center;
    gap: var(--space-4);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
    cursor: pointer;
  }
  .confirm {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-3);
    color: var(--muted);
  }
  .events {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    margin: 0;
    padding: 0;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    list-style: none;
  }
  .events li {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-2) var(--space-5);
  }
  .alert {
    display: flex;
    gap: var(--space-5);
    padding: 10px 12px;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .alert > :global(.icon) {
    flex: none;
    margin-top: 1px;
    color: var(--danger);
  }
  .alert[data-tone='success'] {
    background: var(--success-soft);
  }
  .alert[data-tone='success'] > :global(.icon) {
    color: var(--success);
  }
  .alert .body {
    display: grid;
    flex: 1;
    gap: var(--space-3);
    min-width: 0;
  }
</style>
