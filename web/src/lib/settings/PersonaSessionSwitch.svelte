<script lang="ts">
  import { onDestroy } from 'svelte';
  import {
    configureSession,
    defaultsForPersona,
    personaWithEtag,
    personas,
    promptsForPersona,
    type Persona,
    type PersonaDetail,
    type Session,
    type SessionConfigPatch,
  } from '../api';
  import { busy } from '../live.svelte';
  import { sessions } from '../sessions.svelte';

  let {
    session,
    catalogGeneration = 0,
  }: { session: Session; catalogGeneration?: number } = $props();
  let choices = $state<Persona[]>([]);
  let value = $state('');
  let selectedDetail = $state<PersonaDetail | null>(null);
  let resolving = $state(false);
  let applyDefaults = $state(false);
  let loading = $state(true);
  let saving = $state(false);
  let error = $state('');

  let catalogRequest = 0;
  let detailRequest = 0;
  let applyRequest = 0;
  let disposed = false;
  let loadedFor = '';
  onDestroy(() => {
    disposed = true;
    catalogRequest++;
    detailRequest++;
    applyRequest++;
  });
  let loadedCatalogGeneration = -1;
  let pinnedSource = $state('');
  const pinnedPersona = $derived(
    session.prompts?.sources.find(
      (source) => !!source.id && source.revision != null,
    ),
  );
  $effect(() => {
    const current = session;
    const pinned = pinnedPersona;
    const marker = pinned
      ? `${pinned.workspace ?? ''}/${pinned.id}@${pinned.revision ?? ''}`
      : '';
    const key = `${current.id}\n${current.workspace ?? ''}`;
    const sessionChanged = key !== loadedFor;
    const pinChanged = marker !== pinnedSource;
    const catalogChanged = catalogGeneration !== loadedCatalogGeneration;
    if (sessionChanged || pinChanged || catalogChanged) {
      detailRequest++;
      selectedDetail = null;
      resolving = false;
    }
    if (sessionChanged || pinChanged) {
      applyRequest++;
      saving = false;
      loadedFor = key;
      pinnedSource = marker;
      value = pinned?.id ?? '';
      applyDefaults = false;
    }
    if (!sessionChanged && !catalogChanged) return;

    loadedCatalogGeneration = catalogGeneration;
    choices = [];
    error = '';
    loading = true;
    const request = ++catalogRequest;
    personas(current.workspace ?? '')
      .then(
        (found) => {
          if (request === catalogRequest) choices = found;
        },
        (cause) => {
          if (request === catalogRequest) error = String(cause);
        },
      )
      .finally(() => {
        if (request === catalogRequest) loading = false;
      });
  });

  async function choose(id: string) {
    applyRequest++;
    value = id;
    selectedDetail = null;
    const request = ++detailRequest;
    if (!id) {
      resolving = false;
      applyDefaults = false;
      return;
    }
    resolving = true;
    const choice = choices.find((persona) => persona.id === id);
    try {
      const result = await personaWithEtag(
        choice?.workspace ?? session.workspace ?? '',
        id,
      );
      if (request === detailRequest && value === id)
        selectedDetail = result.value;
    } catch (cause) {
      if (request === detailRequest) error = String(cause);
    } finally {
      if (request === detailRequest) resolving = false;
    }
  }

  async function apply() {
    if (busy(session) || saving) return;
    const targetId = session.id;
    const targetWorkspace = session.workspace ?? '';
    const selectedValue = value;
    const useDefaults = applyDefaults;
    const observedEtag =
      session.configuration_etag ?? session.configuration_resource?.etag ?? '';
    const choice = choices.find((persona) => persona.id === selectedValue);
    const request = ++applyRequest;
    const isCurrent = () =>
      !disposed &&
      request === applyRequest &&
      session.id === targetId &&
      (session.workspace ?? '') === targetWorkspace &&
      value === selectedValue &&
      applyDefaults === useDefaults;
    saving = true;
    error = '';
    try {
      const detail = selectedValue
        ? selectedDetail?.id === selectedValue
          ? selectedDetail
          : (
              await personaWithEtag(
                choice?.workspace ?? targetWorkspace,
                selectedValue,
              )
            ).value
        : null;
      const change: SessionConfigPatch = detail
        ? { prompts: promptsForPersona(detail), assistant_name: detail.name }
        : { prompts: null, assistant_name: null };
      if (detail && useDefaults)
        Object.assign(change, defaultsForPersona(detail));
      if (!isCurrent()) return;
      const saved = await configureSession(targetId, change, observedEtag);
      // The PATCH may finish after the component starts showing another session.
      // Its accepted result still belongs to the captured target session.
      sessions.applyConfiguration(saved);
      if (!disposed && session.id === targetId && value === selectedValue)
        applyDefaults = false;
    } catch (cause) {
      if (isCurrent()) error = String(cause);
    } finally {
      if (request === applyRequest) saving = false;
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
      onchange={(event) =>
        void choose((event.currentTarget as HTMLSelectElement).value)}
      disabled={loading || saving || resolving || busy(session)}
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
    {#if pinnedPersona}
      Currently pinned: {pinnedPersona.name} · r{pinnedPersona.revision}
    {:else}
      {session.prompts
        ? 'Currently using custom instructions.'
        : 'Currently using standard instructions.'}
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
      resolving ||
      (!value && !session.prompts && !session.assistant_name && !applyDefaults)}
  >
    {saving
      ? 'Switching…'
      : value === (pinnedPersona?.id ?? '') && value
        ? 'Refresh pinned persona'
        : 'Switch persona'}
  </button>
  {#if resolving}<p role="status">Loading persona…</p>{/if}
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
