<script lang="ts">
  import {
    clearAccountLimit,
    removeAccount,
    renameAccount,
    saveKeyAccount,
    type Account,
    type LoginProvider,
    type Model,
    type ProviderSettings,
    type ProviderSettingsPatch,
  } from '../api';
  import {
    effortChoices,
    effortName,
    modelName,
    profileOverride,
  } from '../ui/modelEffort';
  import AgentForm from './AgentForm.svelte';
  import {
    agentChange,
    agentDraft,
    fallbacksFor,
    type AgentDraft,
  } from './agent';
  import SignIn from './SignIn.svelte';
  import ProviderIcon, { iconFor } from './ProviderIcon.svelte';
  import {
    accountsFor,
    accountUse,
    automatic,
    freeName,
    generic,
    keyAccountExtensions,
    providerLabel,
    validName,
    type Profile,
  } from './providers';

  // One provider: its setups (daemon profiles) and its accounts. A provider
  // with one setup shows no setup names; a second setup, or a generic
  // provider, shows them as rows. Every control saves when changed, through
  // the page's `save`, which owns the settings validator.
  let {
    extension,
    setups,
    settings,
    accounts,
    login,
    catalogs,
    open,
    ontoggle,
    save,
    reloadAuth,
    onproblem,
    onsetup,
  }: {
    extension: string;
    setups: string[];
    settings: ProviderSettings;
    accounts: Account[];
    login: LoginProvider | undefined;
    catalogs: ReadonlyMap<string, { models?: Model[] | null }>;
    open: boolean;
    ontoggle: () => void;
    save: (patch: ProviderSettingsPatch) => Promise<boolean>;
    reloadAuth: () => Promise<void>;
    onproblem: (message: string) => void;
    onsetup: (account: string, endpoint?: string | null) => void;
  } = $props();

  const label = $derived(providerLabel(extension, login?.label));
  // An external agent runs these setups: each has a command instead of
  // accounts, and shows by name because each can be a different agent.
  const runsAgents = $derived(
    setups.some((name) => settings.profiles[name].agent),
  );
  const named = $derived(setups.length > 1 || generic(extension) || runsAgents);
  const own = $derived(
    accounts.filter((account) => account.provider === extension),
  );
  const profile = (name: string): Profile => settings.profiles[name];

  let removing = $state<{ name: string; next: string | null } | null>(null);
  let renaming = $state<{ name: string; value: string } | null>(null);
  let copying = $state<{ from: string; value: string } | null>(null);
  let advanced = $state<
    Record<
      string,
      {
        endpoint: string;
        protocol: string;
        project: string;
        location: string;
        key: string;
      }
    >
  >({});
  let agents = $state<Record<string, AgentDraft>>({});
  let signingIn = $state(false);
  let addingKey = $state<{
    endpoint: string;
    key: string;
    label: string;
  } | null>(null);
  let accountRename = $state<{ id: string; value: string } | null>(null);
  let accountRemove = $state<string | null>(null);
  let busy = $state(false);

  const message = (error: unknown) =>
    error instanceof Error ? error.message : String(error);
  const accountLabel = (id: string) =>
    accounts.find((account) => account.id === id)?.label ??
    'an account that was removed';

  function accountText(name: string): string {
    const p = profile(name);
    if (p.agent) return p.agent.command.join(' ');
    const use = accountUse(p);
    if (use.kind === 'pin') return accountLabel(use.id);
    if (use.kind === 'rotate')
      return `${use.ids.length} accounts, ${
        p.rotation === 'spread'
          ? 'each new session on the next'
          : p.rotation === 'first'
            ? 'only the first'
            : 'switching when one is limited'
      }`;
    return automatic(p, accounts);
  }

  function limited(account: Account): string {
    if (!account.limited_until) return '';
    const until = new Date(account.limited_until);
    if (Number.isNaN(until.getTime()) || until.getTime() < Date.now())
      return '';
    const today = until.toDateString() === new Date().toDateString();
    return `limited until ${until.toLocaleString([], today ? { hour: 'numeric', minute: '2-digit' } : { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' })}`;
  }

  function warning(name: string): string {
    const use = accountUse(profile(name));
    const ids =
      use.kind === 'pin'
        ? [use.id]
        : use.kind === 'rotate'
          ? use.ids
          : accountsFor(profile(name), accounts)
              .slice(0, 1)
              .map((account) => account.id);
    const notes = ids
      .map((id) => accounts.find((account) => account.id === id))
      .filter((account): account is Account => !!account)
      .map(limited)
      .filter(Boolean);
    if (use.kind === 'rotate')
      return notes.length === ids.length && notes.length
        ? 'every account is limited'
        : '';
    return notes[0] ?? '';
  }

  const efforts = (name: string) =>
    catalogs
      .get(name)
      ?.models?.find((model) => model.id === profile(name).model)?.efforts ??
    null;

  async function chooseModel(name: string, model: string) {
    const effort = profile(name).effort;
    await save({ profiles: { [name]: { model, effort } } });
  }

  function chooseAccount(name: string, value: string) {
    return save({
      profiles: {
        [name]:
          value === 'auto'
            ? { account_id: null, account_ids: null }
            : { account_id: value, account_ids: null },
      },
    });
  }

  function setRotation(name: string, on: boolean) {
    const p = profile(name);
    const choices = accountsFor(p, accounts).map((account) => account.id);
    if (on) {
      const first =
        p.account_id && choices.includes(p.account_id) ? [p.account_id] : [];
      return save({
        profiles: {
          [name]: {
            account_id: null,
            account_ids: [
              ...first,
              ...choices.filter((id) => !first.includes(id)),
            ],
          },
        },
      });
    }
    return save({
      profiles: {
        [name]: { account_ids: null, account_id: p.account_ids?.[0] ?? null },
      },
    });
  }

  function rotate(name: string, ids: string[]) {
    if (!ids.length)
      return save({
        profiles: { [name]: { account_ids: null, account_id: null } },
      });
    return save({
      profiles: { [name]: { account_id: null, account_ids: ids } },
    });
  }

  function move(ids: string[], id: string, by: number): string[] {
    const at = ids.indexOf(id),
      to = at + by;
    if (at < 0 || to < 0 || to >= ids.length) return ids;
    const next = [...ids];
    [next[at], next[to]] = [next[to], next[at]];
    return next;
  }

  function openAdvanced(name: string) {
    const p = profile(name);
    advanced = {
      ...advanced,
      [name]: {
        endpoint: p.endpoint ?? '',
        protocol: p.protocol,
        project: p.project ?? '',
        location: p.location ?? '',
        key: '',
      },
    };
  }

  async function saveAdvanced(name: string) {
    const draft = advanced[name];
    const p = profile(name);
    const change: NonNullable<ProviderSettingsPatch['profiles']>[string] = {};
    if ((draft.endpoint.trim() || null) !== p.endpoint)
      change.endpoint = draft.endpoint.trim() || null;
    if (draft.protocol !== p.protocol)
      change.protocol = draft.protocol as Profile['protocol'];
    if ((draft.project.trim() || null) !== p.project)
      change.project = draft.project.trim() || null;
    if ((draft.location.trim() || null) !== p.location)
      change.location = draft.location.trim() || null;
    if (draft.key.trim()) change.api_key = draft.key.trim();
    if (!Object.keys(change).length) return;
    if (await save({ profiles: { [name]: change } })) {
      advanced[name].key = '';
      if (change.api_key) await reloadAuth();
    }
  }

  function openAgent(name: string) {
    agents = { ...agents, [name]: agentDraft(profile(name).agent) };
  }

  async function saveAgent(name: string) {
    const change = agentChange(agents[name], profile(name).agent);
    if (typeof change === 'string') return onproblem(change);
    await save({ profiles: { [name]: { agent: change } } });
  }

  async function remove() {
    if (!removing) return;
    const { name, next } = removing;
    const patch: ProviderSettingsPatch = { profiles: { [name]: null } };
    if (settings.default_profile === name) patch.default_profile = next;
    if (await save(patch)) removing = null;
  }

  async function rename() {
    if (
      !renaming ||
      !validName(renaming.value) ||
      renaming.value === renaming.name
    )
      return;
    if (await save({ renames: { [renaming.name]: renaming.value } }))
      renaming = null;
  }

  async function copy() {
    if (
      !copying ||
      !validName(copying.value) ||
      Object.hasOwn(settings.profiles, copying.value)
    )
      return;
    const p = profile(copying.from);
    const fresh = {
      extension: p.extension,
      model: p.model,
      effort: p.effort,
      protocol: p.protocol,
      endpoint: p.endpoint,
      image_edge: p.image_edge,
      account_id: p.account_id,
      account_ids: p.account_ids,
      project: p.project,
      location: p.location,
      ...(p.api ? { api: p.api } : {}),
    };
    if (await save({ profiles: { [copying.value]: fresh } })) copying = null;
  }

  async function accountAction(run: () => Promise<unknown>) {
    busy = true;
    try {
      await run();
      await reloadAuth();
    } catch (error) {
      onproblem(message(error));
      await reloadAuth();
    } finally {
      busy = false;
    }
  }

  async function addKey() {
    if (!addingKey || !addingKey.key.trim() || !addingKey.endpoint.trim())
      return;
    const { endpoint, key, label: name } = addingKey;
    await accountAction(async () => {
      await saveKeyAccount(extension, endpoint.trim(), key.trim(), name.trim());
      addingKey = null;
    });
  }

  const others = $derived(
    Object.keys(settings.profiles)
      .filter((name) => !removing || name !== removing.name)
      .sort(),
  );
  const usedBy = (account: Account) => [
    ...account.selected_by_profiles,
    ...account.rotated_by_profiles.map((name) => `${name} (rotation)`),
  ];
  const keyEndpoint = $derived(
    setups.map(profile).find((p) => p.endpoint)?.endpoint ?? '',
  );
  function modelDefaultFor(profile: string, model: string): string | null {
    return (
      catalogs.get(profile)?.models?.find((item) => item.id === model)
        ?.default_effort ?? null
    );
  }
</script>

<section class="card" class:open aria-label={`Provider ${label}`}>
  <button class="summary" aria-expanded={open} onclick={ontoggle}>
    <span class="logo">
      <ProviderIcon
        name={iconFor({
          extension,
          endpoint:
            setups.length === 1 && generic(extension)
              ? profile(setups[0]).endpoint
              : null,
        })}
        {label}
      />
    </span>
    <span class="title">{label}</span>
    {#if !named && setups.length === 1}
      {@const name = setups[0]}
      <span class="line">{accountText(name)}</span>
      <span class="chips">
        <span class="chip">
          {profile(name).model}{profile(name).effort
            ? ` · ${profile(name).effort}`
            : ''}
        </span>{#if settings.default_profile === name}<span
            class="star"
            title="New sessions start here"
          >
            ★ new sessions
          </span>{/if}
      </span>
      {#if warning(name)}<span class="warn">{warning(name)}</span>{/if}
    {:else if setups.length}
      <span class="line">
        {setups.length} setup{setups.length === 1 ? '' : 's'}{setups.includes(
          settings.default_profile ?? '',
        )
          ? ' · ★ new sessions'
          : ''}
      </span>
    {:else}
      <span class="line">signed in, not used yet</span>
    {/if}
    <span class="caret" aria-hidden="true">{open ? '▾' : '▸'}</span>
  </button>

  {#if open}
    <div class="body">
      {#if !setups.length}
        <div class="actions">
          <p class="muted">Signed in, but nothing uses it yet.</p>
          {#if own[0]}<button
              class="primary"
              onclick={() => onsetup(own[0].id, own[0].endpoint)}
            >
              choose a model for it
            </button>{/if}
        </div>
      {/if}
      {#each setups as name (name)}
        {@const p = profile(name)}
        {@const list = catalogs.get(name)?.models}
        {@const choices = efforts(name)}
        {@const use = accountUse(p)}
        {@const usable = accountsFor(p, accounts)}
        <div class="setup" aria-label={`Setup ${name}`}>
          {#if named}
            <div class="setup-head">
              {#if renaming?.name === name}
                <form
                  class="inline"
                  onsubmit={(event) => {
                    event.preventDefault();
                    rename();
                  }}
                >
                  <label>
                    <span class="sr">new name for {name}</span><input
                      bind:value={renaming.value}
                      maxlength="64"
                      spellcheck="false"
                    />
                  </label>
                  <button
                    class="primary"
                    type="submit"
                    disabled={!validName(renaming.value) ||
                      Object.hasOwn(settings.profiles, renaming.value)}
                  >
                    rename
                  </button>
                  <button type="button" onclick={() => (renaming = null)}>
                    cancel
                  </button>
                </form>
              {:else}
                {#if generic(extension)}<ProviderIcon
                    name={iconFor({ extension, endpoint: p.endpoint })}
                    label={name}
                    size={14}
                  />{/if}<strong>{name}</strong>{#if p.endpoint}<span
                    class="faint"
                  >
                    {new URL(p.endpoint).host}
                  </span>{/if}
                {#if settings.default_profile === name}<span class="star">
                    ★ new sessions
                  </span>{/if}
              {/if}
            </div>
          {/if}
          {#if warning(name)}<p class="warn">{warning(name)}</p>{/if}

          <div class="row">
            <label class="grow">
              <span>default model</span>
              {#if list && list.length}
                <select
                  value={p.model}
                  onchange={(event) =>
                    chooseModel(name, event.currentTarget.value)}
                >
                  {#if !list.some((model) => model.id === p.model)}<option
                      value={p.model}
                    >
                      {p.model}
                    </option>{/if}
                  {#each list as model (model.id)}<option value={model.id}>
                      {modelName(model)}
                    </option>{/each}
                </select>
              {:else if list === undefined}<select disabled>
                  <option>{p.model} (loading the list…)</option>
                </select>
              {:else}<input
                  value={p.model}
                  spellcheck="false"
                  onchange={(event) =>
                    event.currentTarget.value.trim() &&
                    save({
                      profiles: {
                        [name]: { model: event.currentTarget.value.trim() },
                      },
                    })}
                />{/if}
            </label>
            <label>
              <span>reasoning</span>
              <select
                value={profileOverride(p.effort) ??
                  modelDefaultFor(name, p.model) ??
                  'inherit'}
                onchange={(event) =>
                  save({
                    profiles: {
                      [name]: {
                        effort:
                          event.currentTarget.value === 'inherit' ||
                          event.currentTarget.value ===
                            modelDefaultFor(name, p.model)
                            ? null
                            : event.currentTarget.value,
                      },
                    },
                  })}
              >
                {#each effortChoices(choices ?? [], profileOverride(p.effort) ?? 'default', modelDefaultFor(name, p.model)) as level (level)}
                  <option value={level}>
                    {level === 'inherit'
                      ? 'Provider default (level not reported)'
                      : `${effortName(level)}${level === modelDefaultFor(name, p.model) ? ' · Default' : ''}`}
                  </option>
                {/each}
              </select>
            </label>
          </div>
          <p class="hint">
            New sessions start with this model; sessions already open keep
            theirs.
          </p>

          {#if p.agent}
            <p class="hint">
              <code>{p.agent.command.join(' ')}</code> runs this setup's turns and
              signs in by itself.
            </p>
            <details
              ontoggle={(event) => {
                if (event.currentTarget.open) openAgent(name);
              }}
            >
              <summary>agent</summary>
              {#if Object.hasOwn(agents, name)}
                <form
                  class="grid"
                  onsubmit={(event) => {
                    event.preventDefault();
                    saveAgent(name);
                  }}
                >
                  <AgentForm
                    bind:draft={agents[name]}
                    fallbacks={fallbacksFor(settings.profiles, name)}
                    editing
                  />
                  <div class="actions"><button type="submit">save</button></div>
                </form>
              {/if}
            </details>
          {:else if use.kind === 'rotate'}
            <div class="field">
              <span class="field-label">
                accounts, in the order they're used
              </span>
              <ul class="rotation">
                {#each [...use.ids, ...usable
                    .map((account) => account.id)
                    .filter((id) => !use.ids.includes(id))] as id (id)}
                  {@const included = use.ids.includes(id)}
                  <li class:out={!included}>
                    <label class="check">
                      <input
                        type="checkbox"
                        checked={included}
                        onchange={(event) =>
                          rotate(
                            name,
                            event.currentTarget.checked
                              ? [...use.ids, id]
                              : use.ids.filter((other) => other !== id),
                          )}
                      />
                      {accountLabel(id)}
                    </label>
                    {#if included}<span class="moves">
                        <button
                          aria-label={`Use ${accountLabel(id)} earlier`}
                          disabled={use.ids.indexOf(id) === 0}
                          onclick={() => rotate(name, move(use.ids, id, -1))}
                        >
                          ↑
                        </button><button
                          aria-label={`Use ${accountLabel(id)} later`}
                          disabled={use.ids.indexOf(id) === use.ids.length - 1}
                          onclick={() => rotate(name, move(use.ids, id, 1))}
                        >
                          ↓
                        </button>
                      </span>{/if}
                  </li>
                {/each}
              </ul>
            </div>
          {:else}
            <label class="field">
              <span>account</span>
              <select
                value={use.kind === 'pin' ? use.id : 'auto'}
                onchange={(event) =>
                  chooseAccount(name, event.currentTarget.value)}
              >
                <option value="auto">
                  Automatic ({automatic(p, accounts)})
                </option>
                {#if use.kind === 'pin' && !usable.some((account) => account.id === use.id)}<option
                    value={use.id}
                  >
                    {accountLabel(use.id)}
                  </option>{/if}
                {#each usable as account (account.id)}<option
                    value={account.id}
                  >
                    {account.label}{limited(account)
                      ? ` — ${limited(account)}`
                      : ''}
                  </option>{/each}
              </select>
            </label>
          {/if}
          {#if !p.agent && (usable.length > 1 || use.kind === 'rotate')}
            <label class="check">
              <input
                type="checkbox"
                checked={use.kind === 'rotate'}
                onchange={(event) =>
                  setRotation(name, event.currentTarget.checked)}
              /> When an account hits its limit, switch to the next one
            </label>
          {/if}

          <details
            hidden={!!p.agent}
            ontoggle={(event) => {
              if (event.currentTarget.open) openAdvanced(name);
            }}
          >
            <summary>advanced</summary>
            {#if Object.hasOwn(advanced, name)}
              <form
                class="grid"
                onsubmit={(event) => {
                  event.preventDefault();
                  saveAdvanced(name);
                }}
              >
                {#if p.endpoint !== null || generic(extension)}<label>
                    <span>endpoint</span><input
                      bind:value={advanced[name].endpoint}
                      spellcheck="false"
                      placeholder="the extension's own"
                    />
                  </label>{/if}
                {#if extension === 'openai'}<label>
                    <span>protocol</span><select
                      bind:value={advanced[name].protocol}
                    >
                      <option value="chat_completions">
                        Chat Completions
                      </option><option value="responses">Responses</option>
                    </select>
                  </label>{/if}
                {#if extension === 'vertex'}<label>
                    <span>project</span><input
                      bind:value={advanced[name].project}
                      spellcheck="false"
                    />
                  </label><label>
                    <span>location</span><input
                      bind:value={advanced[name].location}
                      spellcheck="false"
                    />
                  </label>{/if}
                {#if !keyAccountExtensions.has(extension) && extension !== 'vertex' && (p.has_key || !login)}<label>
                    <span>
                      {p.has_key
                        ? 'replace the API key saved on this setup'
                        : 'API key for this setup'}
                    </span><input
                      type="password"
                      bind:value={advanced[name].key}
                      autocomplete="off"
                      spellcheck="false"
                    />
                  </label>{/if}
                <div class="actions"><button type="submit">save</button></div>
              </form>
            {/if}
          </details>

          {#if removing?.name === name}
            <div class="confirm" role="group" aria-label="Confirm removal">
              <p>
                remove {named ? `the ${name} setup` : label}? sessions using it
                will need another provider. its accounts stay.
              </p>
              {#if settings.default_profile === name}
                <label>
                  <span>new sessions will start with</span>
                  <select bind:value={removing.next}>
                    <option value={null}>
                      nothing chosen
                    </option>{#each others as other (other)}<option
                        value={other}
                      >
                        {other}
                      </option>{/each}
                  </select>
                </label>
              {/if}
              <div class="actions">
                <button class="danger" onclick={remove}>remove</button><button
                  onclick={() => (removing = null)}
                >
                  keep
                </button>
              </div>
            </div>
          {:else if copying?.from === name}
            <form
              class="inline"
              onsubmit={(event) => {
                event.preventDefault();
                copy();
              }}
            >
              <label class="grow">
                <span>
                  name the new {label} setup
                  <em>(it starts as a copy of this one)</em>
                </span><input
                  bind:value={copying.value}
                  maxlength="64"
                  spellcheck="false"
                />
              </label>
              <button
                class="primary"
                type="submit"
                disabled={!validName(copying.value) ||
                  Object.hasOwn(settings.profiles, copying.value)}
              >
                add setup
              </button>
              <button type="button" onclick={() => (copying = null)}>
                cancel
              </button>
            </form>
            {#if p.has_key && !p.account_id}<p class="hint">
                The key saved on this setup isn't copied; give the new one its
                own under Advanced.
              </p>{/if}
          {:else}
            <div class="actions">
              {#if settings.default_profile !== name}<button
                  onclick={() => save({ default_profile: name })}
                >
                  start new sessions here
                </button>{/if}
              {#if named}<button
                  onclick={() => (renaming = { name, value: name })}
                >
                  rename
                </button>{/if}
              <button
                onclick={() =>
                  (copying = {
                    from: name,
                    value: freeName(
                      named ? name : extension,
                      Object.keys(settings.profiles),
                    ),
                  })}
              >
                add another {label} setup…
              </button>
              <button
                onclick={() =>
                  (removing = {
                    name,
                    next: others.find((other) => other !== name) ?? null,
                  })}
              >
                remove
              </button>
            </div>
          {/if}
        </div>
      {/each}

      {#if !runsAgents}<div class="accounts">
          <h4>{label} accounts</h4>
          {#each own as account (account.id)}
            <div class="account" aria-label={`Account ${account.label}`}>
              {#if accountRename?.id === account.id}
                <form
                  class="inline"
                  onsubmit={(event) => {
                    event.preventDefault();
                    const { id, value } = accountRename!;
                    if (value.trim())
                      accountAction(async () => {
                        await renameAccount(id, value.trim());
                        accountRename = null;
                      });
                  }}
                >
                  <label class="grow">
                    <span class="sr">new name for {account.label}</span><input
                      bind:value={accountRename.value}
                      maxlength="120"
                    />
                  </label>
                  <button
                    class="primary"
                    type="submit"
                    disabled={busy || !accountRename.value.trim()}
                  >
                    save
                  </button><button
                    type="button"
                    onclick={() => (accountRename = null)}
                  >
                    cancel
                  </button>
                </form>
              {:else}
                <div class="account-line">
                  <span>
                    <strong>{account.label}</strong>
                    <span class="tag">
                      {account.kind === 'key' ? 'API key' : 'sign-in'}
                    </span>{#if account.source === 'env'}
                      <span class="tag">
                        from environment
                      </span>{/if}{#if limited(account)}
                      <span class="tag warn">{limited(account)}</span>{/if}
                  </span>
                  {#if account.source !== 'env' || limited(account)}<span
                      class="actions"
                    >
                      {#if limited(account)}<button
                          disabled={busy}
                          onclick={() =>
                            accountAction(() => clearAccountLimit(account.id))}
                        >
                          clear limit
                        </button>{/if}{#if account.source !== 'env'}<button
                          onclick={() =>
                            (accountRename = {
                              id: account.id,
                              value: account.label,
                            })}
                        >
                          rename
                        </button><button
                          onclick={() => (accountRemove = account.id)}
                        >
                          remove
                        </button>{/if}
                    </span>{/if}
                </div>
                <p class="faint small">
                  {[
                    account.endpoint,
                    usedBy(account).length
                      ? `used by ${usedBy(account).join(', ')}`
                      : 'not used by a setup',
                  ]
                    .filter(Boolean)
                    .join(' · ')}
                </p>
                {#if accountRemove === account.id}
                  <div
                    class="confirm"
                    role="group"
                    aria-label="Confirm account removal"
                  >
                    <p>
                      Remove {account.label}?{usedBy(account).length
                        ? ` ${usedBy(account).join(', ')} will go back to Automatic.`
                        : ''}
                    </p>
                    <div class="actions">
                      <button
                        class="danger"
                        disabled={busy}
                        onclick={() =>
                          accountAction(async () => {
                            await removeAccount(account.id);
                            accountRemove = null;
                          })}
                      >
                        remove
                      </button><button onclick={() => (accountRemove = null)}>
                        keep
                      </button>
                    </div>
                  </div>
                {/if}
              {/if}
            </div>
          {:else}
            <p class="faint small">
              {setups.some((name) => profile(name).has_key)
                ? 'This provider uses the key saved on its setup.'
                : 'No accounts saved.'}
            </p>
          {/each}
          {#if signingIn && login}
            <SignIn
              provider={login}
              ondone={async () => {
                signingIn = false;
                await reloadAuth();
              }}
              oncancel={() => (signingIn = false)}
            />
          {:else if addingKey}
            <form
              class="grid"
              onsubmit={(event) => {
                event.preventDefault();
                addKey();
              }}
            >
              <label>
                <span>endpoint</span><input
                  bind:value={addingKey.endpoint}
                  spellcheck="false"
                />
              </label>
              <label>
                <span>API key</span><input
                  type="password"
                  bind:value={addingKey.key}
                  autocomplete="off"
                  spellcheck="false"
                />
              </label>
              <label>
                <span>name <em>(optional)</em></span><input
                  bind:value={addingKey.label}
                  maxlength="120"
                  placeholder="e.g. work key"
                />
              </label>
              <div class="actions">
                <button
                  class="primary"
                  type="submit"
                  disabled={busy ||
                    !addingKey.key.trim() ||
                    !addingKey.endpoint.trim()}
                >
                  save key
                </button><button
                  type="button"
                  onclick={() => (addingKey = null)}
                >
                  cancel
                </button>
              </div>
            </form>
          {:else}
            <div class="actions">
              {#if login}<button onclick={() => (signingIn = true)}>
                  sign in with {own.length ? 'another' : 'a'}
                  {label} account
                </button>{/if}
              {#if keyAccountExtensions.has(extension)}<button
                  onclick={() =>
                    (addingKey = { endpoint: keyEndpoint, key: '', label: '' })}
                >
                  add {own.some((account) => account.kind === 'key')
                    ? 'another'
                    : 'an'} API key
                </button>{/if}
            </div>
          {/if}
        </div>{/if}
    </div>
  {/if}
</section>

<style>
  .card {
    border: 1px solid var(--selected);
    border-radius: 10px;
    background: var(--surface);
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .card.open {
    border-color: color-mix(in oklab, var(--accent) 40%, var(--selected));
  }
  .summary {
    all: unset;
    box-sizing: border-box;
    width: 100%;
    display: grid;
    grid-template-columns: auto minmax(0, 1fr) auto auto;
    grid-template-areas: 'logo title chips caret' 'logo line line line' 'logo warn warn warn';
    align-items: center;
    gap: 2px 10px;
    padding: 12px 14px;
    cursor: pointer;
    border-radius: 10px;
  }
  .logo {
    grid-area: logo;
    align-self: start;
    padding-top: 1px;
  }
  /* Narrow windows: the model and default chips take their own line, so the name never breaks. */
  @container settings (max-width: 560px) {
    .summary {
      grid-template-columns: auto minmax(0, 1fr) auto;
      grid-template-areas: 'logo title caret' 'logo chips chips' 'logo line line' 'logo warn warn';
    }
    .chips {
      flex-wrap: wrap;
    }
  }
  .summary:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .title {
    grid-area: title;
    font-weight: var(--weight-strong);
  }
  .chips {
    grid-area: chips;
    display: flex;
    gap: 6px;
    align-items: center;
  }
  .caret {
    grid-area: caret;
    color: var(--muted);
  }
  .line {
    grid-area: line;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .summary .warn {
    grid-area: warn;
  }
  .chip {
    padding: 1px 8px;
    border-radius: 999px;
    background: var(--field);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .star {
    color: var(--accent);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    white-space: nowrap;
  }
  .body {
    display: flex;
    flex-direction: column;
    gap: 14px;
    padding: 4px 14px 14px;
  }
  .setup {
    display: flex;
    flex-direction: column;
    gap: 10px;
    padding-top: 12px;
    border-top: 1px solid var(--selected);
  }
  .setup-head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
  }
  .setup-head .faint {
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .row {
    display: flex;
    flex-wrap: wrap;
    gap: 10px;
  }
  .grow {
    flex: 1 1 220px;
  }
  label,
  .field {
    display: flex;
    flex-direction: column;
    gap: 4px;
    min-width: 0;
  }
  label > span,
  .field-label {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  label em {
    color: var(--faint);
    font-style: normal;
  }
  .check {
    flex-direction: row;
    align-items: center;
    gap: 8px;
    color: var(--text);
    font-size: 1em;
  }
  .check input {
    padding: 0;
  }
  .rotation {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: 4px;
  }
  .rotation li {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 6px 10px;
    border: 1px solid var(--selected);
    border-radius: 6px;
  }
  .rotation li.out {
    color: var(--muted);
    border-style: dashed;
  }
  .moves {
    display: flex;
    gap: 4px;
  }
  .moves button {
    width: 28px;
    padding: 3px 0;
    justify-content: center;
  }
  details summary {
    cursor: pointer;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  details[open] summary {
    margin-bottom: 8px;
  }
  .grid {
    display: grid;
    gap: 10px;
  }
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-end;
    gap: 8px;
  }
  .accounts {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding-top: 12px;
    border-top: 1px solid var(--selected);
  }
  h4 {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .account {
    display: flex;
    flex-direction: column;
    gap: 4px;
  }
  .account-line {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 6px;
  }
  .tag {
    padding: 1px 7px;
    border-radius: 999px;
    background: var(--field);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .tag.warn {
    color: var(--danger);
  }
  p {
    margin: 0;
  }
  .muted,
  .hint {
    color: var(--muted);
  }
  .hint {
    font-size: calc(var(--type-xs) * var(--ui-scale));
    color: var(--faint);
  }
  .faint {
    color: var(--faint);
  }
  .small {
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .warn {
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
  }
  .confirm {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding: 10px 12px;
    border: 1px solid var(--danger);
    border-radius: 8px;
    color: var(--muted);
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
  button:disabled,
  select:disabled {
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
  .sr {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip: rect(0 0 0 0);
  }
  @media (max-width: 760px) {
    input,
    select {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
</style>
