<script lang="ts">
  import { onMount } from 'svelte';
  import {
    archivePersona,
    exportPersona,
    importPersona,
    personaWithEtag,
    personas,
    type Persona,
    type PersonaDetail,
  } from '../api';

  let items = $state<Persona[]>([]);
  let selected = $state<PersonaDetail | null>(null);
  let selectedEtag = $state('');
  let path = $state('');
  let workspace = $state('');
  let loading = $state(true);
  let busy = $state(false);
  let inspecting = $state(false);
  let error = $state('');
  let discovery = 0;

  async function refresh() {
    const generation = ++discovery;
    loading = true;
    inspecting = false;
    items = [];
    error = '';
    selected = null;
    selectedEtag = '';
    try {
      const found = await personas(workspace.trim());
      if (generation === discovery) items = found;
    } catch (cause) {
      if (generation === discovery) error = String(cause);
    } finally {
      if (generation === discovery) loading = false;
    }
  }

  onMount(() => {
    refresh();
  });

  async function inspect(item: Persona) {
    const generation = ++discovery;
    inspecting = true;
    selected = null;
    selectedEtag = '';
    error = '';
    try {
      const result = await personaWithEtag(item.workspace, item.id);
      if (generation !== discovery) return;
      selected = result.value;
      selectedEtag = result.etag;
      error = '';
    } catch (cause) {
      if (generation === discovery) await report(cause);
    } finally {
      if (generation === discovery) inspecting = false;
    }
  }

  async function add() {
    if (busy || loading || inspecting || !path.trim()) return;
    busy = true;
    error = '';
    try {
      const filename = path.trim().replace(/\\/g, '/').split('/').pop() ?? '';
      const slug = filename.replace(/\.md$/i, '');
      const scope = workspace.trim();
      const existing = items.find(
        (item) => item.id === slug && item.workspace === scope,
      );
      if (
        existing &&
        (!selected || selected.id !== slug || selected.workspace !== scope)
      ) {
        throw new Error(
          'Inspect this persona before replacing its saved revision.',
        );
      }
      await importPersona(
        scope,
        path.trim(),
        existing ? selectedEtag : undefined,
      );
      path = '';
      await refresh();
    } catch (cause) {
      await report(cause);
    } finally {
      busy = false;
    }
  }

  async function remove(item: Persona) {
    if (
      !selected ||
      selected.id !== item.id ||
      selected.workspace !== item.workspace
    )
      return;
    if (
      !confirm(
        `Archive “${selected.name}”? Existing sessions keep their pinned version.`,
      )
    )
      return;
    busy = true;
    error = '';
    try {
      await archivePersona(item.workspace, item.id, selectedEtag);
      selected = null;
      selectedEtag = '';
      await refresh();
    } catch (cause) {
      await report(cause);
    } finally {
      busy = false;
    }
  }

  async function report(cause: unknown) {
    if ((cause as { status?: number }).status === 412) await refresh();
    error = String(cause);
  }

  async function download(item: Persona) {
    const data = await exportPersona(item.workspace, item.id);
    const link = document.createElement('a');
    link.href = URL.createObjectURL(
      new Blob([data.content], { type: 'text/markdown' }),
    );
    link.download = data.filename;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 0);
  }
</script>

<section class="personas" aria-label="Personas">
  <p>
    Personas set the instructions and default model for a new session. Project
    personas shadow global personas with the same filename.
  </p>
  <label
    >Workspace scope
    <input
      bind:value={workspace}
      placeholder="/path/to/project (blank for global only)"
      onchange={refresh}
      disabled={busy}
    />
  </label>
  <form
    onsubmit={(event) => {
      event.preventDefault();
      add();
    }}
  >
    <label
      >File path
      <input
        bind:value={path}
        placeholder="/home/you/.albedo/personas/researcher.md"
        disabled={busy || loading || inspecting}
      />
    </label>
    <button disabled={busy || loading || inspecting || !path.trim()}
      >Import</button
    >
  </form>

  {#if error}<p class="error" role="alert">{error}</p>{/if}
  {#if loading}
    <p class="muted" role="status">Loading personas…</p>
  {:else if !items.length && !error}
    <p class="muted">No imported personas in these scopes yet.</p>
  {/if}

  <ul>
    {#each items as item (`${item.workspace}/${item.id}`)}
      <li>
        <button
          class="name"
          disabled={busy || loading}
          onclick={() => inspect(item)}>{item.name}</button
        >
        <span>{item.workspace || 'global'} · {item.source}</span>
        <div>
          <button
            onclick={() => download(item).catch(report)}
            disabled={busy || loading}>Export</button
          >
          <button
            onclick={() => remove(item)}
            disabled={busy ||
              loading ||
              selected?.id !== item.id ||
              selected?.workspace !== item.workspace}
            title="Inspect the persona before archiving">Archive</button
          >
        </div>
      </li>
    {/each}
  </ul>

  {#if inspecting}<p class="muted" role="status">Loading persona…</p>{/if}
  {#if selected}
    <article>
      <h3>{selected.name}</h3>
      <p>
        {selected.description || 'No description'} · {selected.workspace ||
          'global'} · revision {selected.revision}
      </p>
      <pre>{selected.instructions}</pre>
    </article>
  {/if}
</section>

<style>
  .personas {
    max-width: 700px;
    color: var(--text);
  }
  p {
    color: var(--muted);
    line-height: 1.5;
  }
  form,
  li {
    display: flex;
    align-items: end;
    gap: 10px;
    flex-wrap: wrap;
  }
  label {
    flex: 1;
    display: grid;
    gap: 5px;
  }
  input {
    min-width: 0;
    padding: 9px;
    color: var(--text);
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 7px;
  }
  button {
    color: var(--text);
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 7px;
    padding: 7px 10px;
    cursor: pointer;
  }
  ul {
    list-style: none;
    padding: 0;
  }
  li {
    align-items: center;
    padding: 12px 0;
    border-bottom: 1px solid var(--border);
  }
  li .name {
    font-weight: 600;
  }
  li span {
    color: var(--muted);
    flex: 1;
  }
  li div {
    display: flex;
    gap: 6px;
  }
  pre {
    white-space: pre-wrap;
    max-height: 260px;
    overflow: auto;
    padding: 12px;
    background: var(--surface);
    border-radius: 8px;
  }
  .error {
    color: var(--danger);
  }
  .muted {
    color: var(--muted);
  }
  @media (max-width: 600px) {
    li {
      align-items: flex-start;
    }
    li span {
      flex-basis: 100%;
      order: 2;
    }
    li div {
      margin-left: auto;
    }
  }
</style>
