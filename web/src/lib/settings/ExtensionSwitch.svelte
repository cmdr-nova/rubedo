<script lang="ts">
  import Button from '../ui/parts/Button.svelte';
  import Field from '../ui/parts/Field.svelte';
  import Switch from '../ui/parts/Switch.svelte';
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
    <Field
      inline
      label="enabled"
      help={provider ? 'this supplies the model provider' : ''}
    >
      {#snippet control({ id, describedby })}
        <Switch
          {id}
          aria-describedby={describedby}
          checked={on}
          disabled={saving || locked || !!pending}
          onclick={(event) => {
            event.preventDefault();
            ask();
          }}
        />
      {/snippet}
    </Field>
    {#if pending}
      <div class="confirm" role="alertdialog" aria-label="confirm change">
        <p>{pending.question}</p>
        <div class="actions">
          <Button variant="primary" size="sm" busy={saving} onclick={save}>
            confirm
          </Button>
          <Button
            variant="ghost"
            size="sm"
            disabled={saving}
            onclick={() => (pending = null)}
          >
            cancel
          </Button>
        </div>
      </div>
    {/if}
    {#if error}<p class="error" role="alert">{error}</p>{/if}
  </div>
{/if}

<style>
  .extension-switch {
    display: grid;
    gap: var(--space-5);
    max-width: 520px;
  }
  .confirm {
    display: grid;
    gap: var(--space-4);
    padding: 10px 12px;
    background: var(--field);
    border-radius: var(--r-lg);
  }
  .confirm p {
    margin: 0;
  }
  .actions {
    display: flex;
    gap: var(--space-3);
  }
  .error {
    margin: 0;
    color: var(--danger);
  }
</style>
