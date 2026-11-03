<script lang="ts">
  import { providerModels, saveKeyAccount, type Account, type LoginProvider, type Model, type ProviderSettings, type ProviderSettingsPatch } from '../api';
  import SignIn from './SignIn.svelte';
  import ProviderIcon, { iconFor } from './ProviderIcon.svelte';
  import { connectOptions, freeName, keyAccountExtensions, providerLabel, validName, type ConnectOption } from './providers';

  // Connecting a provider: choose it, sign in or give a key, choose the
  // model new sessions start with. That makes an account (sign-ins and
  // key-account providers) and one setup, named after the provider, in a
  // single settings save. `preset` skips to the model for an account that
  // is signed in but not used by any setup yet.
  let {
    providers, settings, save, reloadAuth, onclose, preset,
  }: {
    providers: LoginProvider[];
    settings: ProviderSettings;
    save: (patch: ProviderSettingsPatch) => Promise<boolean>;
    reloadAuth: () => Promise<void>;
    onclose: () => void;
    preset?: { extension: string; account: string } | null;
  } = $props();

  const options = $derived(connectOptions(providers));
  let option = $state<ConnectOption | null>(null);
  let step = $state<'choose' | 'credentials' | 'model'>('choose');
  let account = $state<string | null>(null);
  let form = $state({ endpoint: '', protocol: 'chat_completions', key: '', project: '', location: '' });
  let list = $state<Model[] | null | undefined>(undefined);
  let pick = $state({ model: '', effort: '', name: '', start: false });
  let busy = $state(false);
  let problem = $state('');

  $effect.pre(() => {
    if (preset && step === 'choose' && !option) {
      const found = options.find((item) => item.login === preset.extension) ?? options.find((item) => item.extension === preset.extension);
      if (found) { option = found; account = preset.account; toModel(); }
    }
  });

  const login = $derived(option?.login ? providers.find((provider) => provider.id === option!.login) : undefined);
  const message = (error: unknown) => (error instanceof Error ? error.message : String(error));

  function choose(next: ConnectOption) {
    option = next; problem = ''; account = null;
    form = { endpoint: next.endpoint ?? '', protocol: next.protocol ?? 'chat_completions', key: '', project: '', location: '' };
    step = 'credentials';
  }

  async function credentials() {
    if (!option) return;
    problem = '';
    if (keyAccountExtensions.has(option.extension) && form.key.trim()) {
      busy = true;
      try {
        const saved = await saveKeyAccount(option.extension, form.endpoint.trim(), form.key.trim(), option.label);
        account = saved.id;
        await reloadAuth();
      } catch (error) { problem = message(error); return; } finally { busy = false; }
    }
    toModel();
  }

  async function toModel() {
    if (!option) return;
    step = 'model';
    list = undefined;
    pick = { model: '', effort: '', name: freeName(option.name, Object.keys(settings.profiles)), start: !settings.default_profile };
    try {
      const models = await providerModels(option.extension, option.login ? undefined : form.endpoint.trim() || undefined);
      list = models;
      if (models.length) chooseModel(models[0].id);
    } catch { list = null; }
  }

  function chooseModel(id: string) {
    pick.model = id;
    const efforts = list?.find((model) => model.id === id)?.efforts.map((effort) => effort.id) ?? [];
    pick.effort = efforts.includes('high') ? 'high' : '';
  }

  const efforts = $derived(list?.find((model) => model.id === pick.model)?.efforts.map((effort) => effort.id) ?? []);
  const keyNeeded = $derived(!!option && !option.login && !option.scoped && !option.optional);

  async function create() {
    if (!option || !pick.model.trim() || !validName(pick.name) || settings.profiles[pick.name]) return;
    busy = true;
    const profile: NonNullable<ProviderSettingsPatch['profiles']>[string] = {
      extension: option.extension,
      model: pick.model.trim(),
      effort: pick.effort || null,
      protocol: (option.protocol ?? form.protocol) as 'responses' | 'chat_completions',
      ...(option.login ? {} : { endpoint: form.endpoint.trim() || null }),
      ...(option.api ? { api: option.api } : {}),
      ...(option.scoped ? { project: form.project.trim() || null, location: form.location.trim() || null } : {}),
      ...(account ? { account_id: account } : !keyAccountExtensions.has(option.extension) && form.key.trim() ? { api_key: form.key.trim() } : {}),
    };
    const patch: ProviderSettingsPatch = { profiles: { [pick.name]: profile } };
    if (pick.start) patch.default_profile = pick.name;
    const ok = await save(patch);
    busy = false;
    if (ok) onclose();
  }

  const signedIn = (accounts: Account[]) => { account = accounts[0]?.id ?? null; reloadAuth(); toModel(); };
</script>

<section class="connect" aria-label="Connect a provider">
  <div class="head">
    <h3>{step === 'choose' ? 'Connect a provider' : `Connect ${option ? option.label : ''}`}</h3>
    <button onclick={onclose}>Cancel</button>
  </div>
  {#if problem}<p class="bad" role="alert">{problem}</p>{/if}

  {#if step === 'choose'}
    <ul class="options">
      {#each options as item (item.id)}
        <li><button class="option" onclick={() => choose(item)}><ProviderIcon name={iconFor({ option: item.id, extension: item.extension })} label={item.label} size={16} /><span class="text"><strong>{item.label}</strong><span>{item.detail}</span></span></button></li>
      {/each}
    </ul>
  {:else if step === 'credentials' && option}
    {#if login}
      <SignIn provider={login} ondone={signedIn} oncancel={() => (step = 'choose')} />
    {:else}
      <form class="grid" onsubmit={(event) => { event.preventDefault(); credentials(); }}>
        {#if option.endpoint !== undefined}<label><span>Endpoint</span><input bind:value={form.endpoint} spellcheck="false" required /></label>{/if}
        {#if !option.protocol}<label><span>Protocol</span><select bind:value={form.protocol}><option value="chat_completions">Chat Completions</option><option value="responses">Responses</option></select></label>{/if}
        {#if option.scoped}
          <label><span>Google Cloud project</span><input bind:value={form.project} spellcheck="false" /></label>
          <label><span>Location</span><input bind:value={form.location} spellcheck="false" placeholder="e.g. us-central1" /></label>
        {:else}
          <label><span>API key{option.optional ? ' (optional: the daemon host\'s environment can supply one)' : ''}</span><input type="password" bind:value={form.key} autocomplete="off" spellcheck="false" /></label>
        {/if}
        <div class="actions">
          <button class="primary" type="submit" disabled={busy || (keyNeeded && !form.key.trim()) || (option.endpoint !== undefined && !form.endpoint.trim())}>{busy ? 'Saving…' : 'Continue'}</button>
          <button type="button" onclick={() => (step = 'choose')}>Back</button>
        </div>
      </form>
    {/if}
  {:else if step === 'model' && option}
    <form class="grid" onsubmit={(event) => { event.preventDefault(); create(); }}>
      <div class="row">
        <label class="grow"><span>Model new sessions start with</span>
          {#if list === undefined}<select disabled><option>Loading {providerLabel(option.extension)}'s models…</option></select>
          {:else if list && list.length}
            <select value={pick.model} onchange={(event) => chooseModel(event.currentTarget.value)}>{#each list as model (model.id)}<option value={model.id}>{model.label}</option>{/each}</select>
          {:else}<input bind:value={pick.model} spellcheck="false" placeholder="model id" />{/if}
        </label>
        <label><span>Effort</span>
          <select bind:value={pick.effort} disabled={!efforts.length}><option value="">default</option>{#each efforts as effort (effort)}<option value={effort}>{effort}</option>{/each}</select>
        </label>
      </div>
      <label><span>Name <em>(shown when a provider has more than one setup)</em></span><input bind:value={pick.name} maxlength="64" spellcheck="false" /></label>
      <label class="check"><input type="checkbox" bind:checked={pick.start} /> Start new sessions with it</label>
      <div class="actions">
        <button class="primary" type="submit" disabled={busy || !pick.model.trim() || !validName(pick.name) || !!settings.profiles[pick.name]}>{busy ? 'Saving…' : `Connect ${option.label}`}</button>
        {#if settings.profiles[pick.name]}<span class="bad small">{pick.name} is taken</span>{/if}
      </div>
    </form>
  {/if}
</section>

<style>
  .connect { display: flex; flex-direction: column; gap: 12px; padding: 14px; border: 1px solid var(--accent); border-radius: 10px; background: var(--surface); }
  .head { display: flex; align-items: center; justify-content: space-between; gap: 8px; } h3 { margin: 0; font-size: 1.02em; }
  .options { list-style: none; margin: 0; padding: 0; display: grid; grid-template-columns: repeat(auto-fill, minmax(210px, 1fr)); gap: 8px; }
  .option { width: 100%; height: 100%; align-items: flex-start; gap: 10px; padding: 10px 12px; text-align: left; border-radius: 8px; }
  .text { display: flex; flex-direction: column; gap: 3px; min-width: 0; } .text > span { color: var(--muted); font-size: .88em; } .option:hover { border-color: var(--accent); }
  .grid { display: grid; gap: 10px; } .row { display: flex; flex-wrap: wrap; gap: 10px; } .grow { flex: 1 1 220px; }
  label { display: flex; flex-direction: column; gap: 4px; min-width: 0; } label > span { color: var(--muted); font-size: .9em; } label em { color: var(--faint); font-style: normal; }
  .check { flex-direction: row; align-items: center; gap: 8px; } .check input { padding: 0; }
  .actions { display: flex; flex-wrap: wrap; align-items: center; gap: 6px; }
  p { margin: 0; } .bad { color: var(--danger); } .small { font-size: .9em; }
  button, input, select { font: inherit; color: var(--text); background: var(--field); border: 1px solid var(--selected); border-radius: 6px; padding: 5px 10px; min-width: 0; }
  button { cursor: pointer; display: inline-flex; align-items: center; } button:disabled, select:disabled { opacity: .45; cursor: default; }
  button:focus-visible, input:focus-visible, select:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
  .primary { background: var(--accent); color: var(--surface); border-color: var(--accent); }
  @media (max-width: 760px) { input, select { font-size: max(16px, calc(13px * var(--ui-scale, 1))); } }
</style>
