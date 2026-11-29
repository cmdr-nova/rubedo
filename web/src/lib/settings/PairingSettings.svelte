<script lang="ts">
  import { onMount } from 'svelte';
  import {
    ApiError,
    changeHostedBrowser,
    changePairingAddresses,
    hostedBrowserSettings,
    inviteHostedBrowser,
    stopHostedAccess,
    type HostedBrowser,
  } from '../api';
  import { computerID } from '../hosted-invitation';
  import {
    addressChange,
    builtinRelay,
    relayWouldChange,
  } from './pairing-addresses';
  import SettingsPanel from './SettingsPanel.svelte';

  let listing = $state<Awaited<ReturnType<typeof hostedBrowserSettings>>>();
  let busy = $state(false);
  let error = $state('');
  let inviteName = $state('');
  // Undefined until edited, so the fields follow the saved addresses.
  let webUrl = $state<string>();
  let relay = $state<string>();
  // The listing as it was when an address was first edited. A refresh keeps
  // the edits, so the change has to name what the user was looking at.
  let editingFrom = $state<typeof listing>();

  function edit(field: 'web' | 'relay', value: string) {
    editingFrom ??= listing;
    if (field === 'web') webUrl = value;
    else relay = value;
  }
  let invitation = $state<{
    link: string;
    expires: number;
    endpoint: string;
    relay: string;
  }>();
  let copied = $state(false);
  let editing = $state('');
  let editedName = $state('');
  let confirming = $state<{ browser: HostedBrowser } | 'stop'>();

  onMount(() => {
    const read = new AbortController();
    void refresh(read.signal);
    const onFocus = () => {
      if (!busy) void refresh(read.signal);
    };
    window.addEventListener('focus', onFocus);
    return () => {
      window.removeEventListener('focus', onFocus);
      read.abort();
    };
  });

  function report(errorValue: unknown) {
    error =
      errorValue instanceof Error ? errorValue.message : String(errorValue);
  }

  async function refresh(signal?: AbortSignal) {
    try {
      const updated = await hostedBrowserSettings(signal);
      if (!signal?.aborted) {
        listing = updated;
        // The daemon drops an open invitation when pairing is turned off or
        // the relay moves, here or from the CLI.
        if (
          invitation &&
          (!updated.enabled || updated.relay !== invitation.relay)
        )
          invitation = undefined;
        // A failed background refresh must not linger over a fresh list.
        if (!busy) error = '';
      }
    } catch (failure) {
      if (!signal?.aborted) {
        if (failure instanceof ApiError && [401, 403].includes(failure.status))
          listing = undefined;
        report(failure);
      }
    }
  }

  async function apply(action?: () => Promise<void>) {
    if (busy) return;
    busy = true;
    error = '';
    try {
      await action?.();
    } catch (failure) {
      report(failure);
    } finally {
      await refresh();
      busy = false;
    }
  }

  async function create() {
    await apply(async () => {
      const saved = listing;
      if (!saved) return;
      // Save edited addresses first, so the invitation carries them. The
      // change is made from the addresses shown when editing began, so the
      // daemon refuses it if they changed elsewhere since.
      const from = editingFrom ?? saved;
      const change = addressChange(from, { web_url: webUrl, relay });
      if (Object.keys(change).length) {
        try {
          const now = await changePairingAddresses(from.etag, change);
          // The daemon cancels an open invitation when the relay moves.
          if (now.relay !== saved.relay) invitation = undefined;
        } catch (failure) {
          // Show what the addresses are now instead of the stale edits.
          if (failure instanceof ApiError && failure.status === 412)
            webUrl = relay = editingFrom = undefined;
          throw failure;
        }
      }
      webUrl = relay = editingFrom = undefined;
      const value = await inviteHostedBrowser(inviteName.trim());
      const { web_url: page, ...fields } = value;
      const encoded = btoa(JSON.stringify({ ...fields, v: 1 }))
        .replaceAll('+', '-')
        .replaceAll('/', '_')
        .replace(/=+$/, '');
      invitation = {
        link: page + '#pair=' + encoded,
        expires: value.expires_at,
        endpoint: value.endpoint_id,
        relay: value.relay,
      };
      copied = false;
      inviteName = '';
    });
  }

  async function copy(link: string) {
    try {
      await navigator.clipboard.writeText(link);
      copied = true;
    } catch {
      error = 'couldn’t copy. select the link and copy it yourself.';
    }
  }

  function rename(browser: HostedBrowser) {
    void apply(async () => {
      await changeHostedBrowser(browser.id, editedName);
      editing = '';
    });
  }

  function confirm() {
    const choice = confirming;
    if (!choice) return;
    void apply(async () => {
      if (choice === 'stop') {
        await stopHostedAccess();
        invitation = undefined;
      } else {
        await changeHostedBrowser(choice.browser.id);
      }
      confirming = undefined;
    });
  }

  function date(seconds: number) {
    return new Date(seconds * 1000)
      .toLocaleString(undefined, {
        month: 'short',
        day: 'numeric',
        hour: 'numeric',
        minute: '2-digit',
      })
      .toLowerCase();
  }

  function time(seconds: number) {
    return new Date(seconds * 1000)
      .toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' })
      .toLowerCase();
  }
</script>

{#snippet confirmation(action: string)}
  <div class="actions">
    <button disabled={busy} onclick={() => (confirming = undefined)}
      >cancel</button
    >
    <button class="danger" disabled={busy} onclick={confirm}>{action}</button>
  </div>
{/snippet}

{#if error}
  <p class="warn" role="alert">{error}</p>
{/if}

{#if listing}
  <div class="panels">
    <SettingsPanel label="pairing">
      <div class="group-head">
        <p class="state" data-pairing={listing.enabled ? 'on' : 'off'}>
          <span class="dot" class:on={listing.enabled}></span>
          {listing.enabled ? 'pairing is on' : 'pairing is off'}
          <span class="sub"
            >· {listing.enabled
              ? 'paired apps can connect to this computer'
              : 'paired apps can’t connect until you create an invitation'}</span
          >
        </p>
        {#if listing.enabled && confirming !== 'stop'}
          <button disabled={busy} onclick={() => (confirming = 'stop')}
            >disable</button
          >
        {/if}
      </div>
      {#if confirming === 'stop'}
        <p class="muted">
          disable pairing? every paired app disconnects and an open invitation
          stops working. they stay on the list, and creating an invitation turns
          pairing back on for all of them.
        </p>
        {@render confirmation('disable pairing')}
      {/if}
      <form
        class="group"
        onsubmit={(event) => {
          event.preventDefault();
          void create();
        }}
      >
        <h4>invite an app</h4>
        <label
          ><span>name <em>(optional)</em></span><input
            id="invitation-name"
            bind:value={inviteName}
            maxlength={80}
            placeholder="work laptop"
          /></label
        >
        <div class="addresses">
          <label
            ><span>web address</span><input
              id="pairing-web-url"
              type="url"
              maxlength={512}
              placeholder="https://app.albedo.sh"
              value={webUrl ?? listing.web_url}
              oninput={(event) => edit('web', event.currentTarget.value)}
            /></label
          >
          <label
            ><span>relay</span><input
              id="pairing-relay"
              type="url"
              maxlength={512}
              placeholder={builtinRelay}
              aria-describedby="relay-note"
              value={relay ?? listing.relay}
              oninput={(event) => edit('relay', event.currentTarget.value)}
            /></label
          >
        </div>
        {#if relayWouldChange(listing.relay, relay)}
          <p class="warn" id="relay-note">
            a new relay disconnects every paired app. each one needs a new
            invitation.
          </p>
        {/if}
        <div class="inline">
          <button class="primary" disabled={busy}>create invitation</button>
          <span class="sub"
            >pairs one app · lasts five minutes · replaces the last invitation</span
          >
        </div>
      </form>
      {#if invitation}
        <div class="card">
          <div class="head">
            <strong>invitation ready</strong>
            <span class="tag">expires {time(invitation.expires)}</span>
          </div>
          <div class="inline">
            <input
              class="grow"
              id="invitation-link"
              aria-label="invitation link"
              readonly
              value={invitation.link}
              onclick={(event) => event.currentTarget.select()}
            />
            <button onclick={() => invitation && void copy(invitation.link)}
              >{copied ? 'copied' : 'copy link'}</button
            >
            <a
              class="button"
              href={invitation.link}
              target="_blank"
              rel="noopener noreferrer">open link</a
            >
          </div>
          <p class="sub">
            open the link in the app you want to pair and check it shows
            computer ID <code>{computerID(invitation.endpoint)}</code>. anyone
            with the link can pair, so keep it private.
          </p>
        </div>
      {/if}
    </SettingsPanel>

    <SettingsPanel label="paired apps">
      <div class="group-head">
        <h4>paired apps</h4>
        <button disabled={busy} onclick={() => apply()}>refresh</button>
      </div>
      <ul class="cards">
        {#each listing.browsers as browser (browser.id)}
          <li class="card">
            <div class="head">
              <strong>{browser.name}</strong>
              <div class="actions end">
                <button
                  disabled={busy}
                  onclick={() => {
                    editing = browser.id;
                    editedName = browser.name;
                  }}>rename</button
                >
                <button
                  class="danger"
                  disabled={busy}
                  onclick={() => (confirming = { browser })}>remove</button
                >
              </div>
            </div>
            <p class="sub">
              paired {date(browser.paired_at)} · last connected {date(
                browser.last_connected_at,
              )}
            </p>
            <p class="sub faint">
              <span class="visually-hidden">pairing ID</span><code
                >{browser.id}</code
              >
            </p>
            {#if confirming !== undefined && confirming !== 'stop' && confirming.browser.id === browser.id}
              <p class="muted">
                remove {browser.name}? it disconnects now and can’t reconnect
                without a new invitation.
              </p>
              {@render confirmation('remove')}
            {/if}
            {#if editing === browser.id}
              <form
                class="inline"
                onsubmit={(event) => {
                  event.preventDefault();
                  rename(browser);
                }}
              >
                <input
                  class="grow"
                  id="rename-browser"
                  aria-label="new name"
                  bind:value={editedName}
                  maxlength={80}
                  required
                />
                <button disabled={busy || !editedName.trim()}>save</button>
                <button type="button" onclick={() => (editing = '')}
                  >cancel</button
                >
              </form>
            {/if}
          </li>
        {:else}
          <li class="muted">nothing is paired with this computer yet.</li>
        {/each}
      </ul>
    </SettingsPanel>
  </div>
{:else if !error}
  <p class="muted" role="status">loading pairings…</p>
{:else}
  <button
    onclick={() => {
      error = '';
      void refresh();
    }}>try again</button
  >
{/if}

<style>
  p,
  h4 {
    margin: 0;
  }
  .panels {
    display: grid;
    gap: 12px;
    min-width: 0;
  }
  .muted,
  .sub {
    color: var(--muted);
    line-height: 1.5;
  }
  .sub {
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .faint {
    color: var(--faint);
  }
  .warn {
    color: var(--danger);
  }
  h4 {
    color: var(--muted);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .group {
    display: flex;
    flex-direction: column;
    gap: 10px;
  }
  .group-head,
  .head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 6px 8px;
  }
  .state {
    display: flex;
    flex-wrap: wrap;
    align-items: baseline;
    gap: 0 6px;
    color: var(--text);
    font-weight: var(--weight-medium);
  }
  .state .sub {
    font-weight: var(--weight-regular);
  }
  .dot {
    align-self: center;
    width: 8px;
    height: 8px;
    background: var(--faint);
    border-radius: 50%;
  }
  .dot.on {
    background: var(--added);
  }
  label {
    display: grid;
    gap: 4px;
    min-width: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  em {
    color: var(--faint);
    font-style: normal;
  }
  .addresses {
    display: grid;
    grid-template-columns: repeat(auto-fit, minmax(min(100%, 220px), 1fr));
    gap: 10px;
  }
  .cards {
    display: flex;
    flex-direction: column;
    gap: 8px;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .card {
    display: flex;
    flex-direction: column;
    gap: 8px;
    min-width: 0;
    padding: 12px 14px;
    background: var(--surface);
    border: 1px solid var(--selected);
    border-radius: 8px;
    overflow-wrap: anywhere;
  }
  .tag {
    padding: 1px 7px;
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: 999px;
  }
  code {
    padding: 1px 5px;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    background: var(--field);
    border-radius: 5px;
    overflow-wrap: anywhere;
  }
  .faint code {
    padding: 0;
    color: var(--faint);
    background: none;
  }
  .actions,
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 6px 8px;
  }
  .actions.end {
    margin-left: auto;
  }
  .grow {
    flex: 1 1 220px;
    min-width: 0;
  }
  button,
  .button,
  input {
    padding: 6px 10px;
    color: var(--text);
    font: inherit;
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
  }
  input {
    width: 100%;
    min-width: 0;
    background: var(--well);
    /* Below 16px, iOS zooms the page when the field takes focus. */
    font-size: max(16px, calc(var(--type-md) * var(--ui-scale)));
  }
  input::placeholder {
    color: var(--faint);
  }
  button,
  .button {
    cursor: pointer;
    text-decoration: none;
  }
  /* A link sized as a button sits on the same line as the buttons beside it. */
  .button {
    display: inline-flex;
    align-items: center;
  }
  button:hover:not(:disabled),
  .button:hover {
    background: var(--selected);
  }
  button:disabled {
    opacity: 0.6;
    cursor: default;
  }
  .primary {
    color: var(--accent);
    font-weight: var(--weight-medium);
    background: var(--open-tint);
    border-color: transparent;
  }
  .danger {
    color: var(--danger);
  }
  .visually-hidden {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  @media (pointer: coarse) {
    button,
    .button,
    input {
      min-height: 44px;
    }
  }
</style>
