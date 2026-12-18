<script lang="ts">
  import { SvelteMap } from 'svelte/reactivity';
  import SettingsPane from './SettingsPane.svelte';
  import {
    ApiError,
    models,
    patchSettingsGroup,
    readAuth,
    readSettingsGroup,
    clearAccountLimit,
    removeAccount,
    renameAccount,
    type Account,
    type Auth,
    type Model,
    type ProviderSettings,
    type ProviderSettingsPatch,
  } from '../api';
  import MenuButton from '../MenuButton.svelte';
  import { modelName } from '../ui/modelEffort';
  import AgentForm from './AgentForm.svelte';
  import {
    agentChange,
    agentDraft,
    fallbacksFor,
    type AgentDraft,
  } from './agent';
  import ConnectProvider from './ConnectProvider.svelte';
  import McpServersSection from './McpServersSection.svelte';
  import ProviderCard from './ProviderCard.svelte';
  import ProviderIcon, { iconFor } from './ProviderIcon.svelte';
  import SignInRow from './SignInRow.svelte';
  import {
    allLimited,
    clock,
    keyName,
    moved,
    rotationModes,
    rotationPatch,
    serviceRotation,
    signIns,
    signOutConsequence,
    status,
    type Rotation,
  } from './accounts';
  import { agentForms, generic, providerLabel, services } from './providers';

  // Accounts, grouped by the service they sign in to, then the ACP agents, API
  // keys and MCP servers. Rotation is shown and set per service (accounts.ts maps it onto
  // the daemon's profiles); profiles themselves, endpoints and protocols stay
  // under Advanced as the per-provider cards. The page owns the providers
  // settings group and its validator: every change is one conditional patch,
  // applied in order, and a change made elsewhere (412) reloads instead of
  // overwriting.
  let {
    active = true,
    onopen,
  }: { active?: boolean; onopen?: (section: string) => void } = $props();

  let base = $state.raw<{ etag: string; value: ProviderSettings } | null>(null);
  let auth = $state.raw<Auth | null>(null);
  const catalogs = new SvelteMap<string, { models?: Model[] | null }>();
  const opened = new SvelteMap<string, boolean>();
  let problem = $state('');
  let notice = $state('');
  let now = $state(Date.now());
  let queue: Promise<unknown> = Promise.resolve();

  /** A sign-in in progress, in its service's group; `again` keeps that account's place. */
  let adding = $state<{ extension: string; again?: string } | null>(null);
  /** The key/endpoint wizard: in the API keys group, or under Advanced with sign-ins too. */
  let connecting = $state<{
    where: 'keys' | 'agents' | 'advanced';
    option?: string | null;
    preset: {
      extension: string;
      account: string;
      endpoint?: string | null;
    } | null;
  } | null>(null);
  let editingAgent = $state<{
    name: string;
    draft: AgentDraft;
    model: string;
  } | null>(null);
  let removingAgent = $state<string | null>(null);
  let addMcp = $state(false);
  let menus = $state<Record<string, boolean>>({});
  let confirming = $state<string | null>(null);
  let renaming = $state<{ id: string; value: string } | null>(null);
  let busy = $state(false);
  let advancedOpen = $state(false);

  $effect(() => {
    if (!active) return;
    load();
    now = Date.now();
    const tick = setInterval(() => (now = Date.now()), 30_000);
    return () => clearInterval(tick);
  });

  const message = (error: unknown) =>
    error instanceof Error ? error.message : String(error);

  async function load() {
    try {
      const [settings, accounts] = await Promise.all([
        readSettingsGroup<ProviderSettings>('providers'),
        readAuth(),
      ]);
      catalogs.clear();
      base = settings;
      auth = accounts;
    } catch (error) {
      problem = message(error);
    }
  }

  /** After a sign-in or sign-out: the daemon may have made, joined or emptied profiles too. */
  async function reloadAuth() {
    try {
      auth = await readAuth();
    } catch (error) {
      problem = message(error);
    }
    try {
      base = await readSettingsGroup<ProviderSettings>('providers');
      catalogs.clear();
    } catch {
      /* keep what is shown */
    }
  }

  /** One change, after any still saving, against the newest validator. */
  function save(patch: ProviderSettingsPatch): Promise<boolean> {
    const run = queue.then(async () => {
      if (!base) return false;
      problem = '';
      notice = '';
      try {
        const saved = await patchSettingsGroup<ProviderSettings>(
          'providers',
          base.etag,
          patch,
        );
        base = { etag: saved.etag, value: saved.value };
        if (saved.warnings.length) notice = saved.warnings.join(' ');
        for (const [name, change] of Object.entries(patch.profiles ?? {}))
          if (
            !change ||
            'endpoint' in change ||
            'extension' in change ||
            'api_key' in change ||
            'agent' in change
          )
            catalogs.delete(name);
        for (const [from, to] of Object.entries(patch.renames ?? {})) {
          catalogs.delete(from);
          catalogs.delete(to);
        }
        if (patch.renames || patch.profiles)
          auth = await readAuth().catch(() => auth);
        return true;
      } catch (error) {
        if (error instanceof ApiError && error.status === 412) {
          await load();
          problem =
            'Account settings changed elsewhere; this page now shows them as they are. Nothing was overwritten.';
        } else problem = message(error);
        return false;
      }
    });
    queue = run.catch(() => {});
    return run;
  }

  async function accountAction(run: () => Promise<unknown>) {
    busy = true;
    problem = '';
    try {
      await run();
    } catch (error) {
      problem = message(error);
    } finally {
      await reloadAuth();
      busy = false;
    }
  }

  const profiles = $derived(base?.value.profiles ?? {});
  const accounts = $derived(auth?.accounts ?? []);
  const modelLogins = $derived(
    (auth?.providers ?? []).filter(
      (provider) =>
        provider.kind === 'model' &&
        provider.flows.some((flow) => flow === 'browser' || flow === 'manual'),
    ),
  );
  const loginFor = (extension: string) =>
    modelLogins.find((provider) => provider.id === extension);
  const serviceLabel = (id: string) => providerLabel(id, loginFor(id)?.label);
  const leading = services.map((service) => service.extension);
  // The main three first, then any other sign-in service by name.
  const known = $derived([
    ...leading,
    ...[
      ...new Set([
        ...modelLogins.map((provider) => provider.id),
        ...accounts
          .filter((account) => account.kind === 'model')
          .map((account) => account.provider),
      ]),
    ]
      .filter((id) => !leading.includes(id))
      .sort((a, b) => serviceLabel(a).localeCompare(serviceLabel(b))),
  ]);
  const groups = $derived(
    known.filter(
      (extension) =>
        signIns(extension, accounts).length || adding?.extension === extension,
    ),
  );
  const unconnected = $derived(
    known.filter(
      (extension) => !groups.includes(extension) && loginFor(extension),
    ),
  );
  const keys = $derived(accounts.filter((account) => account.kind === 'key'));
  // Setups answering with a key saved on themselves: no account, but a key all the same.
  const keyedSetups = $derived(
    Object.keys(profiles)
      .filter(
        (name) =>
          profiles[name].has_key &&
          !profiles[name].account_id &&
          !profiles[name].account_ids?.length,
      )
      .sort(),
  );
  const agentSetups = $derived(
    Object.keys(profiles)
      .filter((name) => !!profiles[name].agent)
      .sort(),
  );
  const hasAntigravity = $derived(
    agentSetups.some((name) => profiles[name].agent?.flavor === 'antigravity'),
  );
  // The group's mark is Gemini's while every agent in it is Antigravity.
  const agentMark = $derived(
    agentSetups.length &&
      agentSetups.every(
        (name) => profiles[name].agent?.flavor === 'antigravity',
      )
      ? 'antigravity'
      : 'acp',
  );
  const showAgents = $derived(
    !!agentSetups.length || connecting?.where === 'agents',
  );
  const showKeys = $derived(
    !!keys.length || !!keyedSetups.length || connecting?.where === 'keys',
  );
  const firstRun = $derived(
    !!base &&
      !!auth &&
      !accounts.some((account) => account.kind !== 'service') &&
      !Object.keys(profiles).length &&
      !adding &&
      !connecting &&
      !addMcp,
  );
  const antigravity = agentForms.find((option) => option.id === 'agy')!;
  const blurb = (extension: string) =>
    services.find((service) => service.extension === extension)?.blurb ??
    loginFor(extension)?.detail ??
    '';

  /** Whether a service has a ready account: where to send someone whose service is all limited. */
  const ready = (extension: string) =>
    signIns(extension, accounts).some(
      (account) => status(account, now).kind === 'ready',
    );

  function setRotation(extension: string, order: string[], mode: Rotation) {
    if (!base) return;
    const patch = rotationPatch(extension, base.value, order, mode);
    if (patch.profiles) save(patch);
  }

  function rename() {
    if (!renaming || !renaming.value.trim()) return;
    const { id, value } = renaming;
    accountAction(async () => {
      await renameAccount(id, value.trim());
      renaming = null;
    });
  }

  function signOut(account: Account) {
    accountAction(async () => {
      await removeAccount(account.id);
      confirming = null;
    });
  }

  function clearLimit(account: Account) {
    accountAction(() => clearAccountLimit(account.id));
  }

  function act(account: Account, run: () => void) {
    menus[account.id] = false;
    run();
  }

  // Advanced: the per-provider cards, one per extension a setup uses, plus
  // model sign-ins nothing uses yet.
  const cards = $derived.by(() => {
    const out = new Map<string, string[]>();
    for (const [name, profile] of Object.entries(profiles))
      out.set(
        profile.extension,
        [...(out.get(profile.extension) ?? []), name].sort(),
      );
    for (const account of accounts)
      if (account.kind !== 'service' && !out.has(account.provider))
        out.set(account.provider, []);
    const preferred = base?.value.default_profile
      ? profiles[base.value.default_profile]?.extension
      : undefined;
    return [...out.entries()].sort(([a], [b]) =>
      a === preferred
        ? -1
        : b === preferred
          ? 1
          : providerLabel(a).localeCompare(providerLabel(b)),
    );
  });

  function optionLabel(name: string): string {
    const profile = profiles[name];
    if (profile.agent?.flavor === 'antigravity')
      return `Antigravity · ${profile.model}`;
    const siblings = Object.values(profiles).filter(
      (other) => other.extension === profile.extension,
    ).length;
    return siblings > 1 || generic(profile.extension)
      ? `${serviceLabel(profile.extension)} · ${name}`
      : `${serviceLabel(profile.extension)} · ${profile.model}`;
  }

  async function fetchModels(name: string) {
    const request = {};
    catalogs.set(name, request);
    const list = await models(name).catch(() => null);
    if (catalogs.get(name) === request) catalogs.set(name, { models: list });
  }

  function toggle(extension: string) {
    opened.set(extension, !opened.get(extension));
  }
  // A setup made or renamed while its card is open needs its model list.
  $effect(() => {
    for (const [extension, setups] of cards)
      if (opened.get(extension))
        for (const name of setups) if (!catalogs.has(name)) fetchModels(name);
  });

  function editSetup(name: string) {
    const extension = profiles[name].extension;
    advancedOpen = true;
    if (!opened.get(extension)) toggle(extension);
  }

  function startEditAgent(name: string) {
    const profile = profiles[name];
    if (!profile?.agent) return;
    removingAgent = null;
    editingAgent = {
      name,
      draft: agentDraft(profile.agent),
      model: profile.model,
    };
  }

  async function saveAgentEdit() {
    if (!editingAgent) return;
    const { name, draft, model } = editingAgent;
    const change = agentChange(draft);
    if (typeof change === 'string') {
      problem = change;
      return;
    }
    if (!model.trim()) {
      problem = 'enter a starting model';
      return;
    }
    busy = true;
    const ok = await save({
      profiles: { [name]: { agent: change, model: model.trim() } },
    });
    busy = false;
    if (ok) editingAgent = null;
  }

  async function removeAgentSetup(name: string) {
    busy = true;
    const ok = await save({
      profiles: { [name]: null },
      ...(base?.value.default_profile === name
        ? { default_profile: null }
        : {}),
    });
    busy = false;
    if (ok) {
      removingAgent = null;
      if (editingAgent?.name === name) editingAgent = null;
    }
  }
</script>

{#snippet keyMark()}<svg
    viewBox="0 0 24 24"
    width="18"
    height="18"
    fill="none"
    stroke="currentColor"
    stroke-width="1.8"
    stroke-linecap="round"
    stroke-linejoin="round"
    aria-hidden="true"
  >
    <circle cx="8" cy="15" r="4" /><path
      d="M10.8 12.2 20 3M16 7l3 3M14 9l2 2"
    />
  </svg>{/snippet}

{#snippet dots()}<span aria-hidden="true">•••</span>{/snippet}

{#snippet accountRow(
  account: Account,
  position: number,
  order: string[],
  mode: Rotation,
)}
  {@const state = status(account, now)}
  {@const login = account.kind === 'model' ? loginFor(account.provider) : null}
  {@const rotating = order.length > 1}
  {@const env = account.source === 'env'}
  <li class="account" aria-label={account.label}>
    {#if renaming?.id === account.id}
      <form
        class="rename"
        onsubmit={(event) => {
          event.preventDefault();
          rename();
        }}
      >
        <label class="grow">
          <span class="sr">new name for {account.label}</span><input
            bind:value={renaming.value}
            maxlength="120"
            {@attach (node) => node.select()}
          />
        </label>
        <button
          class="primary"
          type="submit"
          disabled={busy || !renaming.value.trim()}
        >
          save
        </button><button type="button" onclick={() => (renaming = null)}>
          cancel
        </button>
      </form>
    {:else}
      <div class="line">
        {#if rotating}<span class="rank" aria-label={`number ${position + 1}`}>
            {position + 1}
          </span>{/if}
        {#if account.kind === 'key'}<ProviderIcon
            name={iconFor({
              extension: account.provider,
              endpoint: account.endpoint,
            })}
            label={keyName(account)}
            size={14}
          />{/if}
        <span class="who">
          <strong>{account.label}</strong>{#if account.plan}<span class="tag">
              {account.plan}
            </span>{:else if account.kind === 'key' && keyName(account).toLowerCase() !== account.label.toLowerCase()}<span
              class="tag"
            >
              {keyName(account)}
            </span>{/if}{#if env}<span class="tag">from environment</span>{/if}
        </span>
        {#if state.kind === 'sign-in' && login && adding?.again !== account.id}<button
            class="primary small"
            onclick={() =>
              (adding = { extension: account.provider, again: account.id })}
          >
            sign in again
          </button>{/if}
        <span
          class="state {state.kind}"
          class:fixable={state.kind === 'sign-in' &&
            !!login &&
            adding?.again !== account.id}
        >
          {state.text}
        </span>
        {#if state.kind === 'limited'}<button
            class="small lift"
            disabled={busy}
            aria-label={`Clear the limit on ${account.label}`}
            title="Try this account again now, if the provider lifted its limit early"
            onclick={() => clearLimit(account)}
          >
            clear
          </button>{/if}
        {#if !env}
          <MenuButton
            label={`Actions for ${account.label}`}
            icon={dots}
            bind:open={
              () => menus[account.id] ?? false,
              (open) => (menus[account.id] = open)
            }
          >
            {#if rotating && position > 0}<li>
                <button
                  onclick={() =>
                    act(account, () =>
                      setRotation(
                        account.provider,
                        moved(order, account.id, -1),
                        mode,
                      ),
                    )}
                >
                  move up
                </button>
              </li>{/if}
            {#if rotating && position < order.length - 1}<li>
                <button
                  onclick={() =>
                    act(account, () =>
                      setRotation(
                        account.provider,
                        moved(order, account.id, 1),
                        mode,
                      ),
                    )}
                >
                  move down
                </button>
              </li>{/if}
            <li>
              <button
                onclick={() =>
                  act(
                    account,
                    () => (renaming = { id: account.id, value: account.label }),
                  )}
              >
                rename
              </button>
            </li>
            {#if login}<li>
                <button
                  onclick={() =>
                    act(
                      account,
                      () =>
                        (adding = {
                          extension: account.provider,
                          again: account.id,
                        }),
                    )}
                >
                  sign in again
                </button>
              </li>{/if}
            <li>
              <button
                class="danger"
                onclick={() => act(account, () => (confirming = account.id))}
              >
                sign out…
              </button>
            </li>
          </MenuButton>
        {/if}
      </div>
    {/if}
    {#if confirming === account.id}
      <div class="confirm" role="group" aria-label="Confirm sign-out">
        <p>
          <strong>sign out {account.label}?</strong>
          {signOutConsequence(account, accounts)}
        </p>
        <div class="actions">
          <button
            class="danger-fill"
            disabled={busy}
            onclick={() => signOut(account)}
          >
            sign out
          </button><button onclick={() => (confirming = null)}>keep</button>
        </div>
      </div>
    {/if}
    {#if adding?.again === account.id && login}
      <SignInRow
        provider={login}
        title={`Finish signing in to ${serviceLabel(account.provider)} in your browser`}
        hint={`${account.label} keeps its place.`}
        ondone={async () => {
          adding = null;
          await reloadAuth();
        }}
        oncancel={() => (adding = null)}
      />
    {/if}
  </li>
{/snippet}

<SettingsPane>
  {#if notice}<div class="banner" role="status">{notice}</div>{/if}
  {#if problem}<div class="banner bad" role="alert">{problem}</div>{/if}

  {#if !base || !auth}<p class="muted">loading accounts…</p>
  {:else if firstRun}
    <div class="first">
      <h3>connect a provider</h3>
      <div class="big">
        {#each unconnected as extension (extension)}
          {@const label = serviceLabel(extension)}
          <button onclick={() => (adding = { extension })}>
            <ProviderIcon name={iconFor({ extension })} {label} size={22} />
            <span class="text">
              <strong>{label}</strong>
              {#if blurb(extension)}<span>{blurb(extension)}</span>{/if}
            </span>
          </button>
        {/each}
        <button
          onclick={() =>
            (connecting = { where: 'agents', option: 'agy', preset: null })}
        >
          <ProviderIcon
            name="antigravity"
            label={antigravity.label}
            size={22}
          />
          <span class="text">
            <strong>{antigravity.label}</strong>
            <span>{antigravity.detail}</span>
          </span>
        </button>
      </div>
      <div class="first-more">
        <button
          onclick={() =>
            (connecting = { where: 'agents', option: 'acp', preset: null })}
        >
          <ProviderIcon name="acp" label="Other ACP agent" size={14} bare />
          other ACP agent
        </button>
        <button onclick={() => (connecting = { where: 'keys', preset: null })}>
          {@render keyMark()} API key or endpoint
        </button>
        <button onclick={() => (addMcp = true)}>
          <ProviderIcon name="mcp" label="MCP servers" size={14} bare />
          add an MCP server
        </button>
      </div>
    </div>
  {:else}
    {#each groups as extension (extension)}
      {@const label = serviceLabel(extension)}
      {@const rotation = serviceRotation(extension, base.value, accounts)}
      {@const order = rotation.order.map((account) => account.id)}
      {@const rotating = order.length > 1}
      {@const settable = !!rotationPatch(
        extension,
        base.value,
        order,
        'failover',
      ).profiles}
      {@const back = allLimited(rotation.order, now)}
      {@const login = loginFor(extension)}
      {@const elsewhere = groups.find(
        (other) => other !== extension && ready(other),
      )}
      <section class="service" aria-label={label}>
        <header class="head">
          <ProviderIcon name={iconFor({ extension })} {label} size={18} />
          <div class="title">
            <h3>{label}</h3>
            {#if blurb(extension)}<p class="blurb">{blurb(extension)}</p>{/if}
          </div>
          {#if rotating}
            <div
              class="segments"
              role="group"
              aria-label={`How ${label} uses its accounts`}
            >
              {#each rotationModes as mode (mode.id)}<button
                  aria-pressed={rotation.mode === mode.id}
                  disabled={!settable}
                  title={settable
                    ? mode.detail
                    : 'Every setup of this service picks its own account; change it under Advanced'}
                  onclick={() =>
                    rotation.mode !== mode.id &&
                    setRotation(extension, order, mode.id)}
                >
                  {mode.label}
                </button>{/each}
            </div>
          {/if}
        </header>
        {#if rotating}<p class="mode">
            {rotationModes.find((mode) => mode.id === rotation.mode)?.detail}.
          </p>{/if}
        {#if back}
          <div class="banner warn" role="status">
            All {label} accounts are limited. The first one is back at
            <strong>{clock(back, now)}</strong>.
            {#if elsewhere}Until then, pick a {serviceLabel(elsewhere)} model in
              <code>/model</code>.{:else}Sessions on {label} wait until then, or pick
              another service's model in <code>/model</code>.{/if}
          </div>
        {/if}
        <ol class="accounts">
          {#each rotation.order as account, position (account.id)}
            {@render accountRow(account, position, order, rotation.mode)}
          {/each}
        </ol>
        {#if adding?.extension === extension && !adding.again && login}
          <SignInRow
            provider={login}
            title={`Finish signing in to ${label} in your browser`}
            hint={order.length
              ? `It joins as #${order.length + 1}.`
              : 'Your browser opened the sign-in page.'}
            ondone={async () => {
              adding = null;
              await reloadAuth();
            }}
            oncancel={() => (adding = null)}
          />
        {:else if login}
          <button
            class="add"
            disabled={!!adding}
            onclick={() => (adding = { extension })}
          >
            + add another {label} account
          </button>
        {/if}
      </section>
    {/each}

    {#if showAgents}
      <section class="service" aria-label="ACP agents">
        <header class="head">
          <ProviderIcon name={agentMark} label="ACP agents" size={18} />
          <div class="title">
            <h3>ACP agents</h3>
            <p class="blurb">
              Coding agents such as Antigravity, with their own sign-in and
              models
            </p>
          </div>
        </header>
        {#if agentSetups.length}
          <ol class="accounts">
            {#each agentSetups as name (name)}
              {@const profile = profiles[name]}
              {@const agent = profile.agent!}
              {@const isAntigravity = agent.flavor === 'antigravity'}
              {@const title =
                isAntigravity && name === 'agy' ? 'Antigravity' : name}
              {@const isDefault = base.value.default_profile === name}
              <li class="account" aria-label={title}>
                <div class="line">
                  <ProviderIcon
                    name={iconFor({ extension: 'acp', flavor: agent.flavor })}
                    label={title}
                    size={16}
                    bare
                  />
                  <span class="who">
                    <strong>{title}</strong>
                    {#if isAntigravity && name !== 'agy'}<span class="tag">
                        Antigravity
                      </span>{/if}
                    {#if isDefault}<span class="tag accent">default</span>{/if}
                    <span class="tag">{modelName({ id: profile.model })}</span>
                    {#if agent.command.length}<code>
                        {agent.command.join(' ')}
                      </code>{/if}
                  </span>
                  <span class="actions">
                    <button
                      class="small"
                      disabled={busy}
                      onclick={() =>
                        editingAgent?.name === name
                          ? (editingAgent = null)
                          : startEditAgent(name)}
                    >
                      {editingAgent?.name === name ? 'close' : 'edit'}
                    </button>
                    <button
                      class="small"
                      disabled={busy}
                      onclick={() => {
                        editingAgent = null;
                        removingAgent = removingAgent === name ? null : name;
                      }}
                    >
                      remove
                    </button>
                  </span>
                </div>
                {#if editingAgent?.name === name}
                  <form
                    class="agent-edit"
                    onsubmit={(event) => {
                      event.preventDefault();
                      saveAgentEdit();
                    }}
                  >
                    <label>
                      <span>starting model</span>
                      <input
                        bind:value={editingAgent.model}
                        spellcheck="false"
                        required
                      />
                    </label>
                    <AgentForm
                      bind:draft={editingAgent.draft}
                      fallbacks={fallbacksFor(profiles, name)}
                      editing
                    />
                    <div class="actions">
                      <button class="primary" type="submit" disabled={busy}>
                        save changes
                      </button>
                      <button
                        type="button"
                        onclick={() => (editingAgent = null)}
                      >
                        cancel
                      </button>
                    </div>
                  </form>
                {:else if removingAgent === name}
                  <div
                    class="confirm"
                    role="group"
                    aria-label="Confirm removing ACP agent"
                  >
                    <p>
                      <strong>Remove {title}?</strong> Sessions keep their history.
                    </p>
                    <div class="actions">
                      <button
                        class="danger-fill"
                        disabled={busy}
                        onclick={() => removeAgentSetup(name)}
                      >
                        remove
                      </button>
                      <button onclick={() => (removingAgent = null)}>
                        keep
                      </button>
                    </div>
                  </div>
                {/if}
              </li>
            {/each}
          </ol>
        {/if}
        {#if connecting?.where === 'agents'}
          {#key connecting.option ?? 'choose'}
            <ConnectProvider
              providers={auth.providers}
              settings={base.value}
              {save}
              {reloadAuth}
              agentsOnly
              startOption={connecting.option ?? null}
              preset={null}
              onclose={() => (connecting = null)}
            />
          {/key}
        {:else}
          <div class="actions">
            {#if !hasAntigravity}
              <button
                class="add"
                onclick={() =>
                  (connecting = {
                    where: 'agents',
                    option: 'agy',
                    preset: null,
                  })}
              >
                <ProviderIcon
                  name="antigravity"
                  label="Antigravity"
                  size={14}
                  bare
                />
                add Antigravity
              </button>
            {/if}
            <button
              class="add"
              onclick={() =>
                (connecting = {
                  where: 'agents',
                  option: hasAntigravity ? null : 'acp',
                  preset: null,
                })}
            >
              + add {agentSetups.length ? 'another' : 'an'} ACP agent
            </button>
          </div>
        {/if}
      </section>
    {/if}

    {#if showKeys}
      <section class="service" aria-label="API keys">
        <header class="head">
          <span class="key-mark">{@render keyMark()}</span>
          <div class="title">
            <h3>API keys</h3>
            <p class="blurb">
              OpenRouter, Mistral, Bedrock, any compatible URL
            </p>
          </div>
        </header>
        <ol class="accounts">
          {#each keys as account (account.id)}
            {@render accountRow(account, 0, [], 'failover')}
          {/each}
          {#each keyedSetups as name (name)}
            {@const profile = profiles[name]}
            <li class="account" aria-label={name}>
              <div class="line">
                <ProviderIcon
                  name={iconFor({
                    extension: profile.extension,
                    endpoint: profile.endpoint,
                  })}
                  label={name}
                  size={14}
                />
                <span class="who">
                  <strong>{name}</strong><span class="tag">
                    {providerLabel(profile.extension)}
                  </span><span class="faint">key saved on this setup</span>
                </span>
                <button class="small" onclick={() => editSetup(name)}>
                  edit
                </button>
              </div>
            </li>
          {/each}
        </ol>
        {#if connecting?.where === 'keys'}
          <ConnectProvider
            providers={auth.providers}
            settings={base.value}
            {save}
            {reloadAuth}
            keysOnly
            preset={null}
            onclose={() => (connecting = null)}
          />
        {:else}
          <button
            class="add"
            onclick={() => (connecting = { where: 'keys', preset: null })}
          >
            + add a key
          </button>
        {/if}
      </section>
    {/if}

    <McpServersSection
      {active}
      startAdding={addMcp}
      {onopen}
      onaddclose={() => (addMcp = false)}
    />

    {#if unconnected.length || !showKeys || !showAgents}
      <section class="more" aria-label="Not connected">
        <h4>not connected</h4>
        <div class="actions">
          {#each unconnected as extension (extension)}<button
              disabled={!!adding}
              aria-label={`sign in to ${serviceLabel(extension)}`}
              onclick={() => (adding = { extension })}
            >
              <ProviderIcon
                name={iconFor({ extension })}
                label={serviceLabel(extension)}
                size={14}
                bare
              />
              {serviceLabel(extension)}
            </button>{/each}
          {#if !showAgents}
            <button
              onclick={() =>
                (connecting = { where: 'agents', option: 'agy', preset: null })}
            >
              <ProviderIcon
                name="antigravity"
                label="Antigravity"
                size={14}
                bare
              />
              Antigravity
            </button>
            <button
              onclick={() =>
                (connecting = { where: 'agents', option: 'acp', preset: null })}
            >
              <ProviderIcon name="acp" label="Other ACP agent" size={14} bare />
              other ACP agent
            </button>
          {/if}
          {#if !showKeys}<button
              onclick={() => (connecting = { where: 'keys', preset: null })}
            >
              {@render keyMark()} API key
            </button>{/if}
        </div>
      </section>
    {/if}

    {#if Object.keys(profiles).length}
      <div class="start">
        <label>
          <span>new sessions start on</span>
          <select
            value={base.value.default_profile ?? ''}
            onchange={(event) =>
              save({ default_profile: event.currentTarget.value || null })}
          >
            {#if !base.value.default_profile}<option value="">
                nothing chosen
              </option>{/if}
            {#each Object.keys(profiles).sort() as name (name)}<option
                value={name}
              >
                {optionLabel(name)}
              </option>{/each}
          </select>
        </label>
        <p class="hint">
          Any session can switch with <code>/model</code>.
        </p>
      </div>
    {/if}
  {/if}

  {#if base && auth}
    <details class="advanced" bind:open={advancedOpen}>
      <summary>
        advanced <span class="faint">endpoints, protocols, named setups</span>
      </summary>
      <div class="advanced-body">
        <p class="hint">
          Each setup is a named way to reach a provider: its endpoint, protocol,
          model and reasoning, and which accounts it uses. A setup pinned to one
          account here keeps it whatever its service's rotation says.
        </p>
        {#if connecting?.where === 'advanced'}
          <ConnectProvider
            providers={auth.providers}
            settings={base.value}
            {save}
            {reloadAuth}
            preset={connecting.preset}
            onclose={() => (connecting = null)}
          />
        {/if}
        <div class="cards">
          {#each cards as [extension, setups] (extension)}
            <ProviderCard
              {extension}
              {setups}
              settings={base.value}
              {accounts}
              login={loginFor(extension)}
              {catalogs}
              open={!!opened.get(extension)}
              ontoggle={() => toggle(extension)}
              {save}
              {reloadAuth}
              onproblem={(text) => (problem = text)}
              onsetup={(account, endpoint) => {
                connecting = {
                  where: 'advanced',
                  preset: { extension, account, endpoint },
                };
              }}
            />
          {:else}
            <p class="hint">No setups yet.</p>
          {/each}
        </div>
        {#if connecting?.where !== 'advanced'}<div class="actions">
            <button
              onclick={() => (connecting = { where: 'advanced', preset: null })}
            >
              connect a provider
            </button>
          </div>{/if}
      </div>
    </details>
  {/if}
</SettingsPane>

<style>
  p {
    margin: 0;
  }
  .muted {
    color: var(--muted);
    line-height: 1.5;
  }
  .faint {
    color: var(--faint);
  }
  .hint {
    color: var(--faint);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.5;
  }
  .sr {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  code {
    font-family: var(--mono, ui-monospace, monospace);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    padding: 1px 4px;
    border-radius: 4px;
    background: var(--field);
  }
  h3 {
    margin: 0;
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  h4 {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .grow {
    flex: 1;
    min-width: 0;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 6px;
  }
  .banner {
    padding: 10px 12px;
    border: 1px solid var(--selected);
    border-radius: 8px;
    line-height: 1.5;
  }
  .bad {
    border-color: var(--danger);
  }
  .banner.warn {
    border-color: color-mix(in oklab, var(--danger) 45%, var(--selected));
    background: color-mix(in oklab, var(--danger) 6%, transparent);
  }

  /* one service: its mark, name and models, how it rotates, its accounts */
  .service {
    display: flex;
    flex-direction: column;
    gap: 10px;
    padding: 14px;
    border: 1px solid var(--selected);
    border-radius: 10px;
    background: var(--surface);
    min-width: 0;
  }
  .head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 10px 12px;
  }
  .title {
    flex: 1 1 160px;
    min-width: 0;
  }
  .blurb {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    margin-top: 2px;
  }
  .key-mark {
    flex: none;
    display: inline-grid;
    place-items: center;
    width: 28px;
    height: 28px;
    border-radius: 8px;
    background: var(--field);
  }
  .segments {
    display: inline-flex;
    padding: 2px;
    gap: 2px;
    border-radius: 8px;
    background: var(--field);
  }
  .segments button {
    border: 0;
    background: none;
    padding: 5px 10px;
    border-radius: 6px;
    color: var(--muted);
    white-space: nowrap;
  }
  .segments button[aria-pressed='true'] {
    background: var(--surface);
    color: var(--text);
    font-weight: var(--weight-strong);
    box-shadow: 0 0 0 1px var(--selected);
  }
  .segments button:not(:disabled):hover {
    color: var(--text);
  }
  .mode {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    margin-top: -4px;
  }
  .accounts {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
  }
  .account {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 8px 0;
    border-top: 1px solid var(--selected);
    min-width: 0;
  }
  .account:first-child {
    border-top: 0;
    padding-top: 2px;
  }
  .line {
    display: flex;
    align-items: center;
    gap: 10px;
    min-width: 0;
  }
  .rank {
    flex: none;
    display: grid;
    place-items: center;
    width: 22px;
    height: 22px;
    border-radius: 50%;
    background: var(--open-tint);
    color: var(--accent);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-strong);
    font-variant-numeric: tabular-nums;
  }
  .who {
    flex: 1;
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    gap: 4px 8px;
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .who strong {
    font-weight: var(--weight-strong);
  }
  .tag {
    padding: 1px 6px;
    border-radius: 4px;
    background: var(--field);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .tag.accent {
    background: var(--open-tint);
    color: var(--accent);
    font-weight: var(--weight-strong);
  }
  .agent-edit {
    display: flex;
    flex-direction: column;
    gap: 10px;
    padding: 10px 12px;
    border: 1px solid var(--selected);
    border-radius: 8px;
    background: color-mix(in oklab, var(--field) 45%, var(--surface));
  }
  .agent-edit > label {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }
  .agent-edit > label > span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .state {
    flex: none;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
  }
  .state.limited {
    color: color-mix(in oklab, var(--danger) 60%, var(--muted));
  }
  .state.sign-in {
    color: var(--danger);
  }
  .rename {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
  }
  .rename label {
    display: flex;
    flex: 1 1 200px;
  }
  .rename input {
    flex: 1;
  }
  .confirm {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 10px 12px;
    border: 1px solid var(--danger);
    border-radius: 8px;
    line-height: 1.5;
  }
  .confirm p {
    color: var(--muted);
  }
  .confirm strong {
    color: var(--text);
    margin-right: 4px;
  }
  .add {
    align-self: flex-start;
    gap: 6px;
    border-style: dashed;
    background: none;
    color: var(--muted);
  }
  .add:not(:disabled):hover {
    color: var(--text);
    border-color: var(--accent);
  }

  .more {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding-top: 4px;
  }
  .more .actions button {
    gap: 8px;
  }
  .first {
    display: flex;
    flex-direction: column;
    align-items: flex-start;
    gap: 8px;
    padding: 22px;
    border: 1px dashed var(--selected);
    border-radius: 10px;
  }
  .first h3 {
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  .first-more {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
    padding-top: 4px;
  }
  .first-more button {
    gap: 7px;
    color: var(--muted);
    background: none;
  }
  .first-more button:hover {
    color: var(--text);
    border-color: var(--accent);
  }
  .big {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(190px, 1fr));
    gap: 8px;
    width: 100%;
    margin: 8px 0 4px;
  }
  .big button {
    gap: 12px;
    padding: 12px 14px;
    border-radius: 10px;
    text-align: left;
    align-items: center;
  }
  .big button:hover {
    border-color: var(--accent);
  }
  .text {
    display: flex;
    flex-direction: column;
    gap: 2px;
    min-width: 0;
  }
  .text > span {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }

  .start {
    display: flex;
    flex-direction: column;
    gap: 6px;
    padding-top: 6px;
    border-top: 1px solid var(--selected);
  }
  .start label {
    display: flex;
    flex-direction: column;
    gap: 4px;
    max-width: 420px;
  }
  .start label > span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }

  .advanced {
    border-top: 1px solid var(--selected);
    padding-top: 10px;
  }
  .advanced summary {
    cursor: pointer;
    font-weight: var(--weight-strong);
    padding: 4px 0;
    width: fit-content;
  }
  .advanced summary .faint {
    font-weight: var(--weight-regular);
    margin-left: 6px;
  }
  .advanced summary:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
    border-radius: 4px;
  }
  .advanced-body {
    display: flex;
    flex-direction: column;
    gap: 12px;
    padding-top: 10px;
  }
  .cards {
    display: flex;
    flex-direction: column;
    gap: 10px;
  }

  button,
  select,
  input {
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
  select:focus-visible,
  input:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .small {
    padding: 3px 8px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .primary {
    background: var(--accent);
    color: var(--surface);
    border-color: var(--accent);
  }
  .danger-fill {
    background: var(--danger);
    color: var(--surface);
    border-color: var(--danger);
  }
  .link {
    padding: 0;
    border: 0;
    background: none;
    color: var(--accent);
    text-decoration: underline;
    text-underline-offset: 2px;
  }
  /* MenuButton's list: a few short actions */
  .account :global(.list) {
    width: 190px;
  }
  .account :global(li > button.danger) {
    color: var(--danger);
  }
  button,
  .segments button {
    transition:
      background-color 100ms ease,
      color 100ms ease,
      border-color 100ms ease;
  }
  @media (prefers-reduced-motion: reduce) {
    button,
    .segments button {
      transition: none;
    }
  }
  @container settings (max-width: 520px) {
    .service {
      padding: 12px;
    }
    .segments {
      width: 100%;
    }
    .segments button {
      flex: 1;
      justify-content: center;
      padding: 6px 4px;
    }
    /* A long status and its clear button take a line of their own. */
    .line {
      gap: 8px;
      flex-wrap: wrap;
    }
    .who {
      flex-basis: 8em;
    }
    .state,
    .lift {
      margin-left: auto;
    }
    .state {
      white-space: normal;
      text-align: right;
    }
    /* Sign in again says it already. */
    .state.fixable {
      display: none;
    }
  }
  @media (max-width: 760px) {
    select,
    input {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
</style>
