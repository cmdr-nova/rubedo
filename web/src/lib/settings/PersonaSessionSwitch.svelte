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
    >Persona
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
  }
  p {
    color: var(--muted);
    line-height: 1.5;
  }
  .pinned {
    margin: 0;
    font-size: 0.9em;
  }
  label {
    min-width: 0;
    display: grid;
    gap: 6px;
  }
  select {
    width: 100%;
    min-width: 0;
    padding: 9px;
    color: var(--text);
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 7px;
  }
  .check {
    display: flex;
    align-items: center;
  }
  button {
    justify-self: start;
    padding: 8px 12px;
    color: var(--text);
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 7px;
  }
  .error {
    color: var(--danger);
  }
</style>
