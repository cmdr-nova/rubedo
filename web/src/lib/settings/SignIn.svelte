<script lang="ts">
  import { onMount } from 'svelte';
  import type { Account, LoginProvider } from '../api';
  import { paired } from '../pairing/mode';
  import TermsDialog from '../TermsDialog.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Input from '../ui/parts/Input.svelte';
  import { providerLabel } from './providers';
  import { SignInFlow } from './sign-in-flow.svelte';

  // One daemon sign-in, start to finish: open the provider's page, poll the
  // login every second, and take the pasted address the page ended on, or a
  // code alone in a manual sign-in, when the provider allows it (a browser on
  // another machine). Cancelling, retrying,
  // or leaving the page cancels the login so its listener closes. A provider
  // whose terms forbid this sign-in outside its own apps says so first.
  let {
    provider,
    ondone,
    oncancel,
  }: {
    provider: LoginProvider;
    ondone: (accounts: Account[]) => void;
    oncancel: () => void;
  } = $props();

  const signIn = new SignInFlow(
    () => provider,
    (accounts) => ondone(accounts),
  );
  let code = $state('');
  let warned = $state(false);
  const warning = $derived(warned ? null : provider.terms);
  const asked = $derived(
    signIn.codeAlone
      ? 'the code, or the address the page ended on'
      : 'the whole address the page ended on',
  );

  onMount(() => {
    if (!warning) signIn.start();
    return () => signIn.stop();
  });

  function signInAnyway() {
    warned = true;
    signIn.start();
  }

  function paste() {
    if (!code.trim()) return;
    const response = code.trim();
    code = '';
    signIn.answer(response);
  }

  function cancel() {
    signIn.stop();
    oncancel();
  }
</script>

{#if warning}
  <TermsDialog
    terms={warning}
    title="/login"
    back="back"
    proceed="sign in anyway"
    onback={oncancel}
    onproceed={signInAnyway}
  />
{:else}<div
    class="signin"
    role="group"
    aria-label={`Signing in to ${providerLabel(provider.id, provider.label)}`}
  >
    {#if signIn.problem}
      <p class="bad" role="alert">
        <Icon name="circle-alert" />{signIn.problem}
      </p>
      <div class="actions">
        <Button size="sm" onclick={() => signIn.start()}>try again</Button>
        <Button variant="ghost" size="sm" onclick={cancel}>cancel</Button>
      </div>
    {:else}
      {#if signIn.instructions}<p class="instructions">
          {signIn.instructions}
        </p>{/if}
      {#if signIn.progress && signIn.progress !== signIn.instructions}<p
          role="status"
        >
          {signIn.progress}
        </p>{/if}
      <div class="actions">
        {#if signIn.url}<Button
            variant="primary"
            size="sm"
            icon="external-link"
            href={signIn.url}
            target="_blank"
            rel="noopener noreferrer"
          >
            open the sign-in page
          </Button>{/if}
        <Button variant="ghost" size="sm" onclick={cancel}>cancel</Button>
      </div>
      {#if signIn.id && provider.flows.includes('manual')}
        <form
          class="inline"
          onsubmit={(event) => {
            event.preventDefault();
            paste();
          }}
        >
          <label class="grow">
            <span>
              {paired
                ? `After you sign in, paste ${asked}`
                : `Signing in on another machine? Paste ${asked}`}
            </span><Input
              bind:value={code}
              mono
              placeholder={signIn.codeAlone
                ? 'code, or the full address'
                : 'the full address'}
              spellcheck="false"
              autocomplete="off"
            />
          </label>
          <Button type="submit" disabled={!code.trim()}>send</Button>
        </form>
      {/if}
    {/if}
  </div>{/if}

<style>
  /* a sign-in waiting on you: a tinted alert */
  .signin {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    padding: 10px 12px;
    background: var(--tint);
    border-radius: var(--r-lg);
  }
  p {
    margin: 0;
    color: var(--muted);
    line-height: 1.5;
  }
  .instructions {
    color: var(--text);
    white-space: pre-line;
    overflow-wrap: anywhere;
  }
  .bad {
    display: flex;
    gap: var(--space-4);
    color: var(--danger);
  }
  .bad > :global(.icon) {
    margin-top: 2px;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-3);
  }
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-end;
    gap: var(--space-4);
  }
  .grow {
    flex: 1 1 240px;
  }
  label {
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
    min-width: 0;
  }
  label > span {
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
</style>
