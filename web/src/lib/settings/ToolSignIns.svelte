<script lang="ts">
  import SettingsPanel from './SettingsPanel.svelte';
  import {
    removeAccount,
    type Auth,
    type LoginProvider,
    type Account,
  } from '../api';
  import SignIn from './SignIn.svelte';
  import { providerLabel } from './providers';

  let {
    owner,
    auth,
    onrefresh,
  }: { owner: string; auth: Auth; onrefresh: () => Promise<void> } = $props();
  const provider = $derived(
    auth.providers.find((p) => p.kind === 'service' && p.id === owner),
  );
  const accounts = $derived(
    auth.accounts.filter((a) => a.kind === 'service' && a.provider === owner),
  );
  const connected = $derived(accounts.some((a) => !a.needs_sign_in));
  let signingIn = $state.raw<LoginProvider | null>(null);
  let confirming = $state.raw<Account | null>(null);
  let removing = $state(false);
  let problem = $state('');
  async function signOut(account: Account) {
    removing = true;
    problem = '';
    try {
      await removeAccount(account.id);
      confirming = null;
      await onrefresh();
    } catch (error) {
      problem = error instanceof Error ? error.message : String(error);
    } finally {
      removing = false;
    }
  }
</script>

<div class="service-account">
  {#if problem}<p class="problem" role="alert">{problem}</p>{/if}
  <SettingsPanel plain label="account">
    <div class="row">
      <span class="identity">account</span>
      {#if provider && !signingIn}
        <button
          disabled={removing}
          onclick={() => {
            confirming = null;
            signingIn = provider ?? null;
          }}
        >
          {connected ? 'add account' : 'sign in'}
        </button>
      {/if}
    </div>
    {#each accounts as account (account.id)}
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
            onclick={() => (confirming = account)}
          >
            sign out
          </button>
        {/if}
      </div>
      {#if confirming?.id === account.id}
        <div class="confirmation">
          <span>
            sign out of {providerLabel(owner, provider?.label)} as {account.label}?
          </span>
          <button disabled={removing} onclick={() => signOut(account)}>
            sign out
          </button>
          <button disabled={removing} onclick={() => (confirming = null)}>
            cancel
          </button>
        </div>
      {/if}
    {/each}
    {#if signingIn && provider}
      <SignIn
        provider={signingIn}
        oncancel={() => (signingIn = null)}
        ondone={() => {
          signingIn = null;
          void onrefresh();
        }}
      />
    {/if}
  </SettingsPanel>
</div>

<style>
  .service-account {
    padding: 10px 0 16px;
    border-bottom: 1px solid var(--selected);
    margin-bottom: 4px;
  }
  p {
    margin: 0;
    color: var(--muted);
    line-height: 1.5;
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
  .account {
    margin-top: 10px;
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
