<script lang="ts">
  import { paired } from '../pairing/mode';
  import { onMount } from 'svelte';
  import type { Account, LoginProvider } from '../api';
  import TermsDialog from '../TermsDialog.svelte';
  import { SignInFlow } from './sign-in-flow.svelte';

  // A sign-in as one row of the accounts list, in the group it adds to:
  // SignIn.svelte's flow (open the page, poll, take a pasted answer, cancel the
  // daemon's login on Cancel or when the row goes away), worded for a list.
  // A provider whose terms forbid this sign-in outside its apps says so first.
  let {
    provider,
    title,
    hint,
    ondone,
    oncancel,
  }: {
    provider: LoginProvider;
    title: string;
    /** Where it lands, as "It joins as #3." */
    hint: string;
    ondone: (accounts: Account[]) => void;
    oncancel: () => void;
  } = $props();

  const signIn = new SignInFlow(
    () => provider,
    (accounts) => ondone(accounts),
  );
  let code = $state('');
  // A paired browser is on another device than the daemon, so the provider's
  // redirect cannot reach the daemon and pasting is the way to finish.
  let pasting = $state(paired);
  let copied = $state(false);
  let warned = $state(false);
  const warning = $derived(warned ? null : provider.terms);
  const manual = $derived(provider.flows.includes('manual'));
  const asked = $derived(
    signIn.codeAlone
      ? 'the code, or the address the sign-in page ended on'
      : 'the whole address the sign-in page ended on',
  );

  onMount(() => {
    if (!warning) signIn.start();
    return () => signIn.stop();
  });

  function signInAnyway() {
    warned = true;
    signIn.start();
  }

  async function copy() {
    if (!signIn.url) return;
    try {
      await navigator.clipboard.writeText(signIn.url);
      copied = true;
      setTimeout(() => (copied = false), 2000);
    } catch {
      window.prompt('Copy this sign-in link', signIn.url);
    }
  }

  function paste() {
    const response = code.trim();
    if (!response) return;
    code = '';
    pasting = false;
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
    title="Sign in"
    back="back"
    proceed="sign in anyway"
    onback={oncancel}
    onproceed={signInAnyway}
  />
{:else}
  <div class="pending" role="group" aria-label={title}>
    <div class="line">
      {#if signIn.problem}<span class="mark bad" aria-hidden="true">
          !
        </span>{:else}<span class="spinner" aria-hidden="true"></span>{/if}
      <div class="grow">
        {#if signIn.problem}
          <strong>sign-in didn't finish</strong>
          <p class="bad" role="alert">{signIn.problem}</p>
        {:else}
          <strong>{title}</strong>
          {#if signIn.instructions}<p>{signIn.instructions}</p>{/if}
          <p class="hint" role="status">
            {hint}
            {#if !paired && (signIn.url || (manual && signIn.id))}Different
              computer?{/if}
            {#if signIn.url}<button class="link" onclick={copy}>
                {copied ? 'link copied' : 'copy link'}
              </button>{/if}{#if signIn.url && manual && signIn.id}{' · '}{/if}{#if manual && signIn.id}<button
                class="link"
                aria-expanded={pasting}
                onclick={() => (pasting = !pasting)}
              >
                {signIn.codeAlone ? 'paste code' : 'paste address'}
              </button>{/if}
          </p>
        {/if}
      </div>
      <div class="actions">
        {#if signIn.problem}<button onclick={() => signIn.start()}>
            try again
          </button>{:else if signIn.url}<a
            class="button"
            href={signIn.url}
            target="_blank"
            rel="noopener noreferrer"
          >
            open page
          </a>{/if}
        <button onclick={cancel}>cancel</button>
      </div>
    </div>
    {#if pasting && manual && signIn.id && !signIn.problem}
      <form
        class="paste"
        onsubmit={(event) => {
          event.preventDefault();
          paste();
        }}
      >
        <label class="grow">
          <span>
            {paired ? `After you sign in, paste ${asked}` : `Paste ${asked}`}
          </span><input
            bind:value={code}
            placeholder={signIn.codeAlone
              ? 'code, or the full address'
              : 'the full address'}
            spellcheck="false"
            autocomplete="off"
            {@attach (node) => node.focus()}
          />
        </label>
        <button class="primary" type="submit" disabled={!code.trim()}>
          send
        </button>
      </form>
    {/if}
  </div>
{/if}

<style>
  .pending {
    display: flex;
    flex-direction: column;
    gap: 10px;
    padding: 10px 12px;
    border: 1px solid color-mix(in oklab, var(--accent) 45%, var(--selected));
    border-radius: 8px;
    background: color-mix(in oklab, var(--surface), var(--accent) 6%);
  }
  .line {
    display: flex;
    align-items: center;
    gap: 10px;
    flex-wrap: wrap;
  }
  .grow {
    flex: 1 1 220px;
    min-width: 0;
  }
  strong {
    font-weight: var(--weight-strong);
  }
  p {
    margin: 2px 0 0;
    line-height: 1.5;
  }
  .hint {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .bad {
    color: var(--danger);
  }
  .mark {
    flex: none;
    display: grid;
    place-items: center;
    width: 16px;
    height: 16px;
    border-radius: 50%;
    border: 1.5px solid currentColor;
    font-size: var(--type-xs);
    font-weight: var(--weight-strong);
  }
  .actions {
    display: flex;
    gap: 6px;
    margin-left: auto;
  }
  .paste {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-end;
    gap: 8px;
  }
  label {
    display: flex;
    flex-direction: column;
    gap: 4px;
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
  .primary {
    background: var(--accent);
    color: var(--surface);
    border-color: var(--accent);
  }
  .link {
    display: inline;
    padding: 0;
    border: 0;
    background: none;
    color: var(--accent);
    text-decoration: underline;
    text-underline-offset: 2px;
  }
  .spinner {
    flex: none;
    width: 14px;
    height: 14px;
    border-radius: 50%;
    border: 2px solid color-mix(in oklab, var(--accent) 25%, transparent);
    border-top-color: var(--accent);
    animation: spin 0.8s linear infinite;
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .spinner {
      animation: none;
    }
  }
  @media (max-width: 760px) {
    input {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
</style>
