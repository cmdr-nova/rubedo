<script lang="ts">
  import type { SignInFlow } from './sign-in-flow.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Input from '../ui/parts/Input.svelte';

  // One MCP server's sign-in in flight: the daemon's progress, the authorize
  // page, and the paste field that finishes a sign-in from a phone or any
  // browser that is not on the daemon's machine (the redirect lands on the
  // daemon host's loopback address, so the code reaches the page by paste).
  // The store keeps the login in sessionStorage so a reload resumes it.
  let {
    name,
    flow,
    oncancel,
  }: { name: string; flow: SignInFlow; oncancel: () => void } = $props();

  let code = $state('');
  const uid = `mcps-${Math.random().toString(36).slice(2, 8)}`;

  function paste() {
    const response = code.trim();
    if (!response) return;
    code = '';
    void flow.answer(response);
  }
</script>

<div
  class="signin"
  class:failed={!!flow.problem}
  role="group"
  aria-label="Signing in to {name}"
>
  {#if flow.problem}
    <p class="status bad" role="alert">
      <Icon name="circle-alert" />{flow.problem}
    </p>
    <div class="actions">
      <Button variant="primary" size="sm" onclick={() => flow.start()}>
        try again
      </Button>
      <Button variant="ghost" size="sm" onclick={oncancel}>close</Button>
    </div>
  {:else}
    <div class="status-row">
      <span class="spinner" aria-hidden="true"></span>
      <p class="status" role="status">{flow.progress}</p>
    </div>
    <div class="actions">
      {#if flow.url}<Button
          variant="primary"
          size="sm"
          icon="external-link"
          href={flow.url}
          target="_blank"
          rel="noopener noreferrer"
        >
          open sign-in page
        </Button>{/if}
      <Button variant="ghost" size="sm" onclick={oncancel}>cancel</Button>
    </div>
    {#if flow.id}
      <form
        class="paste"
        onsubmit={(event) => {
          event.preventDefault();
          paste();
        }}
      >
        <label for={uid}>
          On another device, or the page ended on an error? Paste the address it
          ended on.
        </label>
        <div class="paste-row">
          <Input
            id={uid}
            bind:value={code}
            mono
            placeholder="http://127.0.0.1:33418/callback?code=…"
            autocomplete="off"
            spellcheck="false"
          />
          <Button type="submit" disabled={!code.trim()}>send</Button>
        </div>
      </form>
    {/if}
  {/if}
</div>

<style>
  /* a sign-in waiting on you: a tinted alert under the server's row */
  .signin {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    margin: 0 0 var(--space-5) var(--indent, 0);
    padding: 10px 12px;
    background: var(--tint);
    border-radius: var(--r-lg);
  }
  .signin.failed {
    background: var(--danger-soft);
  }
  .status-row {
    display: flex;
    align-items: center;
    gap: var(--space-5);
  }
  .status {
    margin: 0;
    line-height: 1.45;
  }
  .bad {
    display: flex;
    gap: var(--space-4);
    color: var(--danger);
  }
  .bad > :global(.icon) {
    flex: none;
    margin-top: 2px;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-3);
  }
  .paste {
    display: flex;
    flex-direction: column;
    gap: var(--space-3);
    padding-top: var(--space-5);
    border-top: 1px solid var(--line);
  }
  .paste label {
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
    line-height: 1.45;
  }
  .paste-row {
    display: flex;
    gap: var(--space-4);
  }
  .spinner {
    flex: none;
    width: 14px;
    height: 14px;
    color: var(--accent);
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
