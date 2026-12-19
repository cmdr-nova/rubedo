<script lang="ts">
  import { paired } from '../pairing/mode';
  import { onMount } from 'svelte';
  import type { Account, LoginProvider } from '../api';
  import TermsDialog from '../TermsDialog.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Input from '../ui/parts/Input.svelte';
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
      {#if signIn.problem}<span class="mark bad">
          <Icon name="circle-alert" />
        </span>{:else}<span class="mark">
          <span class="spinner" aria-hidden="true"></span>
        </span>{/if}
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
        {#if signIn.problem}<Button size="sm" onclick={() => signIn.start()}>
            try again
          </Button>{:else if signIn.url}<Button
            variant="primary"
            size="sm"
            icon="external-link"
            href={signIn.url}
            target="_blank"
            rel="noopener noreferrer"
          >
            open page
          </Button>{/if}
        <Button variant="ghost" size="sm" onclick={cancel}>cancel</Button>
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
          </span><Input
            bind:value={code}
            mono
            placeholder={signIn.codeAlone
              ? 'code, or the full address'
              : 'the full address'}
            spellcheck="false"
            autocomplete="off"
            {@attach (node) => node.focus()}
          />
        </label>
        <Button variant="primary" type="submit" disabled={!code.trim()}>
          send
        </Button>
      </form>
    {/if}
  </div>
{/if}

<style>
  /* a sign-in waiting on you: a tinted alert inside the list */
  .pending {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    padding: 10px 12px;
    background: var(--tint);
    border-radius: var(--r-lg);
  }
  .line {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-start;
    gap: var(--space-5);
  }
  .grow {
    flex: 1 1 220px;
    min-width: 0;
  }
  strong {
    font-weight: var(--weight-medium);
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
    display: grid;
    flex: none;
    place-items: center;
    width: 16px;
    height: 1lh;
    color: var(--accent);
  }
  .mark.bad {
    color: var(--danger);
  }
  .actions {
    display: flex;
    align-self: center;
    gap: var(--space-3);
    margin-inline-start: auto;
  }
  .actions > :global(.btn[data-variant='ghost']:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .paste {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-end;
    gap: var(--space-4);
  }
  label {
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
  }
  label > span {
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  /* an inline link, as in prose */
  .link {
    display: inline;
    padding: 0;
    color: var(--accent);
    font: inherit;
    text-decoration: underline;
    text-decoration-color: color-mix(in oklab, var(--accent) 40%, transparent);
    text-underline-offset: 2px;
    background: none;
    border: 0;
    cursor: pointer;
  }
  .link:hover {
    text-decoration-color: currentColor;
  }
  .link:focus-visible {
    outline: var(--ring);
    outline-offset: 2px;
    border-radius: var(--r-xs);
  }
  .spinner {
    width: 14px;
    height: 14px;
    border: 1.75px solid color-mix(in oklab, currentColor 22%, transparent);
    border-top-color: currentColor;
    border-radius: 50%;
    animation: spin 0.7s linear infinite;
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .spinner {
      animation-duration: 2.4s;
    }
  }
</style>
