<script lang="ts">
  import { onMount } from 'svelte';
  import type { Account, LoginProvider } from '../api';
  import { paired } from '../pairing/mode';
  import TermsDialog from '../TermsDialog.svelte';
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
      <p class="bad" role="alert">{signIn.problem}</p>
      <div class="actions">
        <button onclick={() => signIn.start()}>try again</button><button
          onclick={cancel}
        >
          cancel
        </button>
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
        {#if signIn.url}<a
            class="button"
            href={signIn.url}
            target="_blank"
            rel="noopener noreferrer"
          >
            open the sign-in page
          </a>{/if}
        <button onclick={cancel}>cancel</button>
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
            </span><input
              bind:value={code}
              placeholder={signIn.codeAlone
                ? 'code, or the full address'
                : 'the full address'}
              spellcheck="false"
              autocomplete="off"
            />
          </label>
          <button type="submit" disabled={!code.trim()}>send</button>
        </form>
      {/if}
    {/if}
  </div>{/if}

<style>
  .signin {
    display: flex;
    flex-direction: column;
    gap: 10px;
    padding: 12px 14px;
    border: 1px solid var(--accent);
    border-radius: 8px;
    background: var(--surface);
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
    color: var(--danger);
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
  }
  .inline {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-end;
    gap: 8px;
  }
  .grow {
    flex: 1 1 240px;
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
  button,
  .button,
  input {
    font: inherit;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 10px;
    min-width: 0;
  }
  button,
  .button {
    cursor: pointer;
    text-decoration: none;
    display: inline-flex;
    align-items: center;
  }
  button:disabled {
    opacity: 0.45;
    cursor: default;
  }
  button:focus-visible,
  .button:focus-visible,
  input:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  @media (max-width: 760px) {
    input {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
</style>
