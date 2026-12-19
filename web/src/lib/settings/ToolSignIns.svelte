<script lang="ts">
  import SettingsPanel from './SettingsPanel.svelte';
  import {
    removeAccount,
    type Auth,
    type LoginProvider,
    type Account,
  } from '../api';
  import SignIn from './SignIn.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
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
  {#if problem}<p class="problem" role="alert">
      <Icon name="circle-alert" />{problem}
    </p>{/if}
  <SettingsPanel plain label="account">
    <div class="row">
      <span class="identity">account</span>
      {#if provider && !signingIn}
        <Button
          variant={connected ? 'default' : 'primary'}
          size="sm"
          icon={connected ? 'plus' : undefined}
          disabled={removing}
          onclick={() => {
            confirming = null;
            signingIn = provider ?? null;
          }}
        >
          {connected ? 'add account' : 'sign in'}
        </Button>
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
          <Button
            size="sm"
            disabled={!!signingIn || removing}
            onclick={() => (confirming = account)}
          >
            sign out
          </Button>
        {/if}
      </div>
      {#if confirming?.id === account.id}
        <div class="confirmation">
          <Icon name="circle-alert" />
          <span>
            sign out of {providerLabel(owner, provider?.label)} as {account.label}?
          </span>
          <Button
            size="sm"
            disabled={removing}
            onclick={() => (confirming = null)}
          >
            cancel
          </Button>
          <Button
            variant="danger"
            size="sm"
            solid
            disabled={removing}
            onclick={() => signOut(account)}
          >
            sign out
          </Button>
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
    margin-bottom: var(--space-2);
    padding: var(--space-5) 0 var(--space-7);
    border-bottom: 1px solid var(--line);
  }
  p {
    margin: 0;
    color: var(--muted);
    line-height: 1.5;
  }
  .row,
  .confirmation {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4) var(--space-5);
  }
  .row {
    min-height: 40px;
  }
  .identity {
    flex: 1 1 12ch;
    min-width: 0;
    overflow-wrap: anywhere;
  }
  .row:first-child .identity {
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .identity p {
    margin-top: 2px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .account {
    padding-block: var(--space-3);
    border-top: 1px solid var(--line);
  }
  .account strong {
    font-weight: var(--weight-medium);
  }
  /* danger alerts: a failed sign-out, or asking before one */
  .problem,
  .confirmation {
    margin: var(--space-4) 0;
    padding: 10px 12px;
    line-height: 1.5;
    background: var(--danger-soft);
    border-radius: var(--r-lg);
  }
  .problem {
    display: flex;
    gap: var(--space-4);
    color: var(--danger);
  }
  :is(.problem, .confirmation) > :global(.icon) {
    flex: none;
    color: var(--danger);
  }
  .problem > :global(.icon) {
    margin-top: 2px;
  }
  .confirmation span {
    flex: 1 1 200px;
  }
  .row + :global(.signin) {
    margin-top: var(--space-5);
  }
</style>
