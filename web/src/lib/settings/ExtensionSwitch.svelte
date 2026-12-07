<script lang="ts">
  import { ApiError, selectExtensions, type ExtensionChoices } from '../api';
  import {
    choiceQuestion,
    globalOn,
    shelfOf,
    strategy,
  } from './extensionChoice';

  // The all-sessions switch for the one extension a settings page belongs to.
  // It asks and saves exactly what `manage extensions` would for that row.
  // `choices` is read with the settings panes, so the switch draws with the page.
  let {
    owner,
    choices: data,
    onchange,
    onbusy,
  }: {
    owner: string;
    choices: ExtensionChoices;
    onchange?: () => void | Promise<void>;
    onbusy?: (busy: boolean) => void;
  } = $props();

  let pending = $state<{ value: boolean; question: string } | null>(null);
  let saving = $state(false);
  let error = $state('');
  const item = $derived(data?.candidates.find((c) => c.id === owner));
  const on = $derived(!!item && globalOn(item));
  const memory = $derived(!!item && strategy(item));
  // A memory strategy is left by choosing another, as in manage extensions.
  const locked = $derived(memory && on);
  const provider = $derived(!!item && shelfOf(item) === 'providers');

  $effect(() => {
    onbusy?.(saving);
  });

  $effect(() => {
    owner;
    pending = null;
    error = '';
  });

  function ask() {
    if (!item || !data || locked) return;
    error = '';
    const value = !on;
    pending = {
      value,
      question: choiceQuestion(
        item,
        'global',
        value,
        data.candidates.filter(strategy),
      ),
    };
  }

  async function save() {
    if (!pending || !data || saving) return;
    const value = pending.value;
    saving = true;
    error = '';
    try {
      await selectExtensions(
        undefined,
        'global',
        { [owner]: value },
        data.globalETag,
      );
      pending = null;
    } catch (cause) {
      pending = null;
      error =
        cause instanceof ApiError && cause.status === 412
          ? 'the configuration changed. check the switch again before saving.'
          : `could not save: ${(cause as Error).message}`;
    } finally {
      await onchange?.();
      saving = false;
    }
  }
</script>

{#if item}
  <div class="extension-switch">
    <div class="row">
      <span class="label">
        enabled{#if provider}<small>
            this supplies the model provider
          </small>{/if}
      </span>
      <button
        class="switch"
        class:on
        role="switch"
        aria-checked={on}
        aria-label="enabled"
        disabled={saving || locked || !!pending}
        onclick={ask}
      >
        <span></span>
      </button>
    </div>
    {#if pending}
      <div class="confirm" role="alertdialog" aria-label="confirm change">
        <p>{pending.question}</p>
        <div class="actions">
          <button class="primary" disabled={saving} onclick={save}>
            {saving ? 'saving…' : 'confirm'}
          </button><button disabled={saving} onclick={() => (pending = null)}>
            cancel
          </button>
        </div>
      </div>
    {/if}
    {#if error}<p class="error" role="alert">{error}</p>{/if}
  </div>
{/if}

<style>
  .extension-switch {
    margin: -8px 0 18px;
  }
  .row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 16px;
    padding: 10px 0;
    border-bottom: 1px solid var(--selected);
  }
  .label {
    display: flex;
    flex-direction: column;
    gap: 2px;
    color: var(--text);
  }
  .label small {
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  button {
    font: inherit;
    color: var(--text);
    border: 0;
    cursor: pointer;
  }
  button:disabled {
    cursor: default;
  }
  .switch {
    flex: none;
    width: 30px;
    height: 18px;
    padding: 3px;
    background: var(--field);
    border-radius: 10px;
    transition: background-color 140ms ease;
  }
  .switch span {
    display: block;
    height: 12px;
    width: 12px;
    border-radius: 50%;
    background: var(--muted);
    transition:
      transform 140ms ease,
      background-color 140ms ease;
  }
  .switch.on {
    background: var(--accent);
  }
  .switch.on span {
    transform: translateX(12px);
    background: var(--surface);
  }
  .switch:disabled {
    opacity: 0.5;
  }
  .confirm {
    padding-top: 12px;
  }
  .confirm p {
    margin: 0 0 10px;
    color: var(--text);
  }
  .actions {
    display: flex;
    gap: 6px;
  }
  .actions button {
    padding: 6px 12px;
    border-radius: 7px;
    background: var(--well);
  }
  .actions button:hover:not(:disabled) {
    background: var(--hover);
  }
  .actions .primary {
    background: var(--accent);
    color: var(--bg);
  }
  .actions .primary:hover:not(:disabled) {
    background: color-mix(in srgb, var(--accent) 88%, var(--text));
  }
  .error {
    margin: 10px 0 0;
    color: var(--danger);
  }
  @media (prefers-reduced-motion: reduce) {
    .switch,
    .switch span {
      transition: none;
    }
  }
</style>
