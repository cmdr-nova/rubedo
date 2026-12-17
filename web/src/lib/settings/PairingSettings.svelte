<script lang="ts">
  import { onMount } from 'svelte';
  import { type PairedBrowser } from '../api';
  import { computerID } from '../pairing/invitation';
  import { paired } from '../pairing/mode';
  import type { QrCode } from '../pairing/qr';
  import {
    pairingKey,
    settleSignerRelay,
    stageSignerRelay,
  } from '../pairing/pairing-key';
  import {
    adoptConnection,
    proveRelay,
    recheckMove,
    settleMove,
    type Proof,
  } from '../pairing/iroh-transport';
  import { onApiReconnect } from '../api/transport';
  import {
    nameFits,
    relayChange,
    settledEdits,
    shownRelay,
    trimName,
  } from './pairing-addresses';
  import { PairingStore, type PairedLink } from './pairing.svelte';
  import SettingsPanel from './SettingsPanel.svelte';

  function signer() {
    const id = localStorage.getItem(pairingKey);
    if (!id) throw new Error('this browser has no saved pairing.');
    return id;
  }

  const link: PairedLink | undefined = paired
    ? {
        stage: (move) => stageSignerRelay(signer(), move),
        drop: (move) => settleSignerRelay(signer(), move, false),
        prove: (relay, until, signal) =>
          proveRelay(signer(), relay, until, signal),
        async settle(proof, move) {
          const connection = proof as Proof;
          const outcome = await settleMove(signer(), connection.client, move);
          if (outcome === 'moved') adoptConnection(connection);
          else connection.close();
          if (outcome === 'pending' || outcome === 'unknown') {
            // The connection in use finds out once the computer decides.
            recheckMove();
            return 'unknown';
          }
          return outcome;
        },
      }
    : undefined;

  const settings = new PairingStore(link);
  let inviteName = $state('');
  // Undefined until edited, so the fields follow the saved addresses.
  let webUrl = $state<string>();
  let relay = $state<string>();
  // The listing as it was when an address was first edited. A refresh keeps
  // the edits, so the change has to name what the user was looking at.
  let editingFrom = $state<typeof settings.listing>();

  function edit(field: 'web' | 'relay', value: string) {
    editingFrom ??= settings.listing;
    if (field === 'web') webUrl = value;
    else relay = value;
  }
  let copied = $state(false);

  // The encoder loads only once an invitation needs its code. A code shows
  // only beside the link it was drawn from, so a replaced, used, or expired
  // invitation takes its code with it.
  let encoder: Promise<typeof import('../pairing/qr')> | undefined;
  let drawn = $state<{ link: string; code: QrCode }>();
  const qr = $derived(
    drawn && drawn.link === settings.invitation?.link ? drawn.code : undefined,
  );
  $effect(() => {
    const link = settings.invitation?.link;
    if (!link) return;
    let current = true;
    encoder ??= import('../pairing/qr');
    encoder.then(
      ({ qrCode }) => {
        const code = qrCode(link);
        if (current && code) drawn = { link, code };
      },
      () => {
        // The link still works without its code. The next invitation tries
        // again.
        encoder = undefined;
      },
    );
    return () => {
      current = false;
    };
  });
  let editing = $state('');
  let editedName = $state('');
  let confirming = $state<{ browser: PairedBrowser } | 'stop'>();

  onMount(() => {
    const read = new AbortController();
    void settings.refresh(read.signal);
    const onFocus = () => {
      if (!settings.busy && settings.phase === 'ready')
        void settings.refresh(read.signal);
    };
    window.addEventListener('focus', onFocus);
    const stop = onApiReconnect(async () => {
      const sent = await settings.reconnect();
      // A change whose answer was lost may have happened. Edits it carried
      // out are done, and keeping them would name addresses that changed.
      // Edits it never sent stay as typed.
      const now = settings.listing;
      if (!now || !sent) return;
      const kept = settledEdits(now, { web_url: webUrl, relay }, sent);
      if (!kept.applied) return;
      webUrl = kept.draft.web_url;
      relay = kept.draft.relay;
      editingFrom =
        webUrl === undefined && relay === undefined ? undefined : now;
    });
    return () => {
      window.removeEventListener('focus', onFocus);
      stop();
      read.abort();
      settings.dispose();
    };
  });

  function forget() {
    webUrl = relay = editingFrom = undefined;
  }

  function create() {
    void settings.create(inviteName, { web_url: webUrl, relay }, editingFrom, {
      onSaved: forget,
      onInvited: () => {
        copied = false;
        inviteName = '';
      },
      // Show what the addresses are now instead of the stale edits.
      onStale: forget,
    });
  }

  async function copy(link: string) {
    try {
      await navigator.clipboard.writeText(link);
      copied = true;
    } catch {
      settings.error = 'couldn’t copy. select the link and copy it yourself.';
    }
  }

  function rename(browser: PairedBrowser) {
    void settings.rename(browser, editedName, () => (editing = ''));
  }

  function confirm() {
    const choice = confirming;
    if (!choice) return;
    const done = () => (confirming = undefined);
    if (choice === 'stop') void settings.disable(done);
    else void settings.remove(choice.browser, done);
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

{#snippet where(relay: string)}
  {#if relay}<code>{relay}</code>{:else}the closest public relay{/if}
{/snippet}

{#snippet confirmation(action: string)}
  <div class="actions">
    <button disabled={settings.busy} onclick={() => (confirming = undefined)}>
      cancel
    </button>
    <button class="danger" disabled={settings.busy} onclick={confirm}>
      {action}
    </button>
  </div>
{/snippet}

{#if settings.error}
  <p class="warn" role="alert">{settings.error}</p>
{/if}

{#if settings.phase === 'paused'}
  <div class="card notice" role="status" data-phase="paused">
    <p class="state">
      <span class="dot"></span>pairing is off
    </p>
    <p class="sub">
      this browser disconnected with it. to turn pairing back on, run <code>
        albedo pair
      </code> on your computer, or create an invitation in its settings. this browser
      then reconnects on its own.
    </p>
  </div>
{:else if settings.phase === 'unknown'}
  <div class="card notice" role="alert" data-phase="unknown">
    <p class="state">
      <span class="dot"></span>connection lost
    </p>
    <p class="sub">
      {#if settings.move}
        the connection closed before your computer confirmed the move, so the
        relay may or may not have changed. this browser keeps both relays and
        reconnects through the one that works. check here again then.
      {:else}
        the connection closed before your computer answered, so the change may
        not have been saved. this browser reconnects when it can. check here
        again then.
      {/if}
    </p>
  </div>
{:else if settings.listing}
  {@const listing = settings.listing}
  {@const move = settings.move}
  {@const change = relayChange(
    listing.relay,
    shownRelay(listing),
    relay,
    listing.default_relay,
  )}
  <div class="panels">
    {#if move}
      <div
        class="card notice"
        role={move.step === 'unchanged' ? 'alert' : 'status'}
        data-move={move.step}
        data-why={move.step === 'unchanged' ? move.why : undefined}
      >
        <p class="state">
          <span
            class="dot"
            class:on={move.step === 'moved'}
            class:off={move.step === 'unchanged'}
          ></span>
          {#if move.step === 'moved'}
            moved to the new relay
          {:else if move.step === 'unchanged'}
            relay not changed
          {:else}
            moving to the new relay
          {/if}
        </p>
        <p class="sub">
          {#if move.step === 'preparing'}
            waiting for your computer to reach {@render where(move.relay)}. the
            old relay stays in use meanwhile.
          {:else if move.step === 'connecting'}
            connecting this browser through <code>{move.relay}</code>. the old
            relay stays in use meanwhile.
          {:else if move.step === 'confirming'}
            connected through <code>{move.relay}</code>. waiting for your
            computer to confirm the move.
          {:else if move.step === 'moved'}
            this browser now connects through <code>{move.relay}</code>. other
            paired apps need a new invitation.
          {:else if move.step === 'unchanged'}
            {#if move.why === 'computer'}
              your computer couldn’t reach {@render where(move.relay)}.
            {:else if move.why === 'browser'}
              this browser couldn’t reach {@render where(move.relay)}.
            {:else if move.why === 'expired'}
              the move wasn’t confirmed in time.
            {:else}
              the connection dropped before the move started.
            {/if}
            the old relay is still in use, and nothing changed.
          {/if}
        </p>
      </div>
    {/if}
    <SettingsPanel label="pairing">
      <div class="group-head">
        <p class="state" data-pairing={listing.enabled ? 'on' : 'off'}>
          <span class="dot" class:on={listing.enabled}></span>
          {listing.enabled ? 'pairing is on' : 'pairing is off'}
          <span class="sub">
            · {listing.enabled
              ? 'paired apps can connect to this computer'
              : 'paired apps can’t connect until you create an invitation'}
          </span>
        </p>
        {#if listing.enabled && confirming !== 'stop'}
          <button
            disabled={settings.busy}
            onclick={() => (confirming = 'stop')}
          >
            disable
          </button>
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
          create();
        }}
      >
        <h4>invite an app</h4>
        <label>
          <span>name <em>(optional)</em></span><input
            id="invitation-name"
            bind:value={inviteName}
            disabled={settings.busy}
            maxlength={80}
            placeholder="work laptop"
            aria-invalid={!nameFits(inviteName)}
          />
        </label>
        {#if !nameFits(inviteName)}
          <p class="warn">name is too long</p>
        {/if}
        <div class="addresses">
          <label>
            <span>web address</span><input
              id="pairing-web-url"
              type="url"
              maxlength={512}
              placeholder="https://app.albedo.sh"
              value={webUrl ?? listing.web_url}
              disabled={settings.busy}
              oninput={(event) => edit('web', event.currentTarget.value)}
            />
          </label>
          <label>
            <span>
              relay {#if listing.measures_relay}<em>
                  (chosen when you pair)
                </em>{:else if listing.relay_source === 'automatic'}<em>
                  (automatic)
                </em>{:else if listing.relay_source === 'environment'}<em>
                  (from ALBEDO_IROH_RELAY)
                </em>{:else if listing.relay_source === 'unchosen'}<em>
                  (built-in)
                </em>{/if}
            </span><input
              id="pairing-relay"
              type="url"
              maxlength={512}
              placeholder={listing.default_relay ?? 'closest public relay'}
              aria-describedby="relay-note"
              value={relay ?? shownRelay(listing)}
              disabled={settings.busy}
              data-source={listing.relay_source}
              oninput={(event) => edit('relay', event.currentTarget.value)}
            />
          </label>
        </div>
        {#if change === 'move'}
          <p class="warn" id="relay-note" data-change="move">
            {#if link}
              a new relay disconnects every other paired app. each one needs a
              new invitation. this browser checks it can connect through the new
              relay first, and keeps the old one if it can’t.
            {:else}
              a new relay disconnects every paired app. each one needs a new
              invitation.
            {/if}
          </p>
        {:else if change === 'measure'}
          <p class="warn" id="relay-note" data-change="measure">
            your computer picks the closest public relay again. if it differs,
            {link ? 'every other paired app' : 'every paired app'} needs a new invitation.
          </p>
        {/if}
        <div class="inline">
          <button
            class="primary"
            disabled={settings.busy || !nameFits(inviteName)}
          >
            create invitation
          </button>
          <span class="sub">
            pairs one app · lasts five minutes · replaces the last invitation
          </span>
        </div>
      </form>
      {#if settings.invitation}
        <div class="card">
          <div class="head">
            <strong>invitation ready</strong>
            {#if settings.invitation.expires}
              <span class="tag">
                expires {time(settings.invitation.expires)}
              </span>
            {/if}
          </div>
          <div class="inline">
            <input
              class="grow"
              id="invitation-link"
              aria-label="invitation link"
              readonly
              value={settings.invitation.link}
              onclick={(event) => event.currentTarget.select()}
            />
            <button
              onclick={() =>
                settings.invitation && void copy(settings.invitation.link)}
            >
              {copied ? 'copied' : 'copy link'}
            </button>
            <a
              class="button"
              href={settings.invitation.link}
              target="_blank"
              rel="noopener noreferrer"
            >
              open link
            </a>
          </div>
          {#if qr}
            <svg
              class="qr"
              viewBox="0 0 {qr.size} {qr.size}"
              role="img"
              aria-label="invitation QR code"
              shape-rendering="crispEdges"
            >
              <!-- Dark on light in both themes: many scanners miss an inverted code. -->
              <rect width={qr.size} height={qr.size} fill="#fff" />
              <path d={qr.path} fill="#000" />
            </svg>
          {/if}
          <p class="sub">
            {#if qr}scan the code or{/if} open the link in the app you want to pair
            and check it shows computer ID
            <code>{computerID(settings.invitation.endpoint)}</code>. anyone with
            the link can pair, so keep it private.
          </p>
        </div>
      {/if}
    </SettingsPanel>

    <SettingsPanel label="paired apps">
      <div class="group-head">
        <h4>paired apps</h4>
        <button disabled={settings.busy} onclick={() => settings.apply()}>
          refresh
        </button>
      </div>
      <ul class="cards">
        {#each listing.browsers as browser (browser.id)}
          <li class="card">
            <div class="head">
              <strong>{browser.name}</strong>
              <div class="actions end">
                <button
                  disabled={settings.busy}
                  onclick={() => {
                    editing = browser.id;
                    editedName = browser.name;
                  }}
                >
                  rename
                </button>
                <button
                  class="danger"
                  disabled={settings.busy}
                  onclick={() => (confirming = { browser })}
                >
                  remove
                </button>
              </div>
            </div>
            <p class="sub">
              paired {date(browser.paired_at)} · last connected {date(
                browser.last_connected_at,
              )}
            </p>
            <p class="sub faint">
              <span class="visually-hidden">pairing ID</span><code>
                {browser.id}
              </code>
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
                  aria-invalid={!nameFits(editedName)}
                />
                <button
                  disabled={settings.busy ||
                    !trimName(editedName) ||
                    !nameFits(editedName)}
                >
                  save
                </button>
                <button type="button" onclick={() => (editing = '')}>
                  cancel
                </button>
              </form>
              {#if !nameFits(editedName)}
                <p class="warn">name is too long</p>
              {/if}
            {/if}
          </li>
        {:else}
          <li class="muted">nothing is paired with this computer yet.</li>
        {/each}
      </ul>
    </SettingsPanel>
  </div>
{:else if !settings.error}
  <p class="muted" role="status">loading pairings…</p>
{:else}
  <button
    onclick={() => {
      settings.error = '';
      void settings.refresh();
    }}
  >
    try again
  </button>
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
  .dot.off {
    background: var(--danger);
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
  /* A phone reads the code from a laptop screen at this size, and it fits
     a phone-width pane. Square corners keep the quiet zone whole. */
  .qr {
    display: block;
    width: min(100%, 240px);
    height: auto;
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
