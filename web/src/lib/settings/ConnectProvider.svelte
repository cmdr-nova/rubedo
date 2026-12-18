<script lang="ts">
  import { onDestroy } from 'svelte';
  import { effortChoices, effortName, modelName } from '../ui/modelEffort';
  import type {
    LoginProvider,
    ProviderSettings,
    ProviderSettingsPatch,
  } from '../api';
  import AgentForm from './AgentForm.svelte';
  import { agentChange, fallbacksFor } from './agent';
  import { ConnectFlow } from './connect.svelte';
  import SignIn from './SignIn.svelte';
  import ProviderIcon, { iconFor } from './ProviderIcon.svelte';
  import { connectOptions, keyAccountExtensions, validName } from './providers';

  // Connecting a provider: choose it, sign in or give a key, choose the
  // model new sessions start with. That makes an account (sign-ins and
  // key-account providers) and one setup, named after the provider, in a
  // single settings save. `preset` skips to the model for an account that
  // is signed in but not used by any setup yet.
  let {
    providers,
    settings,
    save,
    reloadAuth,
    onclose,
    preset,
    startOption = null,
    keysOnly = false,
    agentsOnly = false,
  }: {
    providers: LoginProvider[];
    settings: ProviderSettings;
    save: (patch: ProviderSettingsPatch) => Promise<boolean>;
    reloadAuth: () => Promise<void>;
    onclose: () => void;
    preset?: {
      extension: string;
      account: string;
      endpoint?: string | null;
    } | null;
    /** Option id to open directly on (e.g. 'agy' for Antigravity), skipping the chooser. */
    startOption?: string | null;
    /** Only keys and endpoints: the accounts page signs in on its own rows. */
    keysOnly?: boolean;
    /** Only the external agents a setup can start. */
    agentsOnly?: boolean;
  } = $props();

  const options = $derived(
    connectOptions(providers).filter((item) =>
      agentsOnly ? !!item.agent : !keysOnly || (!item.login && !item.agent),
    ),
  );
  const flow = new ConnectFlow(
    () => settings,
    () => reloadAuth(),
  );
  onDestroy(() => flow.close());

  let directStarted = $state(false);
  $effect.pre(() => {
    if (preset && flow.step === 'choose' && !flow.option) {
      const found =
        options.find((item) => item.login === preset.extension) ??
        options.find((item) => item.extension === preset.extension);
      if (found) flow.preset(found, preset.account, preset.endpoint);
    } else if (
      startOption &&
      !directStarted &&
      flow.step === 'choose' &&
      !flow.option
    ) {
      const found = options.find((item) => item.id === startOption);
      if (found) {
        directStarted = true;
        flow.choose(found);
      }
    }
  });

  const login = $derived(
    flow.option?.login
      ? providers.find((provider) => provider.id === flow.option!.login)
      : undefined,
  );
  const efforts = $derived(
    flow.list?.find((model) => model.id === flow.pick.model)?.efforts ?? [],
  );
  const keyNeeded = $derived(
    !!flow.option &&
      !flow.option.login &&
      !flow.option.scoped &&
      !flow.option.optional,
  );

  /** Moves on from the agent form once it reads as an agent. */
  function agentReady() {
    if (!flow.agent) return;
    const change = agentChange(flow.agent);
    flow.problem = typeof change === 'string' ? change : '';
    if (typeof change !== 'string') flow.toModel();
  }

  async function create() {
    const { option, pick, form, account } = flow;
    if (
      !option ||
      !pick.model.trim() ||
      !validName(pick.name) ||
      Object.hasOwn(settings.profiles, pick.name)
    )
      return;
    const agent = flow.agent ? agentChange(flow.agent) : null;
    if (typeof agent === 'string') return void (flow.problem = agent);
    flow.busy = true;
    const profile: NonNullable<ProviderSettingsPatch['profiles']>[string] = {
      extension: option.extension,
      model: pick.model.trim(),
      effort: pick.effort || null,
      protocol: (option.protocol ?? form.protocol) as
        'responses' | 'chat_completions',
      ...(option.login ? {} : { endpoint: form.endpoint.trim() || null }),
      ...(option.api ? { api: option.api } : {}),
      ...(agent ? { agent } : {}),
      ...(option.scoped
        ? {
            project: form.project.trim() || null,
            location: form.location.trim() || null,
          }
        : {}),
      ...(account
        ? { account_id: account }
        : !keyAccountExtensions.has(option.extension) && form.key.trim()
          ? { api_key: form.key.trim() }
          : {}),
    };
    const patch: ProviderSettingsPatch = { profiles: { [pick.name]: profile } };
    if (pick.start) patch.default_profile = pick.name;
    const ok = await save(patch);
    flow.busy = false;
    if (ok) onclose();
  }
  const modelDefault = $derived(
    flow.list?.find((model) => model.id === flow.pick.model)?.default_effort ??
      null,
  );
</script>

<section class="connect" aria-label="Connect a provider">
  <div class="head">
    <div class="head-title">
      {#if flow.option}
        <ProviderIcon
          name={iconFor({
            option: flow.option.id,
            extension: flow.option.extension,
            flavor: flow.option.agent?.flavor,
          })}
          label={flow.option.label}
          size={18}
        />
      {/if}
      <h3>
        {flow.step === 'choose'
          ? keysOnly
            ? 'add an API key or endpoint'
            : agentsOnly
              ? 'add an ACP agent'
              : 'connect a provider'
          : `connect ${flow.option ? flow.option.label : ''}`}
      </h3>
    </div>
    <button onclick={onclose}>cancel</button>
  </div>
  {#if flow.problem}<p class="bad" role="alert">{flow.problem}</p>{/if}

  {#if flow.step === 'choose'}
    <ul class="options">
      {#each options as item (item.id)}
        <li>
          <button class="option" onclick={() => flow.choose(item)}>
            <ProviderIcon
              name={iconFor({ option: item.id, extension: item.extension })}
              label={item.label}
              size={16}
            /><span class="text">
              <strong>{item.label}</strong><span>{item.detail}</span>
            </span>
          </button>
        </li>
      {/each}
    </ul>
  {:else if flow.step === 'credentials' && flow.option}
    {#if login}
      <SignIn
        provider={login}
        ondone={(accounts) => flow.signedIn(accounts)}
        oncancel={() => flow.back()}
      />
    {:else if flow.agent}
      <form
        class="grid"
        onsubmit={(event) => {
          event.preventDefault();
          agentReady();
        }}
      >
        <AgentForm
          bind:draft={flow.agent}
          fallbacks={fallbacksFor(settings.profiles, '')}
          compact
          presetCommand={!!flow.option.agent?.command.length}
        />
        <div class="actions">
          <button class="primary" type="submit">
            {flow.option.agent?.command.length
              ? `connect ${flow.option.label}`
              : 'continue'}
          </button>
          {#if !directStarted}<button type="button" onclick={() => flow.back()}>
              back
            </button>{/if}
        </div>
      </form>
    {:else}
      <form
        class="grid"
        onsubmit={(event) => {
          event.preventDefault();
          flow.credentials();
        }}
      >
        {#if flow.option.endpoint !== undefined}<label>
            <span>endpoint</span><input
              bind:value={flow.form.endpoint}
              spellcheck="false"
              required
            />
          </label>{/if}
        {#if !flow.option.protocol}<label>
            <span>protocol</span><select bind:value={flow.form.protocol}>
              <option value="chat_completions">Chat Completions</option><option
                value="responses"
              >
                Responses
              </option>
            </select>
          </label>{/if}
        {#if flow.option.scoped}
          <label>
            <span>Google Cloud project</span><input
              bind:value={flow.form.project}
              spellcheck="false"
            />
          </label>
          <label>
            <span>location</span><input
              bind:value={flow.form.location}
              spellcheck="false"
              placeholder="e.g. us-central1"
            />
          </label>
        {:else}
          <label>
            <span>
              {flow.option.extension === 'anthropic-api'
                ? 'Bearer token'
                : 'API key'}{flow.option.optional
                ? " (optional: the daemon host's environment can supply one)"
                : ''}
            </span><input
              type="password"
              bind:value={flow.form.key}
              autocomplete="off"
              spellcheck="false"
            />
          </label>
        {/if}
        <div class="actions">
          <button
            class="primary"
            type="submit"
            disabled={flow.busy ||
              (keyNeeded && !flow.form.key.trim()) ||
              (flow.option.endpoint !== undefined &&
                !flow.form.endpoint.trim())}
          >
            {flow.busy ? 'saving…' : 'continue'}
          </button>
          <button type="button" onclick={() => flow.back()}>back</button>
        </div>
      </form>
    {/if}
  {:else if flow.step === 'model' && flow.option && flow.asking}
    <div class="grid" role="status">
      <p>Asking {flow.agent?.command} which models it has…</p>
      {#if flow.asking.message}<p class="waiting">{flow.asking.message}</p>{/if}
      <div class="actions">
        <button type="button" onclick={() => flow.stopAsking()}>back</button>
      </div>
    </div>
  {:else if flow.step === 'model' && flow.option}
    <form
      class="grid"
      onsubmit={(event) => {
        event.preventDefault();
        create();
      }}
    >
      <div class="row">
        <label class="grow">
          <span>model new sessions start with</span>
          {#if flow.agentModels.length}
            <select bind:value={flow.pick.model}>
              {#each flow.agentModels as model (model.id)}<option
                  value={model.id}
                >
                  {model.name === model.id
                    ? model.id
                    : `${model.name} (${model.id})`}
                </option>{/each}
            </select>
          {:else if flow.list === undefined}<select disabled>
              <option>Loading {flow.option.label}'s models…</option>
            </select>
          {:else if flow.list && flow.list.length}
            <select
              value={flow.pick.model}
              onchange={(event) => flow.chooseModel(event.currentTarget.value)}
            >
              {#each flow.list as model (model.id)}<option value={model.id}>
                  {modelName(model)}
                </option>{/each}
            </select>
          {:else}<input
              bind:value={flow.pick.model}
              spellcheck="false"
              placeholder="model id"
            />{/if}
        </label>
        {#if !flow.agent}<label>
            <span>reasoning</span>
            <select
              value={flow.pick.effort || modelDefault || 'inherit'}
              onchange={(event) => {
                const level = event.currentTarget.value;
                flow.pick.effort =
                  level === 'inherit' || level === modelDefault ? '' : level;
              }}
            >
              {#each effortChoices(efforts, flow.pick.effort || 'default', modelDefault) as level (level)}
                <option value={level}>
                  {level === 'inherit'
                    ? 'Provider default (level not reported)'
                    : `${effortName(level)}${level === modelDefault ? ' · Default' : ''}`}
                </option>
              {/each}
            </select>
          </label>{/if}
      </div>
      {#if flow.agentModels.length}<p class="small muted">
          These are the models the agent says it has. Reasoning effort is chosen
          in a session, from the levels the agent lists for its model.
        </p>{:else if flow.agent}<p class="small muted">
          The agent named no models. Type the id of one it runs.
        </p>{/if}
      <label>
        <span>
          name <em>(shown when a provider has more than one setup)</em>
        </span><input
          bind:value={flow.pick.name}
          maxlength="64"
          spellcheck="false"
        />
      </label>
      <label class="check">
        <input type="checkbox" bind:checked={flow.pick.start} /> start new sessions
        with it
      </label>
      <div class="actions">
        <button
          class="primary"
          type="submit"
          disabled={flow.busy ||
            !flow.pick.model.trim() ||
            !validName(flow.pick.name) ||
            Object.hasOwn(settings.profiles, flow.pick.name)}
        >
          {flow.busy ? 'saving…' : `connect ${flow.option.label}`}
        </button>
        {#if Object.hasOwn(settings.profiles, flow.pick.name)}<span
            class="bad small"
          >
            {flow.pick.name} is taken
          </span>{/if}
      </div>
    </form>
  {/if}
</section>

<style>
  .connect {
    display: flex;
    flex-direction: column;
    gap: 12px;
    padding: 14px;
    border: 1px solid var(--accent);
    border-radius: 10px;
    background: var(--surface);
  }
  .head {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
  }
  .head-title {
    display: flex;
    align-items: center;
    gap: 8px;
    min-width: 0;
  }
  h3 {
    margin: 0;
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .options {
    list-style: none;
    margin: 0;
    padding: 0;
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(210px, 1fr));
    gap: 8px;
  }
  .option {
    width: 100%;
    height: 100%;
    align-items: flex-start;
    gap: 10px;
    padding: 10px 12px;
    text-align: left;
    border-radius: 8px;
  }
  .text {
    display: flex;
    flex-direction: column;
    gap: 3px;
    min-width: 0;
  }
  .text > span {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .option:hover {
    border-color: var(--accent);
  }
  .grid {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: 10px;
  }
  .row {
    display: flex;
    flex-wrap: wrap;
    gap: 10px;
  }
  .grow {
    flex: 1 1 220px;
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
  .check {
    flex-direction: row;
    align-items: center;
    gap: 8px;
  }
  .check input {
    padding: 0;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 6px;
  }
  p {
    margin: 0;
  }
  .bad {
    color: var(--danger);
  }
  .waiting {
    border-left: 2px solid var(--accent);
    padding-left: 10px;
  }
  .small {
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .muted {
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
  @media (max-width: 760px) {
    input,
    select {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
</style>
