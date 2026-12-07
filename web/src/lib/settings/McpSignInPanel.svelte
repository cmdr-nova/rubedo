<script lang="ts">
  import type { SignInFlow } from './sign-in-flow.svelte';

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
    <p class="status bad" role="alert">{flow.problem}</p>
    <div class="actions">
      <button class="primary" onclick={() => flow.start()}>try again</button>
      <button class="ghost" onclick={oncancel}>close</button>
    </div>
  {:else}
    <div class="status-row">
      <span class="spinner" aria-hidden="true"></span>
      <p class="status" role="status">{flow.progress}</p>
    </div>
    <div class="actions">
      {#if flow.url}<a
          class="button primary"
          href={flow.url}
          target="_blank"
          rel="noopener noreferrer"
        >
          open sign-in page <span aria-hidden="true">↗</span>
        </a>{/if}
      <button class="ghost" onclick={oncancel}>cancel</button>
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
          <input
            id={uid}
            bind:value={code}
            placeholder="http://127.0.0.1:33418/callback?code=…"
            autocomplete="off"
            spellcheck="false"
          />
          <button disabled={!code.trim()}>send</button>
        </div>
      </form>
    {/if}
  {/if}
</div>

<style>
  .signin {
    display: flex;
    flex-direction: column;
    gap: 10px;
    margin: 0 12px 12px;
    padding: 12px 14px;
    border-radius: 8px;
    background: var(--open-tint);
  }
  .signin.failed {
    background: color-mix(in oklab, var(--danger) 8%, transparent);
  }
  .status-row {
    display: flex;
    align-items: center;
    gap: 10px;
  }
  .status {
    margin: 0;
    line-height: 1.45;
  }
  .bad {
    color: var(--danger);
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
  }
  .paste {
    display: flex;
    flex-direction: column;
    gap: 6px;
    padding-top: 10px;
    border-top: 1px solid color-mix(in oklab, var(--accent) 18%, transparent);
  }
  .paste label {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.45;
  }
  .paste-row {
    display: flex;
    gap: 6px;
  }
  .paste-row input {
    flex: 1;
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  input,
  button,
  .button {
    font: inherit;
    color: var(--text);
    min-width: 0;
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 11px;
    background: var(--field);
  }
  button,
  .button {
    cursor: pointer;
    white-space: nowrap;
    text-decoration: none;
    display: inline-flex;
    align-items: center;
    gap: 6px;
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
    border-color: var(--accent);
    color: var(--surface);
  }
  .ghost {
    background: none;
    border-color: transparent;
  }
  .spinner {
    flex: none;
    width: 12px;
    height: 12px;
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
  @media (max-width: 760px) {
    input {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale, 1)));
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .spinner {
      animation: none;
    }
  }

  /* hover: every button answers the pointer. --selected is a translucent overlay
     that all but vanishes over --field in dark themes, so tint toward the text. */
  button,
  .button {
    transition:
      background-color 100ms ease,
      border-color 100ms ease,
      color 100ms ease;
  }
  button:hover:not(:disabled),
  .button:hover {
    background: color-mix(in oklab, var(--field), var(--text) 12%);
    border-color: color-mix(in oklab, var(--text) 28%, transparent);
  }
  .primary:hover:not(:disabled),
  .button.primary:hover {
    background: color-mix(in oklab, var(--accent), var(--text) 16%);
    border-color: color-mix(in oklab, var(--accent), var(--text) 16%);
  }
  .ghost:hover:not(:disabled) {
    background: color-mix(in oklab, var(--text) 10%, transparent);
    border-color: transparent;
  }
  button:active:not(:disabled),
  .button:active {
    filter: brightness(0.96);
  }
  @media (prefers-reduced-motion: reduce) {
    button,
    .button {
      transition: none;
    }
  }
</style>
