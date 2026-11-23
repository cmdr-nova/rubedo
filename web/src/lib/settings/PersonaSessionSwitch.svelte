<script lang="ts">
  import {
    configureSession,
    personas,
    type Persona,
    type Session,
  } from '../api';
  import { busy } from '../live.svelte';
  import { sessions } from '../sessions.svelte';

  let {
    session,
    catalogGeneration = 0,
  }: { session: Session; catalogGeneration?: number } = $props();
  let choices = $state<Persona[]>([]);
  let value = $state('');
  let applyDefaults = $state(false);
  let loading = $state(true);
  let saving = $state(false);
  let error = $state('');

  let generation = 0;
  let loadedFor = '';
  let loadedCatalogGeneration = -1;
  let pinnedPersona = '';
  $effect(() => {
    const current = session;
    const personaId = current.persona?.id ?? '';
    const key = `${current.id}\n${current.workspace ?? ''}`;
    const sessionChanged = key !== loadedFor;
    const pinChanged = personaId !== pinnedPersona;
    if (sessionChanged || pinChanged) {
      loadedFor = key;
      pinnedPersona = personaId;
      value = personaId;
    }
    if (!sessionChanged && catalogGeneration === loadedCatalogGeneration)
      return;

    loadedCatalogGeneration = catalogGeneration;
    choices = [];
    error = '';
    loading = true;
    const request = ++generation;
    personas(current.workspace ?? '')
      .then(
        (found) => {
          if (request === generation) choices = found;
        },
        (cause) => {
          if (request === generation) error = String(cause);
        },
      )
      .finally(() => {
        if (request === generation) loading = false;
      });
  });

  async function apply() {
    if (busy(session) || saving) return;
    saving = true;
    error = '';
    try {
      const saved = await configureSession(
        session.id,
        {
          persona: value || null,
          apply_persona_defaults: !!value && applyDefaults,
        },
        session.configuration_etag ??
          session.configuration_resource?.etag ??
          '',
      );
      sessions.applyConfiguration(saved);
      applyDefaults = false;
    } catch (cause) {
      error = String(cause);
    } finally {
      saving = false;
    }
  }
</script>

<section aria-label="Session persona">
  <p>
    Change this session’s pinned persona. The session must be idle. Its model
    and reasoning stay as they are unless you opt in to available persona
    defaults.
  </p>
  <label
    ><span>Persona</span>
    <select
      bind:value
      onchange={(event) => {
        if (!(event.currentTarget as HTMLSelectElement).value)
          applyDefaults = false;
      }}
      disabled={loading || saving || busy(session)}
    >
      <option value="">No persona</option>
      {#if value && !choices.some((persona) => persona.id === value)}
        <option {value}>{value} · unavailable in catalog</option>
      {/if}
      {#each choices as persona (`${persona.workspace}/${persona.id}`)}
        <option value={persona.id}
          >{persona.name} · {persona.workspace || 'global'} · r{persona.revision}</option
        >
      {/each}
    </select>
  </label>
  <p class="pinned">
    {#if session.persona}
      Currently pinned: {session.persona.name} · r{session.persona.revision}
    {:else}
      Currently using standard instructions.
    {/if}
  </p>
  <label class="check"
    ><input
      type="checkbox"
      bind:checked={applyDefaults}
      disabled={saving || busy(session) || !value}
    /> Apply available persona model and effort defaults</label
  >
  <button
    class="primary"
    onclick={() => void apply()}
    disabled={loading ||
      saving ||
      busy(session) ||
      (!value && !session.persona && !applyDefaults)}
  >
    {saving
      ? 'Switching…'
      : value === (session.persona?.id ?? '') && value
        ? 'Refresh pinned persona'
        : 'Switch persona'}
  </button>
  {#if busy(session)}<p role="status">
      Wait until this session is idle to switch personas.
    </p>{/if}
  {#if error}<p class="error" role="alert">{error}</p>{/if}
</section>

<style>
  section {
    display: grid;
    gap: 10px;
    max-width: 620px;
    min-width: 0;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  p {
    margin: 0;
    color: var(--muted);
    line-height: 1.5;
  }
  .pinned {
    margin: 0;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  label {
    min-width: 0;
    display: grid;
    gap: 4px;
  }
  label > span,
  .check {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  button,
  select {
    font: inherit;
    padding: 5px 10px;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
  }
  select {
    width: 100%;
    min-width: 0;
  }
  .check {
    display: flex;
    align-items: center;
    gap: 6px;
  }
  .check input {
    flex: none;
    margin: 0;
    accent-color: var(--accent);
  }
  button {
    justify-self: start;
    cursor: pointer;
  }
  button:disabled {
    opacity: 0.45;
    cursor: default;
  }
  select:disabled {
    color: var(--muted);
    background: var(--well);
  }
  button:focus-visible,
  input:focus-visible,
  select:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .primary {
    background: var(--accent);
    border-color: var(--accent);
    color: var(--surface);
  }
  .error {
    color: var(--danger);
  }
  @media (max-width: 760px) {
    select {
      font-size: max(16px, calc(var(--type-md) * var(--ui-scale)));
    }
  }
</style>
