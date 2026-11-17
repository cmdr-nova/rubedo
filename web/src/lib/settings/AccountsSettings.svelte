<script lang="ts">
  import {
    ApiError,
    models,
    patchSettingsGroup,
    readAuth,
    readSettingsGroup,
    removeAccount,
    renameAccount,
    type Account,
    type Auth,
    type Model,
    type ProviderSettings,
    type ProviderSettingsPatch,
  } from '../api';
  import MenuButton from '../MenuButton.svelte';
  import ConnectProvider from './ConnectProvider.svelte';
  import ProviderCard from './ProviderCard.svelte';
  import ProviderIcon, { iconFor } from './ProviderIcon.svelte';
  import SignIn from './SignIn.svelte';
  import SignInRow from './SignInRow.svelte';
  import {
    allLimited,
    clock,
    keyName,
    moved,
    rotationModes,
    rotationPatch,
    serviceLabel,
    serviceRotation,
    signIns,
    signOutConsequence,
    status,
    type Rotation,
  } from './accounts';
  import { generic, providerLabel, services } from './providers';

  // Accounts, grouped by the service they sign in to, then one group for API
  // keys. Rotation is shown and set per service (accounts.ts maps it onto
  // the daemon's profiles); profiles themselves, endpoints and protocols stay
  // under Advanced as the per-provider cards. The page owns the providers
  // settings group and its validator: every change is one conditional patch,
  // applied in order, and a change made elsewhere (412) reloads instead of
  // overwriting.
  let { active = true }: { active?: boolean } = $props();

  let base = $state.raw<{ etag: string; value: ProviderSettings } | null>(null);
  let auth = $state.raw<Auth | null>(null);
  let catalogs = $state<Record<string, Model[] | null | undefined>>({});
  let opened = $state<Record<string, boolean>>({});
  let problem = $state('');
  let notice = $state('');
  let now = $state(Date.now());
  let queue: Promise<unknown> = Promise.resolve();

  /** A sign-in in progress, in its service's group; `again` keeps that account's place. */
  let adding = $state<{ extension: string; again?: string } | null>(null);
  /** The key/endpoint wizard: in the API keys group, or under Advanced with sign-ins too. */
  let connecting = $state<{
    where: 'keys' | 'advanced';
    preset: {
      extension: string;
      account: string;
      endpoint?: string | null;
    } | null;
  } | null>(null);
  let menus = $state<Record<string, boolean>>({});
  let confirming = $state<string | null>(null);
  let renaming = $state<{ id: string; value: string } | null>(null);
  let busy = $state(false);
  let advancedOpen = $state(false);
  let serviceSignIn = $state<string | null>(null);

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
  const showKeys = $derived(
    !!keys.length || !!keyedSetups.length || connecting?.where === 'keys',
  );
  const firstRun = $derived(
    !!base &&
      !!auth &&
      !accounts.some((account) => account.kind !== 'service') &&
      !Object.keys(profiles).length &&
      !adding &&
      !connecting,
  );
  const toolAccounts = $derived(
    accounts.filter((account) => account.kind === 'service'),
  );
  const toolLogins = $derived(
    (auth?.providers ?? []).filter((provider) => provider.kind === 'service'),
  );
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
    const siblings = Object.values(profiles).filter(
      (other) => other.extension === profile.extension,
    ).length;
    return siblings > 1 || generic(profile.extension)
      ? `${serviceLabel(profile.extension)} · ${name}`
      : `${serviceLabel(profile.extension)} · ${profile.model}`;
  }

  function fetchModels(name: string) {
    catalogs[name] = undefined;
    models(name).then(
      (list) => (catalogs[name] = list),
      () => (catalogs[name] = null),
    );
  }

  function toggle(extension: string, setups: string[]) {
    opened[extension] = !opened[extension];
    if (!opened[extension]) return;
    for (const name of setups)
      if (catalogs[name] === undefined) fetchModels(name);
  }
  // A setup made or renamed while its card is open needs its model list.
  $effect(() => {
    for (const [extension, setups] of cards)
      if (opened[extension])
        for (const name of setups) if (!(name in catalogs)) fetchModels(name);
  });

  function editSetup(name: string) {
    const extension = profiles[name].extension;
    advancedOpen = true;
    if (!opened[extension])
      toggle(extension, cards.find(([id]) => id === extension)?.[1] ?? []);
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
    ><circle cx="8" cy="15" r="4" /><path
      d="M10.8 12.2 20 3M16 7l3 3M14 9l2 2"
    /></svg
  >{/snippet}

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
        <label class="grow"
          ><span class="sr">New name for {account.label}</span><input
            bind:value={renaming.value}
            maxlength="120"
            {@attach (node) => node.select()}
          /></label
        >
        <button
          class="primary"
          type="submit"
          disabled={busy || !renaming.value.trim()}>Save</button
        ><button type="button" onclick={() => (renaming = null)}>Cancel</button>
      </form>
    {:else}
      <div class="line">
        {#if rotating}<span class="rank" aria-label={`number ${position + 1}`}
            >{position + 1}</span
          >{/if}
        {#if account.kind === 'key'}<ProviderIcon
            name={iconFor({
              extension: account.provider,
              endpoint: account.endpoint,
            })}
            label={keyName(account)}
            size={14}
          />{/if}
        <span class="who"
          ><strong>{account.label}</strong>{#if account.plan}<span class="tag"
              >{account.plan}</span
            >{:else if account.kind === 'key' && keyName(account).toLowerCase() !== account.label.toLowerCase()}<span
              class="tag">{keyName(account)}</span
            >{/if}{#if env}<span class="tag">from environment</span>{/if}</span
        >
        {#if state.kind === 'sign-in' && login && adding?.again !== account.id}<button
            class="primary small"
            onclick={() =>
              (adding = { extension: account.provider, again: account.id })}
            >Sign in again</button
          >{/if}
        <span
          class="state {state.kind}"
          class:fixable={state.kind === 'sign-in' &&
            !!login &&
            adding?.again !== account.id}>{state.text}</span
        >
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
                    )}>Move up</button
                >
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
                    )}>Move down</button
                >
              </li>{/if}
            <li>
              <button
                onclick={() =>
                  act(
                    account,
                    () => (renaming = { id: account.id, value: account.label }),
                  )}>Rename</button
              >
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
                    )}>Sign in again</button
                >
              </li>{/if}
            <li>
              <button
                class="danger"
                onclick={() => act(account, () => (confirming = account.id))}
                >Sign out…</button
              >
            </li>
          </MenuButton>
        {/if}
      </div>
    {/if}
    {#if confirming === account.id}
      <div class="confirm" role="group" aria-label="Confirm sign-out">
        <p>
          <strong>Sign out {account.label}?</strong>
          {signOutConsequence(account, accounts)}
        </p>
        <div class="actions">
          <button
            class="danger-fill"
            disabled={busy}
            onclick={() => signOut(account)}>Sign out</button
          ><button onclick={() => (confirming = null)}>Keep</button>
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

<div class="pane">
  <p class="muted lead">Pick a model anywhere; albedo picks the account.</p>
  {#if notice}<div class="banner" role="status">{notice}</div>{/if}
  {#if problem}<div class="banner bad" role="alert">{problem}</div>{/if}

  {#if !base || !auth}<p class="muted">Loading accounts…</p>
  {:else if firstRun}
    <div class="first">
      <h3>Sign in to start</h3>
      <p class="muted">Your subscription works. No API key needed.</p>
      <div class="big">
        {#each services.filter( (service) => loginFor(service.extension) ) as service (service.extension)}
          <button onclick={() => (adding = { extension: service.extension })}
            ><ProviderIcon
              name={iconFor({ extension: service.extension })}
              label={service.label}
              size={22}
            /><span class="text"
              ><strong>{service.label}</strong><span>{service.blurb}</span
              ></span
            ></button
          >
        {/each}
      </div>
      <button
        class="link"
        onclick={() => (connecting = { where: 'keys', preset: null })}
        >Use an API key or endpoint instead</button
      >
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
                    setRotation(extension, order, mode.id)}>{mode.label}</button
                >{/each}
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
            >+ Add another {label} account</button
          >
        {/if}
      </section>
    {/each}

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
                <span class="who"
                  ><strong>{name}</strong><span class="tag"
                    >{providerLabel(profile.extension)}</span
                  ><span class="faint">key saved on this setup</span></span
                >
                <button class="small" onclick={() => editSetup(name)}
                  >Edit</button
                >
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
            >+ Add a key</button
          >
        {/if}
      </section>
    {/if}

    {#if unconnected.length || !showKeys}
      <section class="more" aria-label="Not connected">
        <h4>Not connected</h4>
        <div class="actions">
          {#each unconnected as extension (extension)}<button
              disabled={!!adding}
              onclick={() => (adding = { extension })}
              ><ProviderIcon
                name={iconFor({ extension })}
                label={serviceLabel(extension)}
                size={14}
                bare
              /> Sign in to {serviceLabel(extension)}</button
            >{/each}
          {#if !showKeys}<button
              onclick={() => (connecting = { where: 'keys', preset: null })}
              >{@render keyMark()} API key</button
            >{/if}
        </div>
      </section>
    {/if}

    {#if Object.keys(profiles).length}
      <div class="start">
        <label
          ><span>New sessions start on</span>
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
          </select></label
        >
        <p class="hint">
          Any session can switch with <code>/model</code>.
        </p>
      </div>
    {/if}
  {/if}

  {#if base && auth && (toolAccounts.length || toolLogins.length)}
    <section class="more" aria-label="Tool sign-ins">
      <h4>Tool sign-ins</h4>
      <p class="hint">
        Accounts extensions use for things other than answering, such as Colab
        runtimes.
      </p>
      {#each toolAccounts as account (account.id)}
        <div class="tool">
          <ProviderIcon
            name={account.provider}
            label={account.label}
            size={14}
          /><span class="grow"
            ><strong>{account.label}</strong>
            <span class="faint">{account.detail}</span></span
          >{#if account.source !== 'env'}<button
              disabled={busy}
              onclick={() => accountAction(() => removeAccount(account.id))}
              >Sign out</button
            >{/if}
        </div>
      {/each}
      {#if serviceSignIn}
        {@const provider = toolLogins.find((item) => item.id === serviceSignIn)}
        {#if provider}<SignIn
            {provider}
            ondone={async () => {
              serviceSignIn = null;
              await reloadAuth();
            }}
            oncancel={() => (serviceSignIn = null)}
          />{/if}
      {:else if toolLogins.length}
        <div class="actions">
          {#each toolLogins as provider (provider.id)}<button
              onclick={() => (serviceSignIn = provider.id)}
              >{provider.label.replace(/^add\s+/i, 'Add ')}</button
            >{/each}
        </div>
      {/if}
    </section>
  {/if}

  {#if base && auth}
    <details class="advanced" bind:open={advancedOpen}>
      <summary
        >Advanced <span class="faint">endpoints, protocols, named setups</span
        ></summary
      >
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
              open={!!opened[extension]}
              ontoggle={() => toggle(extension, setups)}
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
              >Connect a provider</button
            >
          </div>{/if}
      </div>
    </details>
  {/if}
</div>

<style>
  .pane {
    display: flex;
    flex-direction: column;
    gap: 14px;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale, 1));
  }
  p {
    margin: 0;
  }
  .muted {
    color: var(--muted);
    line-height: 1.5;
  }
  .lead {
    margin-top: -16px;
    margin-bottom: 4px;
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
    text-transform: uppercase;
    letter-spacing: 0.06em;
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
  .tool {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 8px;
    padding: 8px 12px;
    border: 1px solid var(--selected);
    border-radius: 8px;
    background: var(--surface);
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
    .line {
      gap: 8px;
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
