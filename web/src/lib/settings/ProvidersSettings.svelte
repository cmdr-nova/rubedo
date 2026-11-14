<script lang="ts">
  import {
    ApiError,
    models,
    patchSettingsGroup,
    readAuth,
    readSettingsGroup,
    removeAccount,
    type Auth,
    type Model,
    type ProviderSettings,
    type ProviderSettingsPatch,
  } from '../api';
  import ConnectProvider from './ConnectProvider.svelte';
  import ProviderCard from './ProviderCard.svelte';
  import SignIn from './SignIn.svelte';
  import ProviderIcon from './ProviderIcon.svelte';
  import { generic, providerLabel } from './providers';

  // Providers, not profiles: one card per provider holds its setups (daemon
  // profiles), its accounts, and the model each setup starts sessions with.
  // The page owns the providers settings group and its validator: every
  // change is one conditional patch, applied in order, and a change made
  // elsewhere (412) reloads instead of overwriting.
  let { active = true }: { active?: boolean } = $props();

  let base = $state.raw<{ etag: string; value: ProviderSettings } | null>(null);
  let auth = $state.raw<Auth | null>(null);
  let catalogs = $state<Record<string, Model[] | null | undefined>>({});
  let opened = $state<Record<string, boolean>>({});
  let connecting = $state<{
    preset: {
      extension: string;
      account: string;
      endpoint?: string | null;
    } | null;
  } | null>(null);
  let problem = $state('');
  let notice = $state('');
  let serviceSignIn = $state<string | null>(null);
  let queue: Promise<unknown> = Promise.resolve();

  $effect(() => {
    if (active) load();
  });

  const message = (error: unknown) =>
    error instanceof Error ? error.message : String(error);

  async function load() {
    try {
      const [settings, accounts] = await Promise.all([
        readSettingsGroup<ProviderSettings>('providers'),
        readAuth(),
      ]);
      base = settings;
      auth = accounts;
    } catch (error) {
      problem = message(error);
    }
  }

  async function reloadAuth() {
    try {
      auth = await readAuth();
    } catch (error) {
      problem = message(error);
    }
    try {
      base = await readSettingsGroup<ProviderSettings>('providers');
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
        for (const name of Object.keys(patch.profiles ?? {}))
          if (patch.profiles?.[name] && 'endpoint' in patch.profiles[name]!)
            delete catalogs[name];
        for (const [from, to] of Object.entries(patch.renames ?? {})) {
          catalogs[to] = catalogs[from];
          delete catalogs[from];
        }
        if (patch.renames || patch.profiles)
          auth = await readAuth().catch(() => auth);
        return true;
      } catch (error) {
        if (error instanceof ApiError && error.status === 412) {
          await load();
          problem =
            'Provider settings changed elsewhere; this page now shows them as they are. Nothing was overwritten.';
        } else problem = message(error);
        return false;
      }
    });
    queue = run.catch(() => {});
    return run;
  }

  const profiles = $derived(base?.value.profiles ?? {});
  // Cards: every extension a setup uses, plus model sign-ins nothing uses yet.
  const cards = $derived.by(() => {
    const out = new Map<string, string[]>();
    for (const [name, profile] of Object.entries(profiles))
      out.set(
        profile.extension,
        [...(out.get(profile.extension) ?? []), name].sort(),
      );
    for (const account of auth?.accounts ?? [])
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
  const services = $derived(
    (auth?.accounts ?? []).filter((account) => account.kind === 'service'),
  );
  const serviceLogins = $derived(
    (auth?.providers ?? []).filter((provider) => provider.kind === 'service'),
  );

  function optionLabel(name: string): string {
    const profile = profiles[name];
    const siblings = Object.values(profiles).filter(
      (other) => other.extension === profile.extension,
    ).length;
    return siblings > 1 || generic(profile.extension)
      ? `${providerLabel(profile.extension)} · ${name}`
      : providerLabel(profile.extension);
  }

  function toggle(extension: string, setups: string[]) {
    opened[extension] = !opened[extension];
    if (!opened[extension]) return;
    for (const name of setups) {
      if (catalogs[name] !== undefined) continue;
      catalogs[name] = undefined;
      models(name).then(
        (list) => (catalogs[name] = list),
        () => (catalogs[name] = null),
      );
    }
  }
  // A setup made or renamed while its card is open needs its model list.
  $effect(() => {
    for (const [extension, setups] of cards)
      if (opened[extension])
        for (const name of setups)
          if (!(name in catalogs)) {
            catalogs[name] = undefined;
            models(name).then(
              (list) => (catalogs[name] = list),
              () => (catalogs[name] = null),
            );
          }
  });
</script>

<div class="pane">
  <p class="muted">
    Who answers your sessions, which account each provider signs in with, and
    the model new sessions start on.
  </p>
  {#if notice}<div class="banner" role="status">{notice}</div>{/if}
  {#if problem}<div class="banner bad" role="alert">{problem}</div>{/if}

  {#if !base || !auth}<p class="muted">Loading providers…</p>
  {:else}
    {#if Object.keys(profiles).length}
      <label class="start"
        ><span>New sessions start with</span>
        <select
          value={base.value.default_profile ?? ''}
          onchange={(event) =>
            save({ default_profile: event.currentTarget.value || null })}
        >
          {#if !base.value.default_profile}<option value=""
              >nothing chosen</option
            >{/if}
          {#each Object.keys(profiles).sort() as name (name)}<option
              value={name}>{optionLabel(name)}</option
            >{/each}
        </select>
      </label>
    {/if}

    {#if connecting}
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
          accounts={auth.accounts}
          login={auth.providers.find(
            (provider) =>
              provider.id === extension && provider.kind === 'model',
          )}
          {catalogs}
          open={!!opened[extension]}
          ontoggle={() => toggle(extension, setups)}
          {save}
          {reloadAuth}
          onproblem={(text) => (problem = text)}
          onsetup={(account, endpoint) => {
            connecting = { preset: { extension, account, endpoint } };
          }}
        />
      {:else}
        {#if !connecting}<div class="empty">
            <p>No provider is connected yet. Connect one to start sessions.</p>
          </div>{/if}
      {/each}
    </div>

    {#if !connecting}<div class="actions">
        <button class="primary" onclick={() => (connecting = { preset: null })}
          >Connect a provider</button
        >
      </div>{/if}

    {#if services.length || serviceLogins.length}
      <section class="others" aria-label="Other accounts">
        <h4>Other accounts</h4>
        <p class="muted small">
          Accounts extensions use for things other than answering, such as Colab
          runtimes.
        </p>
        {#each services as account (account.id)}
          <div class="other">
            <ProviderIcon
              name={account.provider}
              label={account.label}
              size={14}
            /><span class="grow"
              ><strong>{account.label}</strong>
              <span class="faint">{account.detail}</span></span
            >{#if account.source !== 'env'}<button
                onclick={async () => {
                  try {
                    await removeAccount(account.id);
                  } catch (error) {
                    problem = message(error);
                  }
                  await reloadAuth();
                }}>Remove</button
              >{/if}
          </div>
        {/each}
        {#if serviceSignIn}
          {@const provider = serviceLogins.find(
            (item) => item.id === serviceSignIn,
          )}
          {#if provider}<SignIn
              {provider}
              ondone={async () => {
                serviceSignIn = null;
                await reloadAuth();
              }}
              oncancel={() => (serviceSignIn = null)}
            />{/if}
        {:else}
          <div class="actions">
            {#each serviceLogins as provider (provider.id)}<button
                onclick={() => (serviceSignIn = provider.id)}
                >{provider.label.replace(/^add\s+/i, 'Add ')}</button
              >{/each}
          </div>
        {/if}
      </section>
    {/if}
  {/if}
</div>

<style>
  .pane {
    display: flex;
    flex-direction: column;
    gap: 16px;
    color: var(--text);
    font-size: calc(13px * var(--ui-scale, 1));
  }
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
  .small {
    font-size: 0.9em;
  }
  .start {
    display: flex;
    flex-direction: column;
    gap: 4px;
    max-width: 420px;
  }
  .start > span {
    color: var(--muted);
    font-size: 0.9em;
  }
  .cards {
    display: flex;
    flex-direction: column;
    gap: 10px;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
  }
  .others {
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding-top: 6px;
  }
  h4 {
    margin: 0;
    color: var(--muted);
    font-size: 0.8em;
    text-transform: uppercase;
    letter-spacing: 0.06em;
    font-weight: 600;
  }
  .grow {
    flex: 1;
    min-width: 0;
  }
  .other {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 8px 12px;
    border: 1px solid var(--selected);
    border-radius: 8px;
    background: var(--surface);
  }
  .banner {
    padding: 12px;
    border: 1px solid var(--selected);
    border-radius: 8px;
  }
  .bad {
    border-color: var(--danger);
  }
  .empty {
    color: var(--muted);
    padding: 14px 16px;
    border: 1px dashed var(--selected);
    border-radius: 8px;
  }
  button,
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
  }
  button:focus-visible,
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
    select {
      font-size: max(16px, calc(13px * var(--ui-scale, 1)));
    }
  }
</style>
