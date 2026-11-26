<script lang="ts">
  import {
    readAuth,
    removeAccount,
    type Auth,
    type LoginProvider,
    type Account,
  } from '../api';
  import SignIn from './SignIn.svelte';
  import { providerLabel } from './providers';

  let { active }: { active: boolean } = $props();
  let auth = $state.raw<Auth | null>(null);
  let signingIn = $state.raw<LoginProvider | null>(null);
  let confirming = $state<Account | null>(null);
  let removing = $state(false);
  let problem = $state('');
  let generation = 0;

  async function refresh() {
    const request = ++generation;
    problem = '';
    try {
      const next = await readAuth();
      if (request !== generation) return;
      auth = next;
      if (
        signingIn &&
        !next.providers.some(
          (p) => p.id === signingIn?.id && p.kind === 'service',
        )
      )
        signingIn = null;
    } catch (error) {
      if (request === generation)
        problem = error instanceof Error ? error.message : String(error);
    }
  }
  $effect(() => {
    if (active) void refresh();
  });

  const services = $derived.by(() => {
    const groups = new Map<
      string,
      { provider?: LoginProvider; accounts: Account[] }
    >();
    for (const provider of auth?.providers ?? []) {
      if (provider.kind === 'service')
        groups.set(provider.id, { provider, accounts: [] });
    }
    // Keep saved accounts manageable after the extension stops offering login.
    for (const account of auth?.accounts ?? []) {
      if (account.kind !== 'service') continue;
      const group = groups.get(account.provider) ?? { accounts: [] };
      group.accounts.push(account);
      groups.set(account.provider, group);
    }
    return [...groups.entries()].sort(([a], [b]) =>
      providerLabel(a).localeCompare(providerLabel(b)),
    );
  });

  async function signOut(account: Account) {
    removing = true;
    problem = '';
    try {
      await removeAccount(account.id);
      confirming = null;
      await refresh();
    } catch (error) {
      problem = error instanceof Error ? error.message : String(error);
    } finally {
      removing = false;
    }
  }
</script>

<div class="tools">
  <p class="intro">accounts used by extensions.</p>
  {#if problem}<div class="problem" role="alert">
      {problem} <button onclick={refresh}>retry</button>
    </div>{/if}
  {#if !auth && !problem}<p role="status">loading tool sign-ins…</p>{/if}
  {#if auth && !services.length}<p>no tool sign-ins available.</p>{/if}
  {#each services as [id, service] (id)}
    {@const connected = service.accounts.some(
      (account) => !account.needs_sign_in,
    )}
    {@const status = connected
      ? 'connected'
      : service.accounts.length
        ? 'needs sign-in'
        : 'signed out'}
    <section aria-label={providerLabel(id)}>
      <div class="row">
        <div class="identity">
          <h3>{providerLabel(id)}</h3>
          <p>
            {[service.provider?.detail, status].filter(Boolean).join(' · ')}
          </p>
        </div>
        {#if service.provider && signingIn?.id !== id}
          <button
            disabled={!!signingIn || removing}
            onclick={() => {
              confirming = null;
              signingIn = service.provider ?? null;
            }}>{connected ? 'add account' : 'sign in'}</button
          >
        {/if}
      </div>
      {#each service.accounts as account (account.id)}
        <div class="row account">
          <div class="identity">
            <strong>{account.label}</strong>
            <p>
              {[
                account.detail,
                account.needs_sign_in && 'needs sign-in',
                account.source === 'env' && 'from environment',
              ]
                .filter(Boolean)
                .join(' · ')}
            </p>
          </div>
          {#if account.source !== 'env' && confirming?.id !== account.id}
            <button
              disabled={!!signingIn || removing}
              onclick={() => (confirming = account)}>sign out</button
            >
          {/if}
        </div>
        {#if confirming?.id === account.id}
          <div class="confirmation">
            <span>sign out of {providerLabel(id)} as {account.label}?</span>
            <button disabled={removing} onclick={() => signOut(account)}
              >sign out</button
            >
            <button disabled={removing} onclick={() => (confirming = null)}
              >cancel</button
            >
          </div>
        {/if}
      {/each}
      {#if signingIn?.id === id}
        <SignIn
          provider={signingIn}
          oncancel={() => (signingIn = null)}
          ondone={() => {
            signingIn = null;
            void refresh();
          }}
        />
      {/if}
    </section>
  {/each}
</div>

<style>
  .tools {
    font-size: calc(var(--type-md) * var(--ui-scale));
    max-width: 68ch;
  }
  p {
    margin: 0;
    color: var(--muted);
    line-height: 1.5;
  }
  .intro {
    margin: -16px 0 18px;
  }
  section {
    border-top: 1px solid var(--selected);
    padding: 14px 0;
  }
  .row,
  .confirmation {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 8px 14px;
  }
  .identity {
    min-width: 0;
    flex: 1 1 12ch;
    overflow-wrap: anywhere;
  }
  .identity p {
    margin-top: 2px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  h3 {
    margin: 0;
    font-size: inherit;
    font-weight: var(--weight-strong);
  }
  .account {
    margin-top: 10px;
    padding-left: 12px;
    border-left: 2px solid var(--selected);
  }
  .account strong {
    font-weight: var(--weight-medium);
  }
  .problem,
  .confirmation {
    padding: 10px;
    border: 1px solid var(--danger);
    border-radius: 7px;
    margin: 8px 0;
  }
  .confirmation span {
    flex: 1 1 100%;
  }
  .row + :global(.signin) {
    margin-top: 10px;
  }
  button {
    color: var(--text);
    background: var(--field);
    font: inherit;
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 10px;
    cursor: pointer;
  }
  button:hover {
    background: var(--hover);
  }
  button:disabled {
    opacity: 0.5;
    cursor: default;
  }
  button:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
</style>
